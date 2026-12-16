//! The PTY stays in this process. Each framed connection can attach to one
//! session and owns its writer slot until EOF, timeout, or explicit end.
use crate::session::{Session, SessionConfig, ShellIntegration};
use crate::{Reply, Request, dispatch_session, response_bytes};
use serde::Deserialize;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs::{self, DirBuilder, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const VERSION: u32 = 1;
const MAX_SESSIONS: usize = 32;
// Data, optional approvals, and optional output notifications each get a
// connection. The remaining slots cover listings, startup, and handoff.
const MAX_CONNECTIONS: usize = 3 * MAX_SESSIONS + 16;
const MAX_IMAGE: usize = 32 * 1024 * 1024;
const FRAME_TIMEOUT: Duration = Duration::from_secs(20);
const CONNECTION_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

#[cfg(target_os = "macos")]
mod local;
mod updates;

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
    End,
}

struct Entry {
    session: Arc<Session>,
    attached: bool,
    updates: Option<Arc<updates::Subscription>>,
    #[cfg(target_os = "macos")]
    local: Option<Arc<local::Workspace>>,
}

impl Entry {
    fn revoke_updates(&mut self) {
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

type Sessions = Mutex<BTreeMap<String, Option<Entry>>>;

/// Hold a name and a session slot while opening a PTY off the registry lock.
struct StartingWorkspace<'a> {
    sessions: &'a Sessions,
    name: String,
}

impl Drop for StartingWorkspace<'_> {
    fn drop(&mut self) {
        let mut entries = self.sessions.lock().unwrap();
        if matches!(entries.get(&self.name), Some(None)) {
            entries.remove(&self.name);
        }
    }
}

#[derive(Deserialize)]
struct Launch {
    cwd: Option<String>,
    shell: Option<String>,
    scrollback: Option<usize>,
}

struct Attachment<'a> {
    sessions: &'a Sessions,
    name: String,
    session: Arc<Session>,
    #[cfg(target_os = "macos")]
    binding: Option<local::Binding>,
}

impl Drop for Attachment<'_> {
    fn drop(&mut self) {
        // Revoke before making the name attachable. Never wait for a PTY
        // model while holding the registry lock.
        #[cfg(target_os = "macos")]
        let retired = self.binding.take().and_then(|binding| binding.revoke());
        if let Some(Some(entry)) = self.sessions.lock().unwrap().get_mut(&self.name)
            && Arc::ptr_eq(&entry.session, &self.session)
        {
            entry.revoke_updates();
            entry.attached = false;
        }
        // The client can reattach as soon as it sees the paired control EOF.
        // Only close the old socket, even if a new owner is already bound.
        #[cfg(target_os = "macos")]
        if let Some(control) = retired {
            let _ = control.shutdown(std::net::Shutdown::Both);
        }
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
) -> Result<Attachment<'a>, String> {
    workspace_name(&name)?;
    {
        let mut entries = sessions.lock().unwrap();
        if entries.contains_key(&name) {
            return Err("A workspace with this name already exists. Attach to it instead.".into());
        }
        if entries.len() >= MAX_SESSIONS {
            return Err("Workspace limit reached. End a workspace before creating another.".into());
        }
        entries.insert(name.clone(), None);
    }
    let _reservation = StartingWorkspace {
        sessions,
        name: name.clone(),
    };
    let shell = launch
        .shell
        .or_else(|| std::env::var("SHELL").ok().filter(|path| !path.is_empty()))
        .unwrap_or_else(|| "/bin/sh".to_owned());
    let session = Arc::new(Session::new_configured(
        100,
        30,
        false,
        launch.scrollback.unwrap_or(5000),
        SessionConfig {
            shell: Some(shell),
            cwd: launch.cwd,
            integration,
            restored_text: None,
            workspace: true,
        },
    )?);
    sessions.lock().unwrap().insert(
        name.clone(),
        Some(Entry {
            session: Arc::clone(&session),
            attached: true,
            updates: None,
            #[cfg(target_os = "macos")]
            local: None,
        }),
    );
    Ok(Attachment {
        sessions,
        name,
        session,
        #[cfg(target_os = "macos")]
        binding: None,
    })
}

