//! The PTY stays in this process. Each framed connection can attach to one
//! workspace and owns its writer slot until EOF, timeout, or explicit end.
use crate::session::{Session, SessionConfig, ShellIntegration};
use crate::{Reply, Request, dispatch_session, response_bytes};
use serde::Deserialize;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs::{self, DirBuilder, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, RawFd};
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const VERSION: u32 = 1;
const MAX_SESSIONS: usize = 32;
// Data, optional approvals, and optional output notifications each get a
// connection. The remaining slots cover listings, startup, and handoff.
// Linux also accepts one waiting permission hook from each shell session.
const CONNECTIONS_PER_PANE: usize = 3 + cfg!(target_os = "linux") as usize;
const EXTRA_CONNECTIONS: usize = 16;
const MAX_IMAGE: usize = 32 * 1024 * 1024;
const FRAME_TIMEOUT: Duration = Duration::from_secs(20);
const CONNECTION_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

#[cfg(target_os = "macos")]
mod local;
mod layout;
#[cfg(target_os = "linux")]
mod remote;
mod updates;

use layout::{Layout, Placement, Starter};

#[derive(Deserialize)]
struct Frame {
    version: u32,
    #[serde(flatten)]
    action: Action,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Action {
    Hello,
    List,
    Create {
        name: String,
        #[serde(flatten)]
        launch: Launch,
    },
    Attach {
        name: String,
    },
    Call {
        request: Request,
    },
    CreateLayout {
        name: String,
        #[serde(flatten)]
        launch: Launch,
    },
    CreateStarter(StarterRequest),
    AttachLayout { name: String },
    AttachListed(ListedWorkspace),
    SaveLayout { layout: Layout },
    AddPane { relative_to: u32, placement: Placement },
    EndPanes { panes: Vec<u32> },
    PaneCall { pane: u32, request: Request },
    PaneImage { pane: u32, image: u32, bytes: usize },
    #[cfg(target_os = "linux")]
    PreparePermissionReview { pane: u32 },
    PreparePaneUpdates { pane: u32 },
    PrepareUpdates,
    SubscribeUpdates {
        name: String,
        key: String,
    },
    WaitUpdate,
    Image {
        image: u32,
        bytes: usize,
    },
    End(EndWorkspace),
}

// A request that appears to target specific panes must never fall through
// to the operation that ends the whole group.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EndWorkspace {}

// A separate operation keeps older helpers from ignoring an identity field
// and silently opening a different group with the same name.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ListedWorkspace {
    name: String,
    workspace_id: String,
    #[serde(default)]
    supports_stacks: bool,
}

struct Pane {
    session: Arc<Session>,
    updates: Option<Arc<updates::Subscription>>,
    #[cfg(target_os = "macos")]
    local: Option<Arc<local::Workspace>>,
    #[cfg(target_os = "linux")]
    remote: Option<Arc<remote::Channel>>,
}

impl Pane {
    fn revoke_channels(&mut self) {
        #[cfg(target_os = "linux")]
        if let Some(channel) = &self.remote { channel.revoke(); }
        if let Some(subscription) = self.updates.take() {
            subscription.revoke();
        }
    }

    fn instance(&self) -> Option<&str> {
        #[cfg(target_os = "macos")]
        if let Some(local) = &self.local {
            return Some(&local.instance);
        }
        None
    }
}

/// Every pane starts from the original, trusted launch settings. The shell's
/// reported directory and other terminal output cannot alter a new launch.
struct Template {
    id: String,
    shell: String,
    cwd: Option<String>,
    scrollback: usize,
    integration: Option<ShellIntegration>,
}

impl Template {
    fn launch(&self) -> Result<Pane, String> {
        let session = Arc::new(Session::new_configured(
            100, 30, false, self.scrollback,
            SessionConfig {
                shell: Some(self.shell.clone()),
                cwd: self.cwd.clone(),
                integration: self.integration.clone(),
                restored_text: None,
                workspace: true,
            },
        )?);
        #[cfg(target_os = "macos")]
        let local = self.integration.as_ref()
            .map(|_| local::Workspace::new(&session, Path::new(&self.shell))).transpose()
            .map_err(|error| failed_local_launch(&session, error))?;
        Ok(Pane {
            session,
            updates: None,
            #[cfg(target_os = "linux")]
            remote: None,
            #[cfg(target_os = "macos")]
            local,
        })
    }
}

#[cfg(target_os = "macos")]
fn failed_local_launch(session: &Session, mut error: String) -> String {
    // Session::drop also stops a live child. Close explicitly here so a
    // deferred cleanup warning reaches the person who requested the pane.
    if let Err(warning) = session.close() { error.push('\n'); error.push_str(&warning); }
    error
}

struct Entry {
    template: Arc<Template>,
    attached: bool,
    starting: bool,
    panes: BTreeMap<u32, Pane>,
    next_id: u32,
    layout: Layout,
}

impl Entry {
    fn start(
        template: Arc<Template>, starter: Option<Starter>,
        mut launch: impl FnMut(&Template) -> Result<Pane, String>,
    ) -> Result<Self, String> {
        let count = starter.map_or(1, Starter::count) as u32;
        let mut panes = BTreeMap::<u32, Pane>::new();
        for id in 1..=count {
            match launch(&template) {
                Ok(pane) => { panes.insert(id, pane); }
                Err(error) if panes.is_empty() => return Err(error),
                Err(error) => {
                    // Keep every slot reserved through cleanup. Shell startup
                    // files may have run before a later shell failed.
                    let warnings = Session::close_group(panes.values().map(|p| p.session.as_ref()));
                    let mut message = format!("Could not start shell {id} of {count}. {error} No workspace was saved. Earlier shell startup files may have run.");
                    for warning in warnings { message.push('\n'); message.push_str(&warning); }
                    return Err(message);
                }
            }
        }
        Ok(Self {
            template, attached: true, starting: false, panes, next_id: count + 1,
            layout: starter.map_or_else(Layout::new, Starter::layout),
        })
    }

    // The oldest surviving pane identifies a review-enabled workspace in
    // listings. Bind and receipt lookups always use the individual instance.
    fn instance(&self) -> Option<&str> {
        self.panes.first_key_value()?.1.instance()
    }
}

enum Slot {
    Starting(usize),
    Ready(Entry),
}

impl Slot {
    fn ready(&self) -> Option<&Entry> {
        match self { Self::Starting(_) => None, Self::Ready(entry) => Some(entry) }
    }

    fn ready_mut(&mut self) -> Option<&mut Entry> {
        match self { Self::Starting(_) => None, Self::Ready(entry) => Some(entry) }
    }
}

type Registry = BTreeMap<String, Slot>;
struct Sessions {
    registry: Mutex<Registry>,
    pty_limit: usize,
}

impl Sessions {
    fn new(pty_limit: usize) -> Self {
        Self { registry: Mutex::default(), pty_limit }
    }

    fn entries(&self) -> MutexGuard<'_, Registry> {
        self.registry.lock().unwrap_or_else(|e| e.into_inner())
    }
}

fn has_protocol_version(bytes: &[u8], version: u32) -> bool {
    #[derive(Deserialize)]
    struct Header { version: u32 }
    serde_json::from_slice::<Header>(bytes).is_ok_and(|header| header.version == version)
}

