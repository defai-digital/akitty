//! Readiness hints on a separate, read-only connection. Snapshots stay on the data socket.
use super::{Action, Frame, Reply, Sessions, Slot, TimedFd, VERSION, read_frame, response_bytes, write_frame};
use crate::session::Session;
use serde_json::json;
use std::io;
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const IDLE_TIMEOUT: Duration = Duration::from_secs(20);
const WAIT: Duration = Duration::from_secs(10);
/// Coalesce sustained output to at most the 120 Hz rendering cadence.
const MIN_INTERVAL: Duration = Duration::from_micros(8_334);
const MAX_FRAME: usize = 256;

pub(super) struct Subscription {
    key: String,
    state: Mutex<State>,
}

enum State {
    Offered,
    Bound(UnixStream),
    Revoked,
}

impl Subscription {
    pub(super) fn new(key: String) -> Self {
        Self { key, state: Mutex::new(State::Offered) }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn bind(&self, key: &str, stream: &UnixStream) -> Result<(), String> {
        let mut state = self.lock();
        if self.key != key || !matches!(*state, State::Offered) {
            return Err("Workspace update offer is unavailable.".into());
        }
        *state = State::Bound(stream.try_clone().map_err(|error| error.to_string())?);
        Ok(())
    }

    pub(super) fn revoke(&self) {
        let mut state = self.lock();
        if let State::Bound(socket) = std::mem::replace(&mut *state, State::Revoked) {
            let _ = socket.shutdown(Shutdown::Both);
        }
    }

    fn drain(&self, session: &Session) -> io::Result<bool> {
        let state = self.lock();
        if !matches!(*state, State::Bound(_)) {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "workspace updates revoked"));
        }
        session.drain_workspace_notification()
    }
}

pub(super) fn serve(stream: &UnixStream, sessions: &Sessions, name: &str, key: &str) -> io::Result<()> {
    let socket = stream.as_raw_fd();
    let acquired = (|| {
        let entries = sessions.entries();
        let entry = entries.get(name).and_then(Slot::ready)
            .filter(|entry| entry.attached).ok_or("Workspace update offer is unavailable.")?;
        let (id, pane, subscription) = entry.panes.iter().find_map(|(&id, pane)| {
            pane.updates.as_ref().filter(|offer| offer.key == key).map(|offer| (id, pane, offer))
        }).ok_or("Workspace update offer is unavailable.")?;
        let notify = pane.session.workspace_notify_fd().ok_or("Workspace has no notification pipe.")?;
        subscription.bind(key, stream)?;
        Ok::<_, String>((id, Arc::clone(subscription), Arc::clone(&pane.session), notify))
    })();
    let (id, subscription, session, notify) = match acquired {
        Ok(acquired) => acquired,
        Err(error) => return write_frame(&mut TimedFd::frame(socket), &response_bytes(Err(error))),
    };
    // Revoke the offer when the notification connection closes. The data
    // attachment and its other channels retain their existing ownership.
    let result = (|| {
        write_frame(&mut TimedFd::frame(socket), &response_bytes(Ok(Reply::Value(json!({})))))?;
        let mut next_hint = Instant::now();
        while let Some(bytes) = read_frame(socket, MAX_FRAME, IDLE_TIMEOUT)? {
            if !matches!(serde_json::from_slice(&bytes), Ok(Frame { version: VERSION, action: Action::WaitUpdate })) {
                let error = Err("Only wait_update is allowed on the workspace update connection.".into());
                return write_frame(&mut TimedFd::frame(socket), &response_bytes(error));
            }
            let changed = if wait(socket, notify)? {
                if let Some(delay) = next_hint.checked_duration_since(Instant::now()) {
                    std::thread::sleep(delay);
                }
                let drained = subscription.drain(&session)?;
                if drained {
                    next_hint = Instant::now() + MIN_INTERVAL;
                }
                drained
            } else {
                false
            };
            let reply = Reply::Value(json!({"changed": changed}));
            write_frame(&mut TimedFd::frame(socket), &response_bytes(Ok(reply)))?;
        }
        Ok(())
    })();
    // Hold the registry while clearing only our own offer. A later attachment
    // may have replaced it after revoking our socket.
    let mut entries = sessions.entries();
    subscription.revoke();
    if let Some(Slot::Ready(entry)) = entries.get_mut(name)
        && let Some(pane) = entry.panes.get_mut(&id)
        && pane.updates.as_ref().is_some_and(|active| Arc::ptr_eq(active, &subscription))
    {
        pane.updates = None;
    }
    result
}

fn wait(socket: i32, notify: i32) -> io::Result<bool> {
    let deadline = Instant::now() + WAIT;
    let mut descriptors = [
        libc::pollfd { fd: socket, events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: notify, events: libc::POLLIN, revents: 0 },
    ];
    loop {
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else { return Ok(false) };
        let millis = remaining.as_millis() as i32 + 1;
        // SAFETY: both descriptors are borrowed from still-owned stream and session handles.
        let result = unsafe { libc::poll(descriptors.as_mut_ptr(), descriptors.len() as libc::nfds_t, millis) };
        if result < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted { continue; }
            return Err(error);
        }
        if descriptors[0].revents != 0 {
            // Only one outstanding wait is permitted. Readability also covers
            // EOF when the attachment revoked this stream with shutdown().
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "workspace update connection closed or pipelined"));
        }
        if result == 0 { return Ok(false); }
        if descriptors[1].revents & libc::POLLIN != 0 { return Ok(true); }
        return Err(io::Error::other("workspace notification pipe unavailable"));
    }
}