fn attach<'a>(sessions: &'a Sessions, name: String, instance: Option<&str>) -> Result<Attachment<'a>, String> {
    workspace_name(&name)?;
    let mut entries = sessions.lock().unwrap();
    let entry = entries
        .get_mut(&name)
        .ok_or("Workspace is unavailable. Its daemon may have stopped.")?
        .as_mut()
        .ok_or("Workspace is still starting. Try again shortly.")?;
    if entry.instance() != instance {
        return Err("This workspace requires its current local AkiTTY attachment. List workspaces again.".into());
    }
    if entry.attached {
        return Err("Workspace is already attached. Detach the other client and try again.".into());
    }
    entry.attached = true;
    let attachment = Attachment {
        sessions,
        name,
        session: Arc::clone(&entry.session),
        #[cfg(target_os = "macos")]
        binding: None,
    };
    drop(entries);
    // Reserve the writer before waiting for the model. On failure the
    // attachment's Drop releases the slot for a later attempt.
    attachment.session.prepare_workspace_attach()?;
    Ok(attachment)
}

fn handle_action<'a>(
    action: Action,
    sessions: &'a Sessions,
    attached: &mut Option<Attachment<'a>>,
) -> Result<Reply, String> {
    let data = match action {
        Action::Hello => json!({"protocol": VERSION, "helper": env!("CARGO_PKG_VERSION"),
                                "local_approval": cfg!(target_os = "macos"),
                                "output_updates": true}),
        Action::List => {
            // Never wait for a terminal model under the shared registry lock.
            let entries = sessions
                .lock()
                .unwrap()
                .iter()
                .filter_map(|(name, entry)| {
                    let entry = entry.as_ref()?;
                    Some((name.clone(), entry.attached, Arc::clone(&entry.session), entry.instance().map(str::to_owned)))
                })
                .collect::<Vec<_>>();
            let items = entries.into_iter().map(|(name, attached, session, instance)| {
                json!({"name": name, "attached": attached, "exited": session.workspace_exited(), "approval_instance": instance})
            }).collect::<Vec<_>>();
            json!(items)
        }
        Action::Create { name, launch } => {
            if attached.is_some() {
                return Err("Detach before opening another workspace.".into());
            }
            *attached = Some(create(sessions, name, launch, None)?);
            json!({})
        }
        Action::Attach { name } => {
            if attached.is_some() {
                return Err("Detach before opening another workspace.".into());
            }
            *attached = Some(attach(sessions, name, None)?);
            json!({})
        }
        Action::Call { request } => {
            let session = &attached
                .as_ref()
                .ok_or("Attach to a workspace first.")?
                .session;
            // The request's numeric ID belongs to the client's ABI envelope.
            // Authority comes only from this connection's attachment.
            return match request {
                Request::Snapshot { .. }
                | Request::Theme { .. }
                | Request::ProgramChrome { .. }
                | Request::Input { .. }
                | Request::InputBytes { .. }
                | Request::Resize { .. }
                | Request::CellSize { .. }
                | Request::Select { .. }
                | Request::Scroll { .. }
                | Request::Find { .. } => dispatch_session(request, session, true),
                _ => Err("This operation is unavailable in workspaces.".into()),
            };
        }
        Action::PrepareUpdates => {
            let attachment = attached.as_ref().ok_or("Attach to a workspace first.")?;
            let key = random_id()?;
            let mut entries = sessions.lock().unwrap();
            let entry = entries.get_mut(&attachment.name).and_then(Option::as_mut)
                .filter(|entry| entry.attached && Arc::ptr_eq(&entry.session, &attachment.session))
                .ok_or("Workspace attachment is unavailable.")?;
            if entry.updates.is_some() {
                return Err("This attachment already requested updates.".into());
            }
            entry.updates = Some(Arc::new(updates::Subscription::new(key.clone())));
            json!({"key": key})
        }
        Action::SubscribeUpdates { .. } | Action::WaitUpdate => {
            return Err("Start workspace updates on a new connection.".into());
        }
        Action::End => {
            #[cfg(target_os = "macos")]
            if let Some(active) = attached.as_mut() {
                drop(active.binding.take());
            }
            let attachment = attached.take().ok_or("Attach to a workspace first.")?;
            if let Some(Some(entry)) = sessions.lock().unwrap().get_mut(&attachment.name)
                && Arc::ptr_eq(&entry.session, &attachment.session)
            {
                entry.revoke_updates();
            }
            // Reserve the name until the child is cleaned up. Even on a cleanup
            // error the old instance is closed and must not become attachable.
            let result = attachment.session.close();
            attachment.sessions.lock().unwrap().remove(&attachment.name);
            // Ending the workspace has committed. Report cleanup separately so
            // the client can close the pane even if the reaper is still working.
            match result {
                Ok(()) => json!({}),
                Err(warning) => json!({"cleanup_warning": warning}),
            }
        }
        Action::Image { .. } => unreachable!("image requests use a raw response"),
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
        if let Action::Image { image, bytes } = frame.action {
            let session = &attached
                .as_ref()
                .ok_or("Attach to a workspace first.")?
                .session;
            if bytes == 0 || bytes > MAX_IMAGE {
                return Err("Invalid workspace image size.".into());
            }
            let pixels = session
                .image_pixels(image)
                .filter(|pixels| pixels.len() == bytes)
                .ok_or("Workspace image no longer available.")?;
            return Ok(Response::Image(pixels));
        }
        let reply = handle_action(frame.action, sessions, attached);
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
    loop {
        match idle.read(&mut size[..1]) {
            Ok(0) => return Ok(None),
            Ok(_) => break,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    let mut reader = TimedFd::frame(fd);
    reader.read_exact(&mut size[1..])?;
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
    writer.write_all(&(data.len() as u32).to_be_bytes())?;
    writer.write_all(data)?;
    writer.flush()
}

fn serve_client(stream: UnixStream, sessions: &Sessions) -> io::Result<()> {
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
        let response = respond_to_frame(&request, sessions, &mut attached);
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
    let fd = stream.as_raw_fd();
    #[cfg(target_os = "macos")]
    {
        let (mut user, mut group) = (0, 0);
        // SAFETY: fd belongs to stream and the outputs are live uid_t/gid_t values.
        (unsafe { libc::getpeereid(fd, &mut user, &mut group) }) == 0 && user == uid()
    }
    #[cfg(target_os = "linux")]
    {
        let mut credentials = libc::ucred {
            pid: 0,
            uid: 0,
            gid: 0,
        };
        let mut len = std::mem::size_of_val(&credentials) as libc::socklen_t;
        // SAFETY: credentials and its size are valid writable storage for SO_PEERCRED.
        (unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&mut credentials as *mut libc::ucred).cast(),
                &mut len,
            )
        }) == 0
            && len as usize == std::mem::size_of_val(&credentials)
            && credentials.uid == uid()
    }
}