#[cfg(test)]
impl Default for Sessions {
    fn default() -> Self {
        Self::new(MAX_SESSIONS)
    }
}

fn check_capacity(entries: &Registry, count: usize, limit: usize) -> Result<(), String> {
    let in_use: usize = entries.values().map(|slot| match slot {
        Slot::Starting(reserved) => *reserved,
        Slot::Ready(entry) => entry.panes.len() + usize::from(entry.starting),
    }).sum();
    if count > limit.saturating_sub(in_use) {
        let reason = if limit < MAX_SESSIONS { " (limited by available file descriptors)" } else { "" };
        return Err(format!(
            "Workspace pane limit exceeded. This account is using {in_use} of {limit} slots{reason}. End unused panes or choose a smaller layout."
        ));
    }
    Ok(())
}

/// Hold the name and all requested slots while opening PTYs off the registry lock.
struct StartingWorkspace<'a> {
    sessions: &'a Sessions,
    name: String,
}

impl<'a> StartingWorkspace<'a> {
    fn reserve(sessions: &'a Sessions, name: &str, starter: Option<Starter>) -> Result<Self, String> {
        workspace_name(name)?;
        let count = starter.map_or(1, Starter::count);
        let mut entries = sessions.entries();
        if let Some(slot) = entries.get(name) {
            return Err(match slot {
                Slot::Starting(_) => "This workspace is still starting. List workspaces again shortly.",
                Slot::Ready(_) => "A workspace with this name already exists. Attach to it instead.",
            }.into());
        }
        check_capacity(&entries, count, sessions.pty_limit)?;
        entries.insert(name.into(), Slot::Starting(count));
        Ok(Self { sessions, name: name.into() })
    }
}

impl Drop for StartingWorkspace<'_> {
    fn drop(&mut self) {
        let mut entries = self.sessions.entries();
        if matches!(entries.get(&self.name), Some(Slot::Starting(_))) {
            entries.remove(&self.name);
        }
    }
}

// A distinct operation keeps an older daemon from ignoring a layout choice
// and silently creating one shell. No free-form commands or per-pane options.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StarterRequest {
    name: String,
    starter: Starter,
    cwd: Option<String>,
    shell: Option<String>,
    scrollback: Option<usize>,
}

#[derive(Deserialize)]
struct Launch {
    cwd: Option<String>,
    shell: Option<String>,
    scrollback: Option<usize>,
}

/// Only this data worker can change the attached group's membership. Never
/// hold the registry while waiting on a session model, control state or PTY.
struct Attachment<'a> {
    sessions: &'a Sessions,
    name: String,
    template: Arc<Template>,
    layouts: bool,
    #[cfg(target_os = "macos")]
    reviews: Option<local::Reviews>,
}

impl Drop for Attachment<'_> {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        let retired = self.reviews.take().map(local::Reviews::revoke).unwrap_or_default();
        if let Ok(entry) = self.entry(&mut self.sessions.entries()) {
            for pane in entry.panes.values_mut() { pane.revoke_channels(); }
            entry.starting = false;
            entry.attached = false;
        }
        // Only close old control sockets after publishing the vacant writer.
        #[cfg(target_os = "macos")]
        for control in retired {
            let _ = control.shutdown(std::net::Shutdown::Both);
        }
    }
}

impl Attachment<'_> {
    fn entry<'b>(&self, entries: &'b mut Registry) -> Result<&'b mut Entry, String> {
        entries.get_mut(&self.name).and_then(Slot::ready_mut)
            .filter(|entry| entry.attached && Arc::ptr_eq(&entry.template, &self.template))
            .ok_or_else(|| "Workspace attachment is unavailable.".into())
    }

    fn require_layout(&self) -> Result<(), String> {
        if self.layouts { Ok(()) } else { Err("Open the workspace with layout support first.".into()) }
    }

    fn pane<'b>(&self, entries: &'b mut Registry, id: Option<u32>) -> Result<&'b mut Pane, String> {
        let entry = self.entry(entries)?;
        let pane = match (self.layouts, id) {
            (true, Some(id)) => entry.panes.get_mut(&id),
            (false, None) if entry.panes.len() == 1 => entry.panes.values_mut().next(),
            _ => None,
        };
        pane.ok_or_else(|| "Choose a live pane in this workspace.".into())
    }

    fn session(&self, id: Option<u32>) -> Result<Arc<Session>, String> {
        Ok(Arc::clone(&self.pane(&mut self.sessions.entries(), id)?.session))
    }

    fn opening_reply(&self) -> Result<serde_json::Value, String> {
        self.require_layout()?;
        let layout = self.entry(&mut self.sessions.entries())?.layout.clone();
        // Bind the optional geometry to this writer, including when the
        // local review channel opens a different connection from hello.
        Ok(json!({"layout":layout, "workspace_id":self.template.id,
                  "supports_window_size":cfg!(target_os = "macos")}))
    }

    fn save(&self, layout: Layout) -> Result<(), String> {
        self.require_layout()?;
        let mut entries = self.sessions.entries();
        let entry = self.entry(&mut entries)?;
        layout.validate(entry.panes.keys().copied())?;
        entry.layout = layout;
        Ok(())
    }

    fn add(&mut self, relative_to: u32, placement: Placement) -> Result<serde_json::Value, String> {
        self.require_layout()?;
        let (id, layout) = {
            let mut entries = self.sessions.entries();
            check_capacity(&entries, 1, self.sessions.pty_limit)?;
            let entry = self.entry(&mut entries)?;
            if entry.panes.len() >= layout::MAX_PANES {
                return Err("This workspace already has 8 panes.".into());
            }
            let id = entry.next_id;
            let layout = entry.layout.adding(id, relative_to, placement)?;
            entry.next_id = id.checked_add(1).ok_or("Workspace pane IDs exhausted.")?;
            entry.starting = true;
            (id, layout)
        };
        // Keep the reservation until insertion, including during local
        // identity checks. Failed starts never change the saved layout.
        let outcome = (|| {
            let pane = self.template.launch()?;
            let reply = json!({"pane":id, "layout":layout});
            #[cfg(target_os = "macos")]
            let reply = if let Some(local) = &pane.local {
                let control = self.reviews.as_mut().ok_or_else(|| "Missing local workspace connection.".to_owned())
                    .and_then(|reviews| reviews.open(id, local))
                    .map_err(|error| failed_local_launch(&pane.session, error))?;
                let mut reply = reply;
                reply["controls"] = json!([control]);
                reply
            } else { reply };
            Ok::<_, String>((pane, reply))
        })();
        let mut entries = self.sessions.entries();
        let entry = self.entry(&mut entries)?;
        entry.starting = false;
        let (pane, reply) = outcome?;
        entry.panes.insert(id, pane);
        entry.layout = layout;
        Ok(reply)
    }

    fn end(&mut self, panes: Option<Vec<u32>>) -> Result<serde_json::Value, String> {
        let (next, closing) = {
            let mut entries = self.sessions.entries();
            let entry = self.entry(&mut entries)?;
            let next = if let Some(ids) = &panes {
                self.require_layout()?;
                Some(entry.layout.removing(ids)?)
            } else { None };
            let closing = entry.panes.iter_mut()
                .filter(|(id, _)| panes.as_ref().is_none_or(|ids| ids.contains(id)))
                .map(|(&id, pane)| {
                    pane.revoke_channels();
                    (id, Arc::clone(&pane.session))
                }).collect::<Vec<_>>();
            (next, closing)
        };
        #[cfg(target_os = "macos")]
        if let Some(reviews) = &mut self.reviews {
            for (id, _) in &closing { reviews.remove(*id); }
        }
        // Keep the slots reserved until all children have been handed to the
        // reaper. Closing has committed even if cleanup produces a warning.
        let warnings = Session::close_group(closing.iter().map(|(_, session)| session.as_ref()));
        let mut reply = json!({});
        let mut entries = self.sessions.entries();
        let entry = self.entry(&mut entries)?;
        if let Some(layout) = next {
            for (id, _) in &closing { entry.panes.remove(id); }
            reply["layout"] = json!(layout);
            entry.layout = layout;
        } else {
            entries.remove(&self.name);
        }
        if !warnings.is_empty() { reply["cleanup_warning"] = json!(warnings.join("\n")); }
        Ok(reply)
    }
}

