//! Linux permission hooks return a decision to the original caller. They
//! never acquire an input lease, write to a terminal or run a command.
mod hook;

use super::{Attachment, Sessions, TimedFd, random_id, read_frame, uid, write_frame};
use crate::session::Session;
use crate::{Reply, response_bytes};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io;
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

pub(super) use hook::run as hook;

const VERSION: u32 = 3;
const MAX_FRAME: usize = 32_768;
const OFFER_LIFETIME: Duration = Duration::from_secs(20);
const REVIEW_LIFETIME: Duration = Duration::from_secs(45);
const RECEIPT_LIMIT: usize = 64;
const UNAVAILABLE: &str = "SSH permission review is unavailable for this pane.";
const STALE: &str = "The SSH permission request is no longer current.";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    version: u32,
    permission: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Operation {
    Bind { name: String, pane: u32, key: String },
    Request { review: Review },
    Next {},
    Check { ticket: String },
    Decide { ticket: String, allow: bool },
    Cancel { ticket: String },
    Receipt { ticket: String },
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Agent { ClaudeCode, Codex }

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Review {
    agent: Agent,
    command: String,
    cwd: Option<String>,
    reason: Option<String>,
}

impl Review {
    fn valid(&self) -> bool {
        let safe = |c: char| !c.is_control() || c == '\n' || c == '\t';
        !self.command.trim().is_empty() && self.command.len() <= 4096
            && self.command.chars().all(safe)
            && self.cwd.as_ref().is_none_or(|s| s.starts_with('/') && s.len() <= 512 && !s.chars().any(char::is_control))
            && self.reason.as_ref().is_none_or(|s| s.len() <= 1024 && s.chars().all(safe))
    }
}

pub(super) fn peer_pid(stream: &UnixStream) -> Option<libc::pid_t> {
    let mut credentials = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = std::mem::size_of_val(&credentials) as libc::socklen_t;
    // SAFETY: the stream is live and both output pointers refer to writable storage.
    let result = unsafe {
        libc::getsockopt(stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED,
                         (&raw mut credentials).cast(), &mut len)
    };
    (result == 0 && len as usize == std::mem::size_of_val(&credentials)
        && credentials.uid == uid() && credentials.pid > 0).then_some(credentials.pid)
}

fn session_id(pid: libc::pid_t) -> Option<u32> {
    if pid <= 0 { return None; }
    // SAFETY: getsid takes a process ID and does not access caller memory.
    u32::try_from(unsafe { libc::getsid(pid) }).ok().filter(|id| *id > 0)
}

fn live(stream: &UnixStream) -> bool {
    let mut event = libc::pollfd { fd: stream.as_raw_fd(), events: libc::POLLRDHUP, revents: 0 };
    for _ in 0..4 {
        // SAFETY: one initialized descriptor, a writable pollfd and no wait.
        let result = unsafe { libc::poll(&mut event, 1, 0) };
        if result >= 0 { return result == 0; }
        if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted { return false; }
    }
    false
}

struct Pending {
    ticket: String,
    review: Review,
    caller: UnixStream,
    pid: libc::pid_t,
    expires: Instant,
    presented: bool,
}

struct Binding {
    key: Option<String>,
    deadline: Instant,
    attachment: String,
    // An abandoned offer must not own another descriptor or keep the writer alive.
    data: Weak<UnixStream>,
    control: Option<UnixStream>,
    pending: Option<Pending>,
}

impl Binding {
    fn connected(&self) -> bool {
        self.data.upgrade().is_some_and(|stream| live(&stream)) && self.control.as_ref().is_some_and(live)
    }
}

#[derive(Default)]
struct State {
    binding: Option<Binding>,
    // Receipt lookups survive a new attachment but never a new shell.
    receipts: VecDeque<(String, &'static str)>,
}

impl State {
    fn binding(&mut self) -> Option<&mut Binding> {
        if self.binding.as_ref().is_some_and(|slot| slot.key.is_some() && Instant::now() >= slot.deadline) {
            self.clear();
        }
        self.binding.as_mut()
    }

    fn record(&mut self, ticket: String, outcome: &'static str) {
        if self.receipts.len() == RECEIPT_LIMIT { self.receipts.pop_front(); }
        self.receipts.push_back((ticket, outcome));
    }

    fn withdraw(&mut self) {
        if let Some(pending) = self.binding.as_mut().and_then(|binding| binding.pending.take()) {
            self.record(pending.ticket, "cancelled");
            let _ = pending.caller.shutdown(Shutdown::Both);
        }
    }

    fn clear(&mut self) {
        self.withdraw();
        if let Some(control) = self.binding.take().and_then(|binding| binding.control) {
            let _ = control.shutdown(Shutdown::Both);
        }
    }
}

pub(super) struct Channel {
    instance: String,
    session: Arc<Session>,
    state: Mutex<State>,
    changed: Condvar,
}

pub(super) fn offer(owner: &Attachment<'_>, id: u32, writer: &Arc<UnixStream>) -> Result<Value, String> {
    owner.require_layout()?;
    let channel = {
        let mut entries = owner.sessions.lock().unwrap();
        let pane = owner.pane(&mut entries, Some(id))?;
        if pane.remote.is_none() {
            pane.remote = Some(Arc::new(Channel {
                instance: random_id()?,
                session: Arc::clone(&pane.session),
                state: Mutex::default(), changed: Condvar::new(),
            }));
        }
        Arc::clone(pane.remote.as_ref().unwrap())
    };
    if channel.session.workspace_exited() { return Err(UNAVAILABLE.into()); }
    let key = random_id()?;
    let attachment = random_id()?;
    let data = Arc::downgrade(writer);
    let mut state = channel.state.lock().unwrap();
    state.clear();
    state.binding = Some(Binding {
        key: Some(key.clone()), deadline: Instant::now() + OFFER_LIFETIME,
        attachment: attachment.clone(), data, control: None, pending: None,
    });
    channel.changed.notify_all();
    Ok(json!({"key":key, "attachment":attachment, "instance":channel.instance}))
}

impl Channel {
    pub(super) fn revoke(&self) {
        self.state.lock().unwrap().clear();
        self.changed.notify_all();
    }

    fn bind(&self, key: String, control: &UnixStream) -> Result<String, String> {
        if self.session.workspace_exited() { return Err(UNAVAILABLE.into()); }
        let mut state = self.state.lock().unwrap();
        let binding = state.binding().filter(|slot| {
            slot.key.as_ref() == Some(&key) && slot.data.upgrade().is_some_and(|stream| live(&stream))
        }).ok_or(UNAVAILABLE)?;
        binding.control = Some(control.try_clone().map_err(|e| e.to_string())?);
        binding.key = None;
        Ok(binding.attachment.clone())
    }

    fn caller_current(&self, pending: &Pending) -> bool {
        // An orphan can retain the original session ID after its leader exits.
        let Some(shell) = self.session.shell_pid else { return false; };
        pending.expires > Instant::now() && live(&pending.caller)
            && session_id(pending.pid) == Some(shell) && session_id(shell as libc::pid_t) == Some(shell)
    }

    fn submit(&self, caller: &UnixStream, pid: libc::pid_t, review: Review) -> Result<(), String> {
        if !review.valid() || self.session.workspace_exited() { return Err(UNAVAILABLE.into()); }
        let ticket = random_id()?;
        let pending = Pending {
            ticket: ticket.clone(), review, pid, presented: false, expires: Instant::now() + REVIEW_LIFETIME,
            caller: caller.try_clone().map_err(|e| e.to_string())?,
        };
        let mut state = self.state.lock().unwrap();
        let binding = state.binding().filter(|b| b.connected() && b.pending.is_none()).ok_or(UNAVAILABLE)?;
        if !self.caller_current(&pending) { return Err(UNAVAILABLE.into()); }
        binding.pending = Some(pending);
        self.changed.notify_all();
        let mut exited = false;
        loop {
            let Some(binding) = state.binding.as_mut() else { return Ok(()); };
            let Some(current) = binding.pending.as_ref().filter(|p| p.ticket == ticket) else { return Ok(()); };
            if exited || !binding.connected() || !self.caller_current(current) {
                binding.pending = None;
                state.record(ticket, "cancelled");
                self.changed.notify_all();
                return Err(STALE.into());
            }
            // Never wait for the terminal model while holding the channel lock.
            drop(self.changed.wait_timeout(state, Duration::from_millis(200)).unwrap());
            exited = self.session.workspace_exited();
            state = self.state.lock().unwrap();
        }
    }

    fn operate(&self, attachment: &str, operation: Operation) -> Result<Value, String> {
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            let exited = self.session.workspace_exited();
            let mut state = self.state.lock().unwrap();
            let binding = state.binding.as_ref()
                .filter(|b| b.attachment == attachment && b.connected()).ok_or(UNAVAILABLE)?;
            if binding.pending.as_ref().is_some_and(|p| exited || !self.caller_current(p)) {
                state.withdraw();
                self.changed.notify_all();
            }
            let binding = state.binding.as_mut().unwrap();
            match &operation {
                Operation::Next {} => {
                    if exited { return Err(UNAVAILABLE.into()); }
                    if let Some(pending) = &mut binding.pending
                        && !pending.presented && self.caller_current(pending)
                    {
                        pending.presented = true;
                        return Ok(json!({"request": {
                            "ticket":pending.ticket, "review":pending.review, "pid":pending.pid,
                            "remaining_ms":pending.expires.saturating_duration_since(Instant::now()).as_millis()
                        }}));
                    }
                    let remaining = until.saturating_duration_since(Instant::now());
                    if remaining.is_zero() { return Ok(json!({"request":null})); }
                    drop(self.changed.wait_timeout(state, remaining).unwrap());
                }
                Operation::Check { ticket } => {
                    let current = binding.pending.as_ref().is_some_and(|p|
                        p.presented && p.ticket == *ticket && self.caller_current(p));
                    return Ok(json!({"current":current}));
                }
                Operation::Cancel { ticket } => {
                    if binding.pending.as_ref().is_some_and(|p| p.presented && p.ticket == *ticket) {
                        state.withdraw();
                        self.changed.notify_all();
                    }
                    return Ok(json!({}));
                }
                Operation::Decide { ticket, allow } => {
                    if !binding.pending.as_ref().is_some_and(|p|
                        p.presented && p.ticket == *ticket && self.caller_current(p))
                    {
                        return Err(STALE.into());
                    }
                    let pending = binding.pending.take().unwrap();
                    // One short, nonblocking write to the original waiting hook.
                    // A partial frame cannot be interpreted as an approval.
                    let decision = if *allow { "allow" } else { "deny" };
                    let bytes = response_bytes(Ok(Reply::Value(json!({"decision":decision}))));
                    let sent = write_frame(&mut &pending.caller, &bytes).is_ok();
                    // A second frame after a short write could corrupt framing.
                    // EOF leaves the decision with the agent's native prompt.
                    if !sent { let _ = pending.caller.shutdown(Shutdown::Both); }
                    let outcome = if !sent { "unknown" } else if *allow { "allow_sent" } else { "deny_sent" };
                    state.record(pending.ticket, outcome);
                    self.changed.notify_all();
                    return Ok(json!({"receipt":outcome}));
                }
                Operation::Receipt { ticket } => {
                    let outcome = state.receipts.iter().find(|(id, _)| id == ticket).map(|(_, outcome)| *outcome);
                    return Ok(json!({"receipt":outcome.unwrap_or("unknown")}));
                }
                _ => return Err(UNAVAILABLE.into()),
            }
        }
    }
}

fn decode(bytes: &[u8]) -> Result<Operation, String> {
    if bytes.len() <= MAX_FRAME
        && let Ok(frame) = serde_json::from_slice::<Frame>(bytes)
        && frame.version == VERSION
    {
        return Ok(frame.permission);
    }
    Err("Invalid SSH permission frame.".into())
}

pub(super) fn is_handshake(bytes: &[u8]) -> bool {
    #[derive(Deserialize)]
    struct Header { version: u32 }
    serde_json::from_slice::<Header>(bytes).is_ok_and(|header| header.version == VERSION)
}

fn send(stream: &UnixStream, result: Result<Value, String>) -> io::Result<()> {
    let bytes = response_bytes(result.map(Reply::Value));
    write_frame(&mut TimedFd::new(stream.as_raw_fd(), Duration::from_secs(3)), &bytes)
}

fn control(stream: &UnixStream, channel: &Channel, key: String) -> io::Result<()> {
    let attachment = match channel.bind(key, stream) {
        Ok(attachment) => attachment,
        Err(error) => return send(stream, Err(error)),
    };
    let result = (|| {
        // Never send the attachment or pane identity in the bind request.
        // The app checks both against the original writer's offer.
        send(stream, Ok(json!({"attachment":attachment, "instance":channel.instance})))?;
        while let Some(bytes) = read_frame(stream.as_raw_fd(), MAX_FRAME, Duration::from_secs(15))? {
            let operation = decode(&bytes).and_then(|op| channel.operate(&attachment, op));
            send(stream, operation)?;
        }
        Ok(())
    })();
    let mut state = channel.state.lock().unwrap();
    if state.binding.as_ref().is_some_and(|slot| slot.attachment == attachment) {
        state.clear();
        channel.changed.notify_all();
    }
    result
}

pub(super) fn serve(stream: &UnixStream, bytes: &[u8], sessions: &Sessions) -> io::Result<()> {
    match decode(bytes) {
        Ok(Operation::Bind { name, pane, key }) => {
            let channel = sessions.lock().unwrap().get(&name)
                .and_then(Option::as_ref).filter(|entry| entry.attached)
                .and_then(|entry| entry.panes.get(&pane)?.remote.clone());
            match channel {
                Some(channel) => control(stream, &channel, key),
                None => send(stream, Err(UNAVAILABLE.into())),
            }
        }
        Ok(Operation::Request { review }) => {
            let pid = peer_pid(stream).ok_or_else(|| io::Error::other(UNAVAILABLE))?;
            let Some(sid) = session_id(pid) else { return send(stream, Err(UNAVAILABLE.into())); };
            // The peer supplies no workspace name or pane number. The Linux
            // session leader must be the original shell of exactly one pane.
            let channels: Vec<_> = sessions.lock().unwrap().values().flatten()
                .filter(|entry| entry.attached)
                .flat_map(|entry| entry.panes.values())
                .filter(|pane| pane.session.shell_pid == Some(sid))
                .filter_map(|pane| pane.remote.clone()).collect();
            let [channel] = channels.as_slice() else { return send(stream, Err(UNAVAILABLE.into())); };
            match channel.submit(stream, pid, review) {
                Ok(()) => Ok(()),
                Err(error) => send(stream, Err(error)),
            }
        }
        _ => send(stream, Err(UNAVAILABLE.into())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decisions_use_a_separate_bounded_protocol() {
        assert!(matches!(decode(br#"{"version":3,"permission":{"op":"decide","ticket":"abc","allow":false}}"#),
                         Ok(Operation::Decide { allow: false, .. })));
        for frame in [
            r#"{"version":1,"permission":{"op":"decide","ticket":"abc","allow":true}}"#,
            r#"{"version":3,"permission":{"op":"decide","ticket":"abc","allow":"true"}}"#,
            r#"{"version":3,"permission":{"op":"decide","ticket":"abc","allow":true,"command":"pwd"}}"#,
            r#"{"version":3,"permission":{"op":"request","pane":1,"review":{"agent":"codex","command":"pwd"}}}"#,
            r#"{"version":3,"permission":{"op":"next"},"local":{}}"#,
        ] {
            assert!(decode(frame.as_bytes()).is_err());
        }
        assert!(decode(&vec![b' '; MAX_FRAME + 1]).is_err());
    }

    #[test]
    fn an_unused_offer_expires_without_owning_the_writer_or_erasing_recent_receipts() {
        let (writer, _reader) = UnixStream::pair().unwrap();
        let writer = Arc::new(writer);
        let mut state = State::default();
        for n in 0..=RECEIPT_LIMIT { state.record(n.to_string(), "cancelled"); }
        state.binding = Some(Binding {
            key: Some("offered".into()), deadline: Instant::now(),
            attachment: "first".into(), data: Arc::downgrade(&writer), control: None, pending: None,
        });
        assert_eq!(Arc::strong_count(&writer), 1);
        assert!(state.binding().is_none());
        assert!(state.binding.is_none());
        assert_eq!(state.receipts.len(), RECEIPT_LIMIT);
        assert_eq!(state.receipts.front().unwrap().0, "1");
    }
}