// Finder-launched processes can inherit a soft limit of 256. Thirty-two PTYs
// with workers and paired sockets need over 400 descriptors, plus room for
// simultaneous shell launches. Never change the hard limit or lower a higher
// soft limit. A constrained account can still serve smaller workspaces.
#[cfg(target_os = "macos")]
fn prepare_descriptors() -> io::Result<()> {
    let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    // SAFETY: getrlimit writes a single initialized rlimit.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let target = limit.rlim_max.min(768);
    if limit.rlim_cur < target {
        limit.rlim_cur = target;
        // SAFETY: limit is a valid rlimit with the unchanged kernel hard limit.
        if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn serve(directory: &Path) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    if let Err(error) = prepare_descriptors() {
        eprintln!("workspace descriptor allowance remains limited: {error}");
    }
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
    let sessions = Arc::new(Sessions::default());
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
        if !peer_is_owner(&stream) || clients.load(Ordering::Relaxed) >= MAX_CONNECTIONS {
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

/// One absolute deadline covers the full frame on a socket or relay stdio.
/// The caller owns the nonblocking descriptor for the frame's lifetime.
struct TimedFd {
    fd: RawFd,
    deadline: Instant,
}

impl TimedFd {
    fn nonblocking(fd: RawFd) -> io::Result<()> {
        // SAFETY: the relay owns its stdio descriptors for the lifetime of the process.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn transfer(
        &self,
        events: libc::c_short,
        operation: impl Fn() -> libc::ssize_t,
    ) -> io::Result<usize> {
        loop {
            let remaining = self
                .deadline
                .checked_duration_since(Instant::now())
                .ok_or_else(|| {
                    io::Error::new(io::ErrorKind::TimedOut, "workspace relay timed out")
                })?;
            let mut fd = libc::pollfd {
                fd: self.fd,
                events,
                revents: 0,
            };
            // SAFETY: fd is live writable storage for one pollfd.
            let ready =
                unsafe { libc::poll(&mut fd, 1, remaining.as_millis().max(1) as libc::c_int) };
            if ready == 0 {
                continue;
            }
            if ready > 0 {
                let count = operation();
                if count >= 0 {
                    return Ok(count as usize);
                }
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted
                && error.kind() != io::ErrorKind::WouldBlock
            {
                return Err(error);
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
    let input = io::stdin().as_raw_fd();
    let output = io::stdout().as_raw_fd();
    TimedFd::nonblocking(input)?;
    TimedFd::nonblocking(output)?;
    while let Some(request) = read_frame(input, crate::MAX_REQUEST, CONNECTION_IDLE_TIMEOUT)? {
        write_frame(&mut TimedFd::frame(socket_fd), &request)?;
        let response = read_frame(socket_fd, 1 + MAX_IMAGE, FRAME_TIMEOUT)?.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "workspace daemon disconnected",
            )
        })?;
        write_frame(&mut TimedFd::frame(output), &response)?;
    }
    Ok(())
}

pub fn run() -> io::Result<()> {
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
    match (std::env::args().nth(1).as_deref(), std::env::args().len()) {
        (Some("serve"), 2) => serve(&directory),
        (Some("relay"), 2) => relay(&directory),
        (Some("--help"), 2) => {
            println!("Usage: akitty-workspace serve | relay");
            Ok(())
        }
        _ => Err(io::Error::other("usage: akitty-workspace serve | relay")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn image_response_pins_the_displayed_frame_and_checks_its_size() {
        let sessions = Sessions::default();
        let session = Arc::new(Session::new(20, 3, None, None, true, 0, None).unwrap());
        session
            .feed(b"\x1b_Ga=t,f=32,s=2,v=1,i=1,q=2;/wAA/wD/AP8=\x1b\\")
            .unwrap();
        let mut attached = Some(Attachment {
            sessions: &sessions,
            name: "image".into(),
            session: Arc::clone(&session),
            #[cfg(target_os = "macos")]
            binding: None,
        });
        let request = |bytes| {
            serde_json::to_vec(&json!({
                "version": VERSION, "op":"image", "image":1, "bytes":bytes
            }))
            .unwrap()
        };
        let response = respond_to_frame(&request(8), &sessions, &mut attached);
        let Response::Image(pixels) = &response else {
            panic!("expected raw image")
        };
        assert!(Arc::ptr_eq(pixels, &session.image_pixels(1).unwrap()));
        let mut wire = Vec::new();
        response.write_to(&mut wire).unwrap();
        assert_eq!(wire, [0, 0, 0, 9, 0, 255, 0, 0, 255, 0, 255, 0, 255]);
        let Response::Payload(error) =
            respond_to_frame(&request(MAX_IMAGE), &sessions, &mut attached)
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
        let name = "finished".to_owned();
        sessions.lock().unwrap().insert(name.clone(), Some(Entry {
            session: Arc::clone(&session),
            attached: true,
            updates: None,
            #[cfg(target_os = "macos")]
            local: None,
        }));
        let mut attached = Some(Attachment {
            sessions: &sessions,
            name,
            session,
            #[cfg(target_os = "macos")]
            binding: None,
        });
        let request = br#"{"version":1,"op":"end"}"#;
        let Response::Payload(response) = respond_to_frame(request, &sessions, &mut attached) else {
            panic!("expected a JSON reply");
        };
        assert!(attached.is_none());
        assert!(sessions.lock().unwrap().is_empty());
        let response: serde_json::Value = serde_json::from_slice(&response).unwrap();
        assert_eq!(response, json!({"version":1, "ok":true, "data":{"cleanup_warning":warning}}));

        // A request on an unattached connection still fails before doing anything.
        let Response::Payload(response) = respond_to_frame(request, &sessions, &mut attached) else {
            panic!("expected a JSON reply");
        };
        let response: serde_json::Value = serde_json::from_slice(&response).unwrap();
        assert_eq!(response["ok"], false);
    }

    #[test]
    fn busy_workspace_does_not_hold_registry_during_list_or_attach() {
        let session = Arc::new(Session::new(20, 3, None, None, true, 0, None).unwrap());
        let sessions = Sessions::default();
        sessions.lock().unwrap().insert(
            "busy".into(),
            Some(Entry {
                session: Arc::clone(&session),
                attached: false,
                updates: None,
                #[cfg(target_os = "macos")]
                local: None,
            }),
        );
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
                    handle_action(action, registry, &mut None).unwrap();
                });
                // A cloned session means the worker has looked up the entry.
                // It cannot finish its model access until we release the guard.
                let deadline = Instant::now() + Duration::from_secs(2);
                let available = loop {
                    if Arc::strong_count(&session) > 2 && sessions.try_lock().is_ok() {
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