fn random_id() -> Result<String, String> {
    let mut bytes = [0u8; 32];
    // SAFETY: bytes is a writable buffer smaller than getentropy's 256-byte limit.
    if unsafe { libc::getentropy(bytes.as_mut_ptr().cast(), bytes.len()) } != 0 {
        return Err("Cannot create a workspace identity.".into());
    }
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn workspace_name(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name.len() > 64
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        || !name.as_bytes()[0].is_ascii_alphanumeric()
    {
        return Err("Use 1–64 letters, digits, dots, hyphens, or underscores, starting with a letter or digit.".into());
    }
    Ok(())
}

fn create<'a>(
    sessions: &'a Sessions,
    name: String,
    launch: Launch,
    integration: Option<ShellIntegration>,
    layouts: bool,
    starter: Option<Starter>,
) -> Result<Attachment<'a>, String> {
    let _reservation = StartingWorkspace::reserve(sessions, &name, starter)?;
    let template = Arc::new(Template {
        id: random_id()?,
        shell: launch.shell
            .or_else(|| std::env::var("SHELL").ok().filter(|path| !path.is_empty()))
            .unwrap_or_else(|| "/bin/sh".to_owned()),
        cwd: launch.cwd,
        scrollback: launch.scrollback.unwrap_or(5000),
        integration,
    });
    let entry = Entry::start(Arc::clone(&template), starter, Template::launch)?;
    sessions.entries().insert(name.clone(), Slot::Ready(entry));
    Ok(Attachment {
        sessions, name, template, layouts,
        #[cfg(target_os = "macos")]
        reviews: None,
    })
}

enum ClientLayout {
    Single,
    Tabs { supports_stacks: bool },
}

fn attach<'a>(
    sessions: &'a Sessions,
    name: String,
    instance: Option<&str>,
    workspace_id: Option<&str>,
    client: ClientLayout,
) -> Result<Attachment<'a>, String> {
    workspace_name(&name)?;
    let mut entries = sessions.entries();
    let entry = entries
        .get_mut(&name)
        .ok_or("Workspace is unavailable. Its daemon may have stopped.")?
        .ready_mut()
        .ok_or("Workspace is still starting. Try again shortly.")?;
    if workspace_id.is_some_and(|id| id != entry.template.id) {
        return Err("This workspace was replaced. List workspaces again to choose the new one.".into());
    }
    if entry.instance() != instance {
        return Err("This workspace requires its current local AkiTTY attachment. List workspaces again.".into());
    }
    if entry.attached {
        return Err("Workspace is already attached. Detach the other client and try again.".into());
    }
    let layouts = matches!(client, ClientLayout::Tabs { .. });
    if !layouts && entry.panes.len() > 1 {
        return Err("This workspace has multiple panes. Attach with a version of AkiTTY that supports workspace layouts.".into());
    }
    // Reject an older client before it takes the writer or resets a PTY's
    // presentation state. It cannot safely edit the saved row geometry.
    if !matches!(client, ClientLayout::Tabs { supports_stacks: true }) && entry.layout.has_stacks() {
        return Err("This workspace has stacked panes. Attach with a version of AkiTTY that supports stacked panes.".into());
    }
    let models: Vec<_> = entry.panes.values().map(|pane| Arc::clone(&pane.session)).collect();
    entry.attached = true;
    let attachment = Attachment {
        sessions, name, layouts, template: Arc::clone(&entry.template),
        #[cfg(target_os = "macos")]
        reviews: None,
    };
    drop(entries);
    for session in models { session.prepare_workspace_attach()?; }
    Ok(attachment)
}

fn helper_capabilities(pty_limit: usize) -> serde_json::Value {
    #[cfg(target_os = "linux")]
    let permission_protocol = Some(remote::VERSION);
    #[cfg(not(target_os = "linux"))]
    let permission_protocol = None::<u32>;
    json!({
        "protocol": VERSION, "helper": env!("CARGO_PKG_VERSION"),
        "local_approval": cfg!(target_os = "macos"),
        "output_updates": true, "workspace_layouts": true, "workspace_starters": true,
        "workspace_ids": true, "workspace_stacks": true,
        "pane_limit": layout::MAX_PANES.min(pty_limit), "pty_limit": pty_limit,
        "ssh_permission_protocol": permission_protocol,
    })
}

