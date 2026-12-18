//! Protocol 2 is a local opt-in. The two authenticated sockets share an
//! attachment, not a request queue. A blocked image cannot delay reclaim.
//! Neither socket exposes raw core authorizations to a client.
mod peer;
mod shell;

use super::{Attachment, ClientLayout, Launch, Sessions, Slot, Starter, TimedFd, attach, create, random_id, read_frame, write_frame};
use crate::session::{Session, ShellIntegration};
use crate::{Reply, response_bytes};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io;
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const VERSION: u32 = 2;
const MAX_CONTROL: usize = 32_768;
const MAX_REVIEW_NS: u64 = 120_000_000_000;
const STALE: &str = "Workspace approval is no longer attached. Attach again.";
const LIMIT: usize = 4096;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame<T> {
    version: u32,
    local: T,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Start {
    Create { name: String, shell: String, cwd: Option<String>, scrollback: usize, folder_history: bool },
    Attach { name: String, instance: String },
    CreateLayout { name: String, shell: String, cwd: Option<String>, scrollback: usize, folder_history: bool },
    CreateStarter { name: String, shell: String, cwd: Option<String>, scrollback: usize, folder_history: bool, starter: Starter },
    AttachLayout {
        name: String, instance: String, workspace_id: Option<String>,
        #[serde(default)]
        supports_stacks: bool,
    },
    Bind { name: String, instance: String, attachment: String, secret: String },
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Operation {
    Review { request_id: String, pid: i32, command: String, deadline_ns: u64 },
    Decide { request_id: String, ticket: String, decision: Decision },
    Reclaim {},
    Check {},
    Audit { after: u64 },
    Receipt { request_id: String },
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Decision {
    Allow,
    Deny,
    Cancel,
}

enum Refusal {
    ShellNotReady(String),
    Other(String),
}

impl From<String> for Refusal {
    fn from(message: String) -> Self {
        Self::Other(message)
    }
}

impl From<&str> for Refusal {
    fn from(message: &str) -> Self {
        Self::Other(message.into())
    }
}

struct Review {
    request_id: String,
    ticket: String,
    command: String,
    reported: String,
    directory: shell::Directory,
    deadline_ns: u64,
}

struct Owner {
    attachment: String,
    peer: peer::Token,
    secret: Option<String>,
    data: UnixStream,
    control: Option<UnixStream>,
    pending: Option<Review>,
    lease: Option<u64>,
}

#[derive(Default)]
struct State {
    owner: Option<Owner>,
    seen: BTreeSet<String>,
    receipts: VecDeque<(String, &'static str)>,
}

impl State {
    fn remember(&mut self, request_id: String, result: &'static str) {
        if self.receipts.len() == 64 {
            self.receipts.pop_front();
        }
        self.receipts.push_back((request_id, result));
    }

    fn release(&mut self, session: &Session, reason: &'static str) -> Result<(), String> {
        let Some(owner) = self.owner.as_mut() else { return Ok(()) };
        if let Some(lease) = owner.lease {
            session.control_release(Some(lease))?;
            owner.lease = None;
        }
        if let Some(review) = owner.pending.take() {
            self.remember(review.request_id, reason);
        }
        Ok(())
    }
}

pub(super) struct Workspace {
    pub instance: String,
    session: Arc<Session>,
    shell: shell::Shell,
    state: Mutex<State>,
}

/// Both data and control connections own a guard. The first EOF revokes the
/// attachment, and a late EOF from its partner cannot revoke its replacement.
pub(super) struct Binding {
    workspace: Arc<Workspace>,
    attachment: String,
}

impl Binding {
    /// Retire authority under the state lock. The data worker must publish
    /// the vacant writer slot before it shuts down the returned socket.
    pub(super) fn revoke(&self) -> Option<UnixStream> {
        let mut state = self.workspace.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.owner.as_ref()?.attachment != self.attachment {
            return None;
        }
        let _ = state.release(&self.workspace.session, "cancelled");
        state.owner.take()?.control
    }
}

impl Drop for Binding {
    fn drop(&mut self) {
        // A control disconnect or an explicit End has no slot to publish.
        if let Some(control) = self.revoke() {
            let _ = control.shutdown(Shutdown::Both);
        }
    }
}

/// Darwin CLOCK_MONOTONIC includes sleep. Both ends use the same absolute
/// deadline so queuing, a sleeping Mac and a slow reply cannot extend it.
fn now() -> Result<u64, String> {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: time is a writable timespec.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut time) } != 0 {
        return Err("Cannot verify the workspace approval deadline.".into());
    }
    Ok(time.tv_sec as u64 * 1_000_000_000 + time.tv_nsec as u64)
}

fn live(stream: &UnixStream) -> bool {
    let mut byte = 0u8;
    // SAFETY: the borrowed stream owns the descriptor. Peeking cannot consume
    // a concurrent terminal frame. EOF is a revocation even before guard drop.
    let count = unsafe {
        libc::recv(stream.as_raw_fd(), (&raw mut byte).cast(), 1, libc::MSG_PEEK | libc::MSG_DONTWAIT)
    };
    count > 0 || (count < 0 && io::Error::last_os_error().kind() == io::ErrorKind::WouldBlock)
}

fn valid_id(value: &str) -> bool {
    (1..=64).contains(&value.len()) && value.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}

impl Binding {
    /// Wake at a pending review's deadline even if the client sends nothing.
    /// Only wait for readiness here. A timeout in a partially read frame must
    /// still close the channel, never restart midway through a message.
    fn wait_for_review(&self, stream: &UnixStream) -> io::Result<()> {
        loop {
            let remaining = {
                let mut state = self.workspace.state.lock().map_err(|_| io::Error::other(STALE))?;
                let Some(review) = state
                    .owner
                    .as_ref()
                    .filter(|o| o.attachment == self.attachment)
                    .and_then(|owner| owner.pending.as_ref())
                else {
                    return Ok(());
                };
                let current = now().map_err(io::Error::other)?;
                if current >= review.deadline_ns {
                    return state.release(&self.workspace.session, "expired").map_err(io::Error::other);
                }
                Duration::from_nanos(review.deadline_ns - current)
            };
            if remaining >= super::CONNECTION_IDLE_TIMEOUT {
                return Ok(());
            }
            let timer = TimedFd::new(stream.as_raw_fd(), remaining);
            match timer.transfer(libc::POLLIN, || 0) {
                Ok(_) => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::TimedOut => continue,
                Err(error) => return Err(error),
            }
        }
    }

    fn handle(&self, stream: &UnixStream, operation: Operation) -> Result<Value, Refusal> {
        let workspace = &self.workspace;
        let session = &workspace.session;
        let mut state = workspace.state.lock().map_err(|_| STALE)?;
        let owner = state.owner.as_ref().filter(|o| o.attachment == self.attachment).ok_or(STALE)?;
        if !live(&owner.data) || !live(stream) {
            return Err(STALE.into());
        }
        let clock = now()?;
        if owner.pending.as_ref().is_some_and(|review| clock >= review.deadline_ns) {
            state.release(session, "expired")?;
        }
        match operation {
            Operation::Review { request_id, pid, command, deadline_ns } => {
                if !valid_id(&request_id)
                    || pid <= 0
                    || command.trim().is_empty()
                    || command.len() > 4096
                    || command.chars().any(char::is_control)
                {
                    return Err("Invalid workspace command request.".into());
                }
                if deadline_ns <= clock || deadline_ns - clock > MAX_REVIEW_NS {
                    return Err("Workspace approval expired.".into());
                }
                if state.seen.contains(&request_id) {
                    return Err("Workspace request already received. Check its receipt instead.".into());
                }
                if state.seen.len() >= LIMIT {
                    return Err(
                        "Workspace request limit reached. Start a new workspace to review more commands."
                            .into(),
                    );
                }
                let directory = workspace.shell.foreground_directory().map_err(Refusal::ShellNotReady)?;
                // Core leases count from one in each session. Do not let a
                // decision for a different workspace with the same request ID
                // and lease counter match this review even if misrouted.
                let ticket = random_id()?;
                let lease =
                    session.control_acquire(format!("local process {pid}"))?["lease"].as_u64().ok_or(STALE)?;
                let shell = session.shell_state();
                let reported = shell.as_ref().ok().and_then(|data| {
                    if data["exited"] != false
                        || data["shell"]["ready"] != true
                        || data["control"]["prompt_edited"] != false
                    {
                        return None;
                    }
                    data["shell"]["cwd"].as_str().filter(|path| path.starts_with('/')).map(str::to_owned)
                });
                let Some(reported) = reported else {
                    session.control_release(Some(lease))?;
                    return Err(Refusal::ShellNotReady(
                        "The workspace needs an empty, idle integrated shell prompt.".into(),
                    ));
                };
                let reply = json!({"request_id":request_id, "ticket":ticket, "cwd":reported, "directory":directory.path});
                state.seen.insert(request_id.clone());
                let owner = state.owner.as_mut().ok_or(STALE)?;
                owner.lease = Some(lease);
                owner.pending = Some(Review { request_id, ticket, command, reported, directory, deadline_ns });
                Ok(reply)
            }
            Operation::Decide { request_id, ticket, decision } => {
                let owner = state.owner.as_mut().ok_or(STALE)?;
                if !owner.pending.as_ref().is_some_and(|r| r.ticket == ticket && r.request_id == request_id) {
                    return Err("No matching pending workspace approval.".into());
                }
                let lease = owner.lease.ok_or(STALE)?;
                let review = owner.pending.take().ok_or(STALE)?;
                let result = match decision {
                    Decision::Deny => session.command_deny(lease).map(|_| ("denied", json!({}))),
                    Decision::Cancel => Ok(("cancelled", json!({}))),
                    Decision::Allow => (|| {
                        // Only the daemon owns the original command. No second
                        // copy supplied with the decision can change its bytes.
                        if now()? >= review.deadline_ns || !live(&owner.data) || !live(stream) {
                            return Err(STALE.into());
                        }
                        let grant =
                            session.command_authorize(lease, review.command.clone(), Some(review.reported))?;
                        let authorization = grant["authorization"].as_u64().ok_or(STALE)?;
                        let receipt =
                            session.command_execute_checked(lease, authorization, review.command, || {
                                if workspace.shell.foreground_directory()? != review.directory {
                                    return Err("The workspace shell directory changed during approval.".into());
                                }
                                if now()? >= review.deadline_ns || !live(&owner.data) || !live(stream) {
                                    return Err(STALE.into());
                                }
                                Ok(())
                            })?;
                        Ok(("dispatched", receipt))
                    })(),
                };
                let outcome = result.as_ref().map_or("failed", |(state, _)| *state);
                state.remember(request_id.clone(), outcome);
                if outcome != "dispatched" {
                    state.release(session, outcome)?;
                }
                let (_, receipt) = result?;
                Ok(json!({"request_id":request_id, "state":outcome, "receipt":receipt}))
            }
            Operation::Reclaim {} => {
                let owner = state.owner.as_mut().ok_or(STALE)?;
                if owner.lease.is_some() {
                    session.control_release(None)?;
                    owner.lease = None;
                    if let Some(review) = owner.pending.take() {
                        state.remember(review.request_id, "cancelled");
                    }
                }
                Ok(json!({}))
            }
            Operation::Check {} => Ok(json!({"exited":session.shell_state()?["exited"]})),
            Operation::Audit { after } => session.control_audit(after).map_err(Refusal::from),
            Operation::Receipt { request_id } => {
                if !valid_id(&request_id) {
                    return Err("Invalid workspace request ID.".into());
                }
                let status =
                    state.receipts.iter().find(|(id, _)| *id == request_id).map_or("unknown", |(_, s)| *s);
                Ok(json!({"request_id":request_id, "state":status}))
            }
        }
    }
}

impl Workspace {
    pub(super) fn new(session: &Arc<Session>, shell: &Path) -> Result<Arc<Self>, String> {
        Ok(Arc::new(Self {
            instance: random_id()?,
            session: Arc::clone(session),
            shell: shell::Shell::new(session, shell)?,
            state: Mutex::default(),
        }))
    }
}

/// One authenticated data socket can own several independent control sockets.
/// Every pane gets a new binding on each attachment, even with reviews off.
pub(super) struct Reviews {
    peer: peer::Token,
    data: UnixStream,
    bindings: BTreeMap<u32, Binding>,
}

impl Reviews {
    pub(super) fn open(&mut self, pane: u32, workspace: &Arc<Workspace>) -> Result<Value, String> {
        let attachment = random_id()?;
        let secret = random_id()?;
        let response = json!({"pane":pane, "instance":workspace.instance, "attachment":attachment, "secret":secret});
        let owner = Owner {
            attachment: attachment.clone(),
            peer: self.peer,
            secret: Some(secret),
            data: self.data.try_clone().map_err(|_| STALE)?,
            control: None,
            pending: None,
            lease: None,
        };
        let mut state = workspace.state.lock().map_err(|_| STALE)?;
        if state.owner.is_some() { return Err(STALE.into()); }
        state.owner = Some(owner);
        drop(state);
        self.bindings.insert(pane, Binding { workspace: Arc::clone(workspace), attachment });
        Ok(response)
    }

    pub(super) fn remove(&mut self, pane: u32) {
        self.bindings.remove(&pane);
    }

    pub(super) fn revoke(self) -> Vec<UnixStream> {
        self.bindings.into_values().filter_map(|binding| binding.revoke()).collect()
    }
}

fn lookup(sessions: &Sessions, name: &str, instance: &str) -> Result<Arc<Workspace>, String> {
    sessions.lock().unwrap().get(name).and_then(Slot::ready)
        .and_then(|entry| entry.panes.values().filter_map(|pane| pane.local.as_ref())
            .find(|workspace| workspace.instance == instance).cloned())
        .ok_or_else(|| STALE.into())
}

fn open<'a>(
    stream: &UnixStream,
    peer: peer::Token,
    start: Start,
    sessions: &'a Sessions,
    attached: &mut Option<Attachment<'a>>,
) -> Result<(Value, Option<Binding>), String> {
    let data = stream.try_clone().map_err(|_| STALE)?;
    let starter = match &start { Start::CreateStarter { starter, .. } => Some(*starter), _ => None };
    let creating = starter.is_some() || matches!(start, Start::Create { .. } | Start::CreateLayout { .. });
    let layouts = starter.is_some() || matches!(start, Start::CreateLayout { .. } | Start::AttachLayout { .. });
    let mut terminal = match start {
        Start::Create { name, shell, cwd, scrollback, folder_history }
        | Start::CreateStarter { name, shell, cwd, scrollback, folder_history, .. }
        | Start::CreateLayout { name, shell, cwd, scrollback, folder_history } => {
            // Never accept an integration directory from a wire request.
            let executable = std::env::current_exe().map_err(|_| STALE)?;
            let resources =
                executable.parent().and_then(Path::parent).ok_or(STALE)?.join("Resources/shell-integration");
            let integration =
                ShellIntegration { directory: resources.to_str().ok_or(STALE)?.into(), folder_history };
            let launch = Launch { shell: Some(shell), cwd, scrollback: Some(scrollback) };
            create(sessions, name, launch, Some(integration), layouts, starter)?
        }
        Start::Attach { name, instance } => attach(sessions, name, Some(&instance), None, ClientLayout::Single)?,
        Start::AttachLayout { name, instance, workspace_id, supports_stacks } =>
            attach(sessions, name, Some(&instance), workspace_id.as_deref(), ClientLayout::Tabs { supports_stacks })?,
        Start::Bind { name, instance, attachment, secret } => {
            let workspace = lookup(sessions, &name, &instance)?;
            let mut state = workspace.state.lock().map_err(|_| STALE)?;
            let owner =
                state.owner.as_mut().filter(|o| o.attachment == attachment && o.peer == peer).ok_or(STALE)?;
            if owner.secret.as_ref() != Some(&secret) || !live(&owner.data) {
                return Err(STALE.into());
            }
            owner.secret = None;
            owner.control = Some(data);
            let binding = Binding { workspace: Arc::clone(&workspace), attachment };
            drop(state);
            let state = workspace.session.shell_state()?;
            let response =
                json!({"tty_device":workspace.shell.device, "audit_seq":state["control"]["audit_seq"]});
            return Ok((response, Some(binding)));
        }
    };
    let response = match open_reviews(&mut terminal, data, peer) {
        Ok(response) => response,
        Err(error) => {
            // No successful create response was produced. An attach failure
            // instead keeps the pre-existing shells for a later attempt.
            if creating { terminal.end(None)?; }
            return Err(error);
        }
    };
    *attached = Some(terminal);
    Ok((response, None))
}

fn open_reviews(terminal: &mut Attachment<'_>, data: UnixStream, peer: peer::Token) -> Result<Value, String> {
    let panes = {
        let mut entries = terminal.sessions.lock().unwrap();
        terminal.entry(&mut entries)?.panes.iter().map(|(&id, pane)| {
            Ok((id, pane.local.clone().ok_or(STALE)?))
        }).collect::<Result<Vec<_>, String>>()?
    };
    let mut reviews = Reviews { peer, data, bindings: BTreeMap::new() };
    let mut controls = Vec::new();
    for (pane, workspace) in panes {
        controls.push(reviews.open(pane, &workspace)?);
    }
    let response = if terminal.layouts {
        json!({"layout":terminal.layout()?, "workspace_id":terminal.template.id, "controls":controls})
    } else {
        // Existing clients pass the entire response into the strict bind frame.
        let mut record = controls.pop().ok_or(STALE)?;
        record.as_object_mut().ok_or(STALE)?.remove("pane");
        record
    };
    terminal.reviews = Some(reviews);
    Ok(response)
}

pub(super) fn is_handshake(bytes: &[u8]) -> bool {
    #[derive(Deserialize)]
    struct Header {
        version: u32,
    }
    serde_json::from_slice::<Header>(bytes).is_ok_and(|header| header.version == VERSION)
}

fn decode<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> Result<T, String> {
    if bytes.len() <= MAX_CONTROL
        && let Ok(frame) = serde_json::from_slice::<Frame<T>>(bytes)
        && frame.version == VERSION
    {
        return Ok(frame.local);
    }
    Err("Invalid local workspace control frame.".into())
}

fn send(stream: &UnixStream, result: Result<Value, Refusal>) -> io::Result<()> {
    let mut writer = TimedFd::new(stream.as_raw_fd(), Duration::from_secs(3));
    let bytes = match result {
        Ok(value) => response_bytes(Ok(Reply::Value(value))),
        Err(Refusal::Other(error)) => response_bytes(Err(error)),
        Err(Refusal::ShellNotReady(error)) => {
            json!({"version":1, "ok":false, "error":error, "error_code":"shell_not_ready"})
                .to_string()
                .into_bytes()
        }
    };
    write_frame(&mut writer, &bytes)
}

/// True returns the authenticated data connection to the v1 terminal loop.
/// A control connection can only operate on its bound attachment.
pub(super) fn handshake<'a>(
    stream: &UnixStream,
    bytes: &[u8],
    sessions: &'a Sessions,
    attached: &mut Option<Attachment<'a>>,
) -> io::Result<bool> {
    let fd = stream.as_raw_fd();
    let start =
        decode(bytes).and_then(|start| open(stream, peer::authenticate(fd)?, start, sessions, attached));
    let (reply, binding) = match start {
        Ok(values) => values,
        Err(error) => {
            send(stream, Err(error.into()))?;
            return Ok(false);
        }
    };
    send(stream, Ok(reply))?;
    let Some(binding) = binding else { return Ok(true) };
    loop {
        binding.wait_for_review(stream)?;
        let Some(bytes) = read_frame(fd, MAX_CONTROL, super::CONNECTION_IDLE_TIMEOUT)? else { break };
        let Ok(operation) = decode(&bytes) else { break };
        send(stream, binding.handle(stream, operation))?;
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::time::Instant;

    #[test]
    fn data_detach_does_not_signal_control_eof_before_freeing_the_writer() {
        let sessions = Sessions::default();
        let launch = Launch { shell: Some("/bin/sh".into()), cwd: Some("/tmp".into()), scrollback: Some(0) };
        let mut attached = create(&sessions, "handoff".into(), launch, None, false, None).unwrap();
        let session = attached.session(None).unwrap();
        let (data, _data_client) = UnixStream::pair().unwrap();
        let (control, mut client) = UnixStream::pair().unwrap();
        let owner = Owner {
            attachment: "first".into(),
            peer: Default::default(),
            secret: None,
            data,
            control: Some(control.try_clone().unwrap()),
            pending: None,
            lease: None,
        };
        let workspace = Arc::new(Workspace {
            instance: "instance".into(),
            shell: shell::Shell::new(&session, Path::new("/bin/sh")).unwrap(),
            session: Arc::clone(&session),
            state: Mutex::new(State { owner: Some(owner), ..State::default() }),
        });
        attached.reviews = Some(Reviews {
            peer: Default::default(),
            data: _data_client,
            bindings: BTreeMap::from([(1, Binding { workspace: Arc::clone(&workspace), attachment: "first".into() })]),
        });
        // Hold exactly the lock needed to publish the vacant slot. The old
        // authority must already be revoked, but the client must not see EOF yet.
        client.set_nonblocking(true).unwrap();
        let before = std::thread::scope(|scope| {
            let registry = sessions.lock().unwrap();
            let worker = scope.spawn(move || drop(attached));
            let deadline = Instant::now() + Duration::from_secs(5);
            while workspace.state.lock().unwrap().owner.is_some() {
                assert!(Instant::now() < deadline);
                std::thread::yield_now();
            }
            let before = client.read(&mut [0]);
            drop(registry);
            worker.join().unwrap();
            before
        });
        assert!(matches!(before, Err(ref e) if e.kind() == io::ErrorKind::WouldBlock), "{before:?}");
        assert_eq!(client.read(&mut [0]).unwrap(), 0);
        assert!(!sessions.lock().unwrap()["handoff"].ready().unwrap().attached);
        // Let the test shell exit normally. The lifecycle suite covers killing
        // live PTY children and verifies that deferred cleanup reaps them.
        workspace.session.input("exit 0\n".into(), false).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !workspace.session.workspace_exited() {
            assert!(Instant::now() < deadline, "handoff fixture shell did not exit");
            std::thread::sleep(Duration::from_millis(10));
        }
        workspace.session.close().unwrap();
    }
}