fn handle_action<'a>(
    action: Action,
    sessions: &'a Sessions,
    attached: &mut Option<Attachment<'a>>,
    _writer: Option<&Arc<UnixStream>>,
) -> Result<Reply, String> {
    let data = match action {
        Action::Hello => helper_capabilities(sessions.pty_limit),
        Action::List => {
            // Never wait for a terminal model under the shared registry lock.
            let entries = sessions.entries().iter().filter_map(|(name, entry)| {
                let entry = entry.ready()?;
                let models = entry.panes.values().map(|pane| Arc::clone(&pane.session)).collect::<Vec<_>>();
                Some((name.clone(), entry.template.id.clone(), entry.attached, models, entry.instance().map(str::to_owned)))
            }).collect::<Vec<_>>();
            let mut items = Vec::with_capacity(entries.len());
            for (name, workspace_id, attached, models, instance) in entries {
                let mut exited = true;
                let mut unavailable = false;
                let mut idle_seconds = None;
                for session in &models {
                    let Ok((finished, age)) = session.workspace_status() else {
                        // One failed pane must not hide other workspaces.
                        unavailable = true;
                        exited = false;
                        break;
                    };
                    exited &= finished;
                    idle_seconds = idle_seconds.into_iter().chain(age).min();
                }
                items.push(json!({"name":name, "workspace_id":workspace_id, "attached":attached,
                                  "pane_count":models.len(), "idle_seconds":idle_seconds,
                                  "exited":exited, "unavailable":unavailable, "approval_instance":instance}));
            }
            json!(items)
        }
        Action::Create { .. } | Action::Attach { .. } | Action::CreateLayout { .. }
        | Action::CreateStarter(_) | Action::AttachLayout { .. } | Action::AttachListed(_) => {
            if attached.is_some() {
                return Err("Detach before opening another workspace.".into());
            }
            let layouts = !matches!(action, Action::Create { .. } | Action::Attach { .. });
            let owner = match action {
                Action::Create { name, launch } | Action::CreateLayout { name, launch } =>
                    create(sessions, name, launch, None, layouts, None)?,
                Action::CreateStarter(StarterRequest { name, starter, shell, cwd, scrollback }) =>
                    create(sessions, name, Launch { shell, cwd, scrollback }, None, true, Some(starter))?,
                Action::Attach { name } => attach(sessions, name, None, None, ClientLayout::Single)?,
                Action::AttachLayout { name } =>
                    attach(sessions, name, None, None, ClientLayout::Tabs { supports_stacks: false })?,
                Action::AttachListed(listed) => attach(sessions, listed.name, None, Some(&listed.workspace_id),
                    ClientLayout::Tabs { supports_stacks: listed.supports_stacks })?,
                _ => unreachable!(),
            };
            let response = if layouts { owner.opening_reply()? } else { json!({}) };
            *attached = Some(owner);
            response
        }
        Action::Call { .. } | Action::PaneCall { .. } => {
            let (pane, request) = match action {
                Action::Call { request } => (None, request),
                Action::PaneCall { pane, request } => (Some(pane), request),
                _ => unreachable!(),
            };
            let session = attached.as_ref().ok_or("Attach to a workspace first.")?.session(pane)?;
            // The request's numeric ID belongs to the client's ABI envelope.
            // Authority comes only from this connection's attachment.
            return match request {
                Request::Snapshot { .. }
                | Request::RecentText { .. }
                | Request::Theme { .. }
                | Request::ProgramChrome { .. }
                | Request::Input { .. }
                | Request::InputBytes { .. }
                | Request::Resize { .. }
                | Request::CellSize { .. }
                | Request::Select { .. }
                | Request::Scroll { .. }
                | Request::Find { .. } => dispatch_session(request, &session, true),
                _ => Err("This operation is unavailable in workspaces.".into()),
            };
        }
        #[cfg(target_os = "linux")]
        Action::PreparePermissionReview { pane } => {
            let attachment = attached.as_ref().ok_or("Attach to a workspace first.")?;
            remote::offer(attachment, pane, _writer.ok_or("Missing workspace writer.")?)?
        }
        Action::PrepareUpdates | Action::PreparePaneUpdates { .. } => {
            let attachment = attached.as_ref().ok_or("Attach to a workspace first.")?;
            let id = if let Action::PreparePaneUpdates { pane } = action { Some(pane) } else { None };
            let key = random_id()?;
            let mut entries = sessions.entries();
            let pane = attachment.pane(&mut entries, id)?;
            if pane.updates.is_some() {
                return Err("This attachment already requested updates.".into());
            }
            pane.updates = Some(Arc::new(updates::Subscription::new(key.clone())));
            json!({"key": key})
        }
        Action::SubscribeUpdates { .. } | Action::WaitUpdate => {
            return Err("Start workspace updates on a new connection.".into());
        }
        Action::SaveLayout { layout } => {
            attached.as_ref().ok_or("Attach to a workspace first.")?.save(layout)?;
            json!({})
        }
        Action::AddPane { relative_to, placement } => {
            attached.as_mut().ok_or("Attach to a workspace first.")?.add(relative_to, placement)?
        }
        Action::EndPanes { panes } => {
            attached.as_mut().ok_or("Attach to a workspace first.")?.end(Some(panes))?
        }
        Action::End(_) => {
            let mut attachment = attached.take().ok_or("Attach to a workspace first.")?;
            attachment.end(None)?
        }
        Action::Image { .. } | Action::PaneImage { .. } => unreachable!("image requests use a raw response"),
    };
    Ok(Reply::Value(data))
}

enum Response {
    Payload(Vec<u8>),
    Image(Arc<Vec<u8>>),
}

impl Response {
    fn write_to(&self, writer: &mut impl Write) -> io::Result<()> {
        match self {
            Self::Payload(bytes) => write_frame(writer, bytes),
            Self::Image(pixels) => {
                // The zero byte distinguishes raw pixels from a JSON error.
                writer.write_all(&((1 + pixels.len()) as u32).to_be_bytes())?;
                writer.write_all(&[0])?;
                writer.write_all(pixels)?;
                writer.flush()
            }
        }
    }
}

fn respond_to_frame<'a>(
    bytes: &[u8],
    sessions: &'a Sessions,
    attached: &mut Option<Attachment<'a>>,
    writer: Option<&Arc<UnixStream>>,
) -> Response {
    let result = (|| {
        let frame: Frame =
            serde_json::from_slice(bytes).map_err(|_| "Invalid workspace request.")?;
        if frame.version != VERSION {
            return Err(
                "Incompatible workspace protocol. Install a matching AkiTTY workspace helper."
                    .into(),
            );
        }
        let image_request = match frame.action {
            Action::Image { image, bytes } => Some((None, image, bytes)),
            Action::PaneImage { pane, image, bytes } => Some((Some(pane), image, bytes)),
            _ => None,
        };
        if let Some((pane, image, bytes)) = image_request {
            let session = attached.as_ref().ok_or("Attach to a workspace first.")?.session(pane)?;
            if bytes == 0 || bytes > MAX_IMAGE {
                return Err("Invalid workspace image size.".into());
            }
            let pixels = session
                .image_pixels(image)
                .filter(|pixels| pixels.len() == bytes)
                .ok_or("Workspace image no longer available.")?;
            return Ok(Response::Image(pixels));
        }
        let reply = handle_action(frame.action, sessions, attached, writer);
        Ok(Response::Payload(response_bytes(reply)))
    })();
    result.unwrap_or_else(|error| Response::Payload(response_bytes(Err(error))))
}

fn read_frame(
    fd: RawFd,
    limit: usize,
    first_byte_timeout: Duration,
) -> io::Result<Option<Vec<u8>>> {
    let mut size = [0; 4];
    let mut idle = TimedFd::new(fd, first_byte_timeout);
    idle.wait_ready(libc::POLLIN)?;
    // Take as much of the length as is already available. Only the first
    // read uses the idle deadline, even if the header arrives in pieces.
    let received = idle.read(&mut size)?;
    if received == 0 { return Ok(None); }
    let mut reader = TimedFd::frame(fd);
    reader.read_exact(&mut size[received..])?;
    let size = u32::from_be_bytes(size) as usize;
    if size == 0 || size > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid workspace frame length",
        ));
    }
    let mut frame = vec![0; size];
    reader.read_exact(&mut frame)?;
    Ok(Some(frame))
}

fn write_frame(writer: &mut impl Write, data: &[u8]) -> io::Result<()> {
    // Keep short acknowledgements and hints in one write. Large screen
    // updates still go straight from the response buffer to the transport.
    let size = (data.len() as u32).to_be_bytes();
    if data.len() <= 256 {
        let mut frame = [0u8; 4 + 256];
        frame[..4].copy_from_slice(&size);
        frame[4..4 + data.len()].copy_from_slice(data);
        writer.write_all(&frame[..4 + data.len()])?;
    } else {
        writer.write_all(&size)?;
        writer.write_all(data)?;
    }
    writer.flush()
}

fn serve_client(stream: UnixStream, sessions: &Sessions) -> io::Result<()> {
    let stream = Arc::new(stream);
    stream.set_nonblocking(true)?;
    let fd = stream.as_raw_fd();
    let mut attached = None;
    let mut next = read_frame(fd, crate::MAX_REQUEST, CONNECTION_IDLE_TIMEOUT)?;
    if let Some(bytes) = next.as_deref()
        && let Ok(Frame { version: VERSION, action: Action::SubscribeUpdates { name, key } }) =
            serde_json::from_slice(bytes)
    {
        return updates::serve(&stream, sessions, &name, &key);
    }
    #[cfg(target_os = "linux")]
    if let Some(request) = next.as_deref()
        && remote::is_handshake(request)
    {
        return remote::serve(&stream, request, sessions);
    }
    #[cfg(target_os = "macos")]
    if let Some(request) = next.as_deref()
        && local::is_handshake(request)
    {
        // Only a direct authenticated connection can start protocol 2.
        // A bound control socket never enters the terminal request loop.
        if !local::handshake(&stream, request, sessions, &mut attached)? {
            return Ok(());
        }
        next = read_frame(fd, crate::MAX_REQUEST, CONNECTION_IDLE_TIMEOUT)?;
    }
    while let Some(request) = next {
        let response = respond_to_frame(&request, sessions, &mut attached, Some(&stream));
        response.write_to(&mut TimedFd::frame(fd))?;
        next = read_frame(fd, crate::MAX_REQUEST, CONNECTION_IDLE_TIMEOUT)?;
    }
    Ok(())
}

fn uid() -> u32 {
    // SAFETY: geteuid has no arguments or memory effects.
    unsafe { libc::geteuid() }
}

fn private_directory(path: &Path) -> io::Result<()> {
    match DirBuilder::new().mode(0o700).create(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_dir() || meta.uid() != uid() || (meta.mode() & 0o777) != 0o700 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "workspace directory must be owned by this user with mode 0700",
        ));
    }
    Ok(())
}

fn peer_is_owner(stream: &UnixStream) -> bool {
    #[cfg(target_os = "macos")]
    {
        let fd = stream.as_raw_fd();
        let (mut user, mut group) = (0, 0);
        // SAFETY: fd belongs to stream and the outputs are live uid_t/gid_t values.
        (unsafe { libc::getpeereid(fd, &mut user, &mut group) }) == 0 && user == uid()
    }
    #[cfg(target_os = "linux")]
    {
        remote::peer_pid(stream).is_some()
    }
}

// Allow ten long-lived descriptors for a PTY and its workers, plus up to
// four per-pane connections. Keep stdio, the lock, listener, one accept
// and the extra handoff connections outside this budget.
const DAEMON_FILES: usize = 6 + EXTRA_CONNECTIONS;
const FILES_PER_PANE: usize = 14;

// Always allow an attempt at one shell, the minimum supported by the workspace protocol.
fn budget_for_files(files: libc::rlim_t) -> usize {
    let available = files.saturating_sub(DAEMON_FILES as libc::rlim_t);
    (available / FILES_PER_PANE as libc::rlim_t).clamp(1, MAX_SESSIONS as libc::rlim_t) as usize
}

// On macOS a low hard limit can leave the descriptor table smaller than
// getrlimit reports. Check the last budgeted index before accepting clients.
#[cfg(target_os = "macos")]
fn usable_slots(listener: &UnixListener, limit: usize) -> usize {
    for slots in (2..=limit).rev() {
        let minimum = (DAEMON_FILES + FILES_PER_PANE * slots - 1) as libc::c_int;
        // SAFETY: the listener remains open and the index is bounded by the pane cap.
        let probe = unsafe { libc::fcntl(listener.as_raw_fd(), libc::F_DUPFD_CLOEXEC, minimum) };
        if probe >= 0 {
            // SAFETY: the duplicate is owned solely by this startup check.
            unsafe { libc::close(probe); }
            return slots;
        }
    }
    1
}

// Finder-launched processes can inherit a soft limit of 256. Thirty-two PTYs
// with workers and paired sockets need over 400 descriptors, plus room for
// simultaneous shell launches. Never change the hard limit or lower a higher
// soft limit. A constrained account can still serve smaller workspaces.
fn prepare_descriptors() -> io::Result<usize> {
    let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    // SAFETY: getrlimit writes a single initialized rlimit.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    #[cfg(target_os = "macos")]
    if limit.rlim_cur < limit.rlim_max.min(768) {
        let raised = libc::rlimit { rlim_cur: limit.rlim_max.min(768), ..limit };
        // SAFETY: raised is a valid rlimit with the unchanged kernel hard limit.
        if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &raised) } == 0 {
            limit = raised;
        } else {
            eprintln!("workspace descriptor allowance remains limited: {}", io::Error::last_os_error());
        }
    }
    Ok(budget_for_files(limit.rlim_cur))
}

fn serve(directory: &Path) -> io::Result<()> {
    let pty_limit = prepare_descriptors().unwrap_or_else(|error| {
        eprintln!("cannot read workspace descriptor allowance, limiting to one pane: {error}");
        1
    });
    private_directory(directory)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(directory.join("owner.lock"))?;
    let meta = lock.metadata()?;
    if !meta.is_file() || meta.uid() != uid() || meta.mode() & 0o777 != 0o600 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "invalid workspace lock file",
        ));
    }
    // SAFETY: fd is valid and remains open for the daemon lifetime.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let path = directory.join("session.sock");
    match fs::symlink_metadata(&path) {
        Ok(meta) if meta.file_type().is_socket() && meta.uid() == uid() => fs::remove_file(&path)?,
        Ok(_) => {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "invalid workspace socket file",
            ));
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let listener = UnixListener::bind(&path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    #[cfg(target_os = "macos")]
    let pty_limit = usable_slots(&listener, pty_limit);
    let client_limit = CONNECTIONS_PER_PANE * pty_limit + EXTRA_CONNECTIONS;
    let sessions = Arc::new(Sessions::new(pty_limit));
    let clients = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming() {
        let stream = match stream {
            Ok(stream) => stream,
            Err(error) => {
                // A failed accept must not drop the daemon's existing PTYs.
                eprintln!("workspace connection accept: {error}");
                std::thread::sleep(Duration::from_millis(100));
                continue;
            }
        };
        if !peer_is_owner(&stream) || clients.load(Ordering::Relaxed) >= client_limit {
            continue;
        }
        let (sessions, count) = (Arc::clone(&sessions), Arc::clone(&clients));
        clients.fetch_add(1, Ordering::Relaxed);
        if std::thread::Builder::new()
            .name("workspace-client".into())
            .spawn(move || {
                struct Connection(Arc<AtomicUsize>);
                impl Drop for Connection {
                    fn drop(&mut self) {
                        self.0.fetch_sub(1, Ordering::Relaxed);
                    }
                }
                let _connection = Connection(count);
                let _ = serve_client(stream, &sessions);
            })
            .is_err()
        {
            clients.fetch_sub(1, Ordering::Relaxed);
        }
    }
    Ok(())
}

fn connect(directory: &Path) -> io::Result<UnixStream> {
    private_directory(directory)?;
    let path = directory.join("session.sock");
    let open = || {
        let stream = UnixStream::connect(&path)?;
        if !peer_is_owner(&stream) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "workspace daemon has a different owner",
            ));
        }
        Ok(stream)
    };
    let allow_start = |error: &io::Error| {
        matches!(
            error.kind(),
            io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
        )
    };
    match open() {
        Ok(stream) => return Ok(stream),
        Err(error) if allow_start(&error) => {}
        Err(error) => return Err(error),
    }
    let mut command = Command::new(std::env::current_exe()?);
    command
        .arg("serve")
        .env_remove("AKITTY_AGENT_TOKEN")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    // SAFETY: after fork only the async-signal-safe setsid is called before exec.
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    // Only the relay that attempts startup creates this worker. It reaps a
    // losing starter or a failed daemon while the relay remains attached.
    let _ = std::thread::Builder::new()
        .name("workspace-starter".into())
        .spawn(move || {
            let _ = child.wait();
        });
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        match open() {
            Ok(stream) => return Ok(stream),
            Err(error) if allow_start(&error) && Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(error) => return Err(error),
        }
    }
}

/// F_SETFL also changes descriptors retained by the process that launched
/// the relay. Undo only our own O_NONBLOCK change on return or early error.
struct RelayMode<'a> {
    fd: BorrowedFd<'a>,
    changed: bool,
}

impl<'a> RelayMode<'a> {
    fn acquire(fd: BorrowedFd<'a>) -> io::Result<Self> {
        let changed = Self::set(fd, true)?;
        Ok(Self { fd, changed })
    }

    fn set(fd: BorrowedFd<'_>, enabled: bool) -> io::Result<bool> {
        let fd = fd.as_raw_fd();
        // SAFETY: the borrowed descriptor is live and F_GETFL takes no argument.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 { return Err(io::Error::last_os_error()); }
        let next = if enabled { flags | libc::O_NONBLOCK } else { flags & !libc::O_NONBLOCK };
        if flags == next { return Ok(false); }
        // SAFETY: F_SETFL takes the integer flags of this same live descriptor.
        if unsafe { libc::fcntl(fd, libc::F_SETFL, next) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(true)
    }
}

impl Drop for RelayMode<'_> {
    fn drop(&mut self) {
        if self.changed && let Err(error) = Self::set(self.fd, false) {
            let _ = writeln!(io::stderr(), "workspace relay could not restore stream mode: {error}");
        }
    }
}

/// The first read has its own idle budget. One absolute deadline then
/// covers the remaining header and payload, including partial transfers.
/// The caller owns the nonblocking descriptor for the frame's lifetime.
struct TimedFd {
    fd: RawFd,
    deadline: Instant,
}

impl TimedFd {
    fn remaining(&self) -> io::Result<Duration> {
        self.deadline.checked_duration_since(Instant::now()).ok_or_else(|| {
            io::Error::new(io::ErrorKind::TimedOut, "workspace relay timed out")
        })
    }

    fn wait_ready(&self, events: libc::c_short) -> io::Result<()> {
        loop {
            let remaining = self.remaining()?;
            let mut fd = libc::pollfd {
                fd: self.fd,
                events,
                revents: 0,
            };
            let millis = remaining.as_millis().clamp(1, libc::c_int::MAX as u128);
            // SAFETY: fd is live writable storage for one pollfd.
            let ready = unsafe { libc::poll(&mut fd, 1, millis as libc::c_int) };
            if ready == 0 {
                continue;
            }
            if ready > 0 {
                if fd.revents & libc::POLLNVAL != 0 {
                    return Err(io::Error::from_raw_os_error(libc::EBADF));
                }
                // Read even on hangup to drain the last bytes or observe EOF.
                if fd.revents & events != 0 || (events == libc::POLLIN && fd.revents & libc::POLLHUP != 0) {
                    return Ok(());
                }
                return Err(io::Error::new(io::ErrorKind::BrokenPipe, "workspace stream unavailable"));
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted
                && error.kind() != io::ErrorKind::WouldBlock
            {
                return Err(error);
            }
        }
    }

    fn transfer(
        &self,
        events: libc::c_short,
        operation: impl Fn() -> libc::ssize_t,
    ) -> io::Result<usize> {
        // The stream or relay sets O_NONBLOCK before the first frame. A
        // payload usually follows its length immediately. Only wait if the
        // transfer stalls, checking the same deadline even on short I/O.
        loop {
            self.remaining()?;
            let count = operation();
            if count >= 0 {
                return Ok(count as usize);
            }
            let error = io::Error::last_os_error();
            match error.kind() {
                io::ErrorKind::Interrupted => continue,
                io::ErrorKind::WouldBlock => self.wait_ready(events)?,
                _ => return Err(error),
            }
        }
    }

    fn frame(fd: RawFd) -> Self {
        Self::new(fd, FRAME_TIMEOUT)
    }

    fn new(fd: RawFd, timeout: Duration) -> Self {
        Self {
            fd,
            deadline: Instant::now() + timeout,
        }
    }
}

impl Read for TimedFd {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        // SAFETY: bytes is writable and stays alive for the synchronous read.
        let (pointer, len) = (bytes.as_mut_ptr(), bytes.len());
        self.transfer(libc::POLLIN, || unsafe {
            libc::read(self.fd, pointer.cast(), len)
        })
    }
}

impl Write for TimedFd {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        // SAFETY: bytes is readable and stays alive for the synchronous write.
        self.transfer(libc::POLLOUT, || unsafe {
            libc::write(self.fd, bytes.as_ptr().cast(), bytes.len())
        })
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn relay(directory: &Path) -> io::Result<()> {
    let socket = connect(directory)?;
    socket.set_nonblocking(true)?;
    let socket_fd = socket.as_raw_fd();
    let (stdin, stdout) = (io::stdin(), io::stdout());
    let input = RelayMode::acquire(stdin.as_fd())?;
    let output = RelayMode::acquire(stdout.as_fd())?;
    while let Some(request) = read_frame(input.fd.as_raw_fd(), crate::MAX_REQUEST, CONNECTION_IDLE_TIMEOUT)? {
        write_frame(&mut TimedFd::frame(socket_fd), &request)?;
        let response = read_frame(socket_fd, 1 + MAX_IMAGE, FRAME_TIMEOUT)?.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "workspace daemon disconnected",
            )
        })?;
        write_frame(&mut TimedFd::frame(output.fd.as_raw_fd()), &response)?;
    }
    Ok(())
}

fn workspace_directory() -> io::Result<PathBuf> {
    let directory = if let Some(directory) = std::env::var_os("AKITTY_WORKSPACE_DIR") {
        PathBuf::from(directory)
    } else {
        PathBuf::from(
            std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is unavailable"))?,
        )
        .join(".akitty-workspaces-v1")
    };
    if !directory.is_absolute() {
        return Err(io::Error::other(
            "workspace socket directory must be absolute",
        ));
    }
    Ok(directory)
}

pub fn run() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let command = args.next();
    match (command.as_ref().and_then(|arg| arg.to_str()), args.len()) {
        (Some("serve"), 0) => serve(&workspace_directory()?),
        (Some("relay"), 0) => relay(&workspace_directory()?),
        #[cfg(target_os = "linux")]
        (Some("permission-hook"), 1) => {
            let agent = args.next().and_then(|arg| arg.into_string().ok())
                .ok_or_else(|| io::Error::other("expected claude-code or codex"))?;
            remote::hook(&workspace_directory()?, &agent)
        }
        // A newly installed executable can coexist with an older daemon.
        // These commands inspect only this build, without resolving a socket.
        (Some("--version"), 0) => writeln!(io::stdout().lock(), "akitty-workspace {}", env!("CARGO_PKG_VERSION")),
        (Some("--capabilities"), 0) => {
            let report = json!({
                "scope": "installed_helper", "os": std::env::consts::OS, "arch": std::env::consts::ARCH,
                "ssh_permission_review": if cfg!(target_os = "linux") { "preview" } else { "unavailable" },
                "capabilities": helper_capabilities(MAX_SESSIONS),
            });
            writeln!(io::stdout().lock(), "{report}")
        }
        (Some("--help"), 0) => {
            let mut out = io::stdout().lock();
            writeln!(out, "Usage: akitty-workspace serve | relay")?;
            #[cfg(target_os = "linux")]
            writeln!(out, "       akitty-workspace permission-hook claude-code|codex  (Preview)")?;
            writeln!(out, "       akitty-workspace --version | --capabilities | --help")?;
            writeln!(out, "--capabilities prints installed helper features as JSON without contacting a daemon.")
        }
        _ => Err(io::Error::other("usage: run akitty-workspace --help for available commands")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn failed_local_setup_keeps_the_cause_and_cleanup_warning() {
        let session = Session::new(20, 3, None, None, true, 0, None).unwrap();
        session.fail_worker_cleanup("cleanup delayed");
        assert_eq!(failed_local_launch(&session, "control unavailable".into()), "control unavailable\ncleanup delayed");
    }

    #[test]
    fn descriptor_budget_reserves_handoff_slots_and_never_raises_the_pane_ceiling() {
        for (files, total) in [(0, 1), (49, 1), (50, 2), (64, 3), (96, 5), (128, 7),
                               (256, 16), (469, 31), (470, 32), (768, 32), (libc::RLIM_INFINITY, 32)] {
            assert_eq!(budget_for_files(files), total);
            let hello = helper_capabilities(total);
            assert_eq!(hello["pty_limit"], total);
            assert_eq!(hello["pane_limit"], total.min(8));
        }
        let sessions = Sessions::new(5);
        let first = StartingWorkspace::reserve(&sessions, "three", Some(Starter::Three)).unwrap();
        let error = StartingWorkspace::reserve(&sessions, "more", Some(Starter::Three)).err().unwrap();
        assert!(error.contains("3 of 5") && error.contains("file descriptors"));
        assert_eq!(sessions.entries().len(), 1);
        drop(first);
        let _full = StartingWorkspace::reserve(&sessions, "more", Some(Starter::Five)).unwrap();
    }

    #[test]
    fn starter_reserves_all_slots_before_launch_and_does_not_hold_the_registry() {
        let sessions = Sessions::default();
        let mut held = Vec::new();
        for n in 0..5 {
            held.push(StartingWorkspace::reserve(&sessions, &format!("batch-{n}"), Some(Starter::Five)).unwrap());
        }
        for n in 0..4 {
            held.push(StartingWorkspace::reserve(&sessions, &format!("single-{n}"), None).unwrap());
        }
        assert!(StartingWorkspace::reserve(&sessions, "excess", Some(Starter::Five)).is_err());
        let duplicate = StartingWorkspace::reserve(&sessions, "single-3", None).err().unwrap();
        assert!(duplicate.contains("still starting"));
        std::thread::scope(|scope| {
            let last = StartingWorkspace::reserve(&sessions, "last", Some(Starter::Three)).unwrap();
            scope.spawn(|| {
                assert!(StartingWorkspace::reserve(&sessions, "another", None).is_err());
                assert!(attach(&sessions, "last".into(), None, None, ClientLayout::Tabs { supports_stacks: false })
                    .err().unwrap().contains("starting"));
                let entries = sessions.entries();
                assert!(entries.values().all(|slot| slot.ready().is_none()));
                assert!(!entries.contains_key("excess"));
            }).join().unwrap();
            drop(last);
        });
        drop(held);
        assert!(sessions.entries().is_empty());
    }

    #[test]
    fn failure_at_each_starter_position_releases_prior_pty_sessions_and_the_name() {
        let sessions = Sessions::default();
        for failed in 1..=5 {
            let template = Arc::new(Template {
                id: random_id().unwrap(), shell: "/bin/sh".into(), cwd: Some("/tmp".into()),
                scrollback: 0, integration: None,
            });
            let mut launched = Vec::new();
            let reservation = StartingWorkspace::reserve(&sessions, "batch", Some(Starter::Five)).unwrap();
            let result = Entry::start(template, Some(Starter::Five), |template| {
                assert!(sessions.entries()["batch"].ready().is_none());
                if launched.len() + 1 == failed { return Err("fixture failure".into()); }
                let pane = template.launch()?;
                launched.push(Arc::downgrade(&pane.session));
                Ok(pane)
            });
            let error = result.err().unwrap();
            assert!(error.contains("fixture failure"));
            assert_eq!(error.contains("startup files"), failed > 1);
            assert_eq!(launched.len(), failed - 1);
            assert!(launched.iter().all(|session| session.upgrade().is_none()));
            drop(reservation);
            assert!(sessions.entries().is_empty());
        }
    }

    fn fixture<'a>(sessions: &'a Sessions, name: &str, session: &Arc<Session>) -> Attachment<'a> {
        let template = Arc::new(Template {
            id: random_id().unwrap(),
            shell: "/bin/sh".into(), cwd: None, scrollback: 0, integration: None,
        });
        let entry = Entry::start(Arc::clone(&template), None, |_| Ok(Pane {
            session: Arc::clone(session),
            updates: None,
            #[cfg(target_os = "linux")]
            remote: None,
            #[cfg(target_os = "macos")]
            local: None,
        })).unwrap();
        sessions.entries().insert(name.into(), Slot::Ready(entry));
        Attachment {
            sessions, name: name.into(), template, layouts: false,
            #[cfg(target_os = "macos")]
            reviews: None,
        }
    }

    #[test]
    fn image_response_pins_the_displayed_frame_and_checks_its_size() {
        let sessions = Sessions::default();
        let session = Arc::new(Session::new(20, 3, None, None, true, 0, None).unwrap());
        session
            .feed(b"\x1b_Ga=t,f=32,s=2,v=1,i=1,q=2;/wAA/wD/AP8=\x1b\\")
            .unwrap();
        let mut attached = Some(fixture(&sessions, "image", &session));
        let request = |bytes| {
            serde_json::to_vec(&json!({
                "version": VERSION, "op":"image", "image":1, "bytes":bytes
            }))
            .unwrap()
        };
        let response = respond_to_frame(&request(8), &sessions, &mut attached, None);
        let Response::Image(pixels) = &response else {
            panic!("expected raw image")
        };
        assert!(Arc::ptr_eq(pixels, &session.image_pixels(1).unwrap()));
        let mut wire = Vec::new();
        response.write_to(&mut wire).unwrap();
        assert_eq!(wire, [0, 0, 0, 9, 0, 255, 0, 0, 255, 0, 255, 0, 255]);
        let Response::Payload(error) =
            respond_to_frame(&request(MAX_IMAGE), &sessions, &mut attached, None)
        else {
            panic!("expected a size mismatch");
        };
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&error).unwrap()["ok"],
            false
        );
    }

    #[test]
    fn ending_removes_the_workspace_even_when_pty_cleanup_reports_a_warning() {
        let sessions = Sessions::default();
        let session = Arc::new(Session::new(20, 3, None, None, true, 0, None).unwrap());
        let warning = "terminal child did not exit within 1 second; cleanup continues in background";
        session.fail_worker_cleanup(warning);
        let mut attached = Some(fixture(&sessions, "finished", &session));
        let request = br#"{"version":1,"op":"end"}"#;
        let Response::Payload(response) = respond_to_frame(request, &sessions, &mut attached, None) else {
            panic!("expected a JSON reply");
        };
        assert!(attached.is_none());
        assert!(sessions.entries().is_empty());
        let response: serde_json::Value = serde_json::from_slice(&response).unwrap();
        assert_eq!(response, json!({"version":1, "ok":true, "data":{"cleanup_warning":warning}}));

        // A request on an unattached connection still fails before doing anything.
        let Response::Payload(response) = respond_to_frame(request, &sessions, &mut attached, None) else {
            panic!("expected a JSON reply");
        };
        let response: serde_json::Value = serde_json::from_slice(&response).unwrap();
        assert_eq!(response["ok"], false);
    }

    #[test]
    fn busy_workspace_does_not_hold_registry_during_list_or_attach() {
        let session = Arc::new(Session::new(20, 3, None, None, true, 0, None).unwrap());
        let sessions = Sessions::default();
        drop(fixture(&sessions, "busy", &session));
        for action in [
            Action::List,
            Action::Attach {
                name: "busy".into(),
            },
        ] {
            let held = session.hold_model();
            std::thread::scope(|scope| {
                let registry = &sessions;
                let worker = scope.spawn(move || {
                    handle_action(action, registry, &mut None, None).unwrap();
                });
                // A cloned session means the worker has looked up the entry.
                // It cannot finish its model access until we release the guard.
                let deadline = Instant::now() + Duration::from_secs(2);
                let available = loop {
                    if Arc::strong_count(&session) > 2 && sessions.registry.try_lock().is_ok() {
                        break true;
                    }
                    if Instant::now() >= deadline {
                        break false;
                    }
                    std::thread::sleep(Duration::from_millis(1));
                };
                drop(held);
                worker.join().unwrap();
                assert!(
                    available,
                    "busy model blocked unrelated registry operations"
                );
            });
        }
    }

    #[test]
    fn short_headers_and_payloads_are_errors_but_clean_eof_is_not() {
        let bytes = [0, 0, 0, 2, b'x'];
        for end in 0..=bytes.len() {
            let (reader, mut writer) = UnixStream::pair().unwrap();
            reader.set_nonblocking(true).unwrap();
            writer.write_all(&bytes[..end]).unwrap();
            drop(writer);
            let result = read_frame(reader.as_raw_fd(), 8, Duration::from_secs(1));
            if end == 0 {
                assert_eq!(result.unwrap(), None);
            } else {
                assert_eq!(result.unwrap_err().kind(), io::ErrorKind::UnexpectedEof, "{end} bytes");
            }
        }
    }

    #[test]
    fn consecutive_frames_remain_separate_and_invalid_lengths_stop_at_the_header() {
        for n in [0u32, 5, u32::MAX] {
            let (reader, mut writer) = UnixStream::pair().unwrap();
            reader.set_nonblocking(true).unwrap();
            write_frame(&mut writer, b"one").unwrap();
            write_frame(&mut writer, b"two!").unwrap();
            writer.write_all(&n.to_be_bytes()).unwrap();
            drop(writer);
            let next = || read_frame(reader.as_raw_fd(), 4, Duration::from_secs(1));
            assert_eq!(next().unwrap(), Some(b"one".to_vec()));
            assert_eq!(next().unwrap(), Some(b"two!".to_vec()));
            assert_eq!(next().unwrap_err().kind(), io::ErrorKind::InvalidData);
        }
    }

    #[test]
    fn write_frame_handles_interruptions_and_short_writes_on_both_sides_of_the_cutoff() {
        #[derive(Default)]
        struct Sink { bytes: Vec<u8>, interrupted: bool, flushes: usize }
        impl Write for Sink {
            fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
                if !self.interrupted && !self.bytes.is_empty() {
                    self.interrupted = true;
                    return Err(io::ErrorKind::Interrupted.into());
                }
                let n = bytes.len().min(3);
                self.bytes.extend_from_slice(&bytes[..n]);
                Ok(n)
            }
            fn flush(&mut self) -> io::Result<()> {
                self.flushes += 1;
                Ok(())
            }
        }
        for n in [1usize, 255, 256, 257, 4096] {
            let payload = vec![b'x'; n];
            let mut sink = Sink::default();
            write_frame(&mut sink, &payload).unwrap();
            assert!(sink.interrupted);
            assert_eq!(sink.flushes, 1);
            assert_eq!(sink.bytes[..4], (n as u32).to_be_bytes());
            assert_eq!(sink.bytes[4..], payload);
        }
    }

    #[test]
    fn full_socket_and_idle_readiness_obey_absolute_deadlines() {
        let (reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        writer.set_nonblocking(true).unwrap();
        let timeout = Duration::from_millis(20);
        let idle = TimedFd::new(reader.as_raw_fd(), timeout);
        assert_eq!(idle.wait_ready(libc::POLLIN).unwrap_err().kind(), io::ErrorKind::TimedOut);
        writer.write_all(b"q").unwrap();
        // Fill the kernel buffer before starting the clock. Capacity varies
        // across OS versions and an idle writer normally succeeds at once.
        let chunk = [0; 8192];
        let limit = Instant::now() + Duration::from_secs(2);
        loop {
            assert!(Instant::now() < limit, "socket never filled");
            match writer.write_all(&chunk) {
                Ok(()) => continue,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) => panic!("socket fill failed: {error}"),
            }
        }
        let mut output = TimedFd::new(writer.as_raw_fd(), timeout);
        assert_eq!(output.write_all(&chunk).unwrap_err().kind(), io::ErrorKind::TimedOut);
        assert!(Instant::now() >= output.deadline);
        let mut byte = [0];
        // Available data must not restart the already expired read deadline.
        let mut expired = idle;
        assert_eq!(expired.read(&mut byte).unwrap_err().kind(), io::ErrorKind::TimedOut);
        assert_eq!(TimedFd::frame(reader.as_raw_fd()).read(&mut byte).unwrap(), 1);
        assert_eq!(byte, [b'q']);
    }

    #[test]
    fn time_until_first_byte_is_independent_of_frame_transfer() {
        let (reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        writer.write_all(&[0]).unwrap();
        std::thread::scope(|scope| {
            scope.spawn(move || {
                std::thread::sleep(Duration::from_millis(65));
                writer.write_all(&[0, 0, 1, b'x']).unwrap();
            });
            assert_eq!(
                read_frame(reader.as_raw_fd(), 16, Duration::from_millis(25)).unwrap(),
                Some(vec![b'x'])
            );
        });
    }
}
