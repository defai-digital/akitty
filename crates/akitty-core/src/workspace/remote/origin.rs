//! Resolve the waiting Linux hook from kernel process information only.
use super::{Channel, Sessions, Slot, session_id, uid};
use std::fs::File;
use std::os::unix::fs::FileExt;
use std::sync::Arc;

// Open procfs descriptors continue to refer to the original process even
// after its PID is reused. Keep both ends of the parent link until delivery.
struct Process {
    pid: u32,
    status: File,
}

impl Process {
    fn open(pid: u32) -> Option<Self> {
        if pid <= 1 { return None; }
        let status = File::open(format!("/proc/{pid}/status")).ok()?;
        Some(Self { pid, status })
    }

    fn parent(&self) -> Option<u32> {
        let mut bytes = [0; 4096];
        let count = self.status.read_at(&mut bytes, 0).ok()?;
        live_parent(&bytes[..count], self.pid, uid())
    }
}

fn live_parent(status: &[u8], pid: u32, account: u32) -> Option<u32> {
    // Ignore the process name, which need not be UTF-8. Require complete
    // lines for the numeric fields near the start of /proc/<pid>/status.
    let field = |key: &[u8]| {
        let line = status.split_inclusive(|&byte| byte == b'\n')
            .find_map(|line| line.strip_suffix(b"\n")?.strip_prefix(key))?;
        std::str::from_utf8(line).ok().map(str::trim)
    };
    if !matches!(field(b"State:")?.split_ascii_whitespace().next()?, "R" | "S" | "D" | "T" | "t" | "I")
        || field(b"Pid:")?.parse::<u32>().ok()? != pid
    {
        return None;
    }
    let mut ids = field(b"Uid:")?.split_ascii_whitespace();
    for _ in 0..4 {
        if ids.next()?.parse::<u32>().ok()? != account { return None; }
    }
    if ids.next().is_some() { return None; }
    field(b"PPid:")?.parse().ok()
}

struct ChildSession {
    leader: Process,
    launcher: Process,
}

pub(super) struct Origin {
    pub(super) pid: libc::pid_t,
    child: Option<ChildSession>,
}

impl Origin {
    pub(super) fn resolve(pid: libc::pid_t, sessions: &Sessions) -> Option<(Arc<Channel>, Self)> {
        let sid = session_id(pid)?;
        // Snapshot at most 32 panes. A direct match takes precedence even
        // when detached or opted out. Never look up procfs under the lock.
        let panes: Vec<_> = sessions.lock().unwrap().values().filter_map(Slot::ready)
            .flat_map(|entry| entry.panes.values().map(move |pane| {
                (pane.session.shell_pid, if entry.attached { pane.remote.clone() } else { None })
            })).collect();
        let (shell, child) = if panes.iter().any(|(id, _)| *id == Some(sid)) {
            (sid, None)
        } else {
            // Claude Code and Codex can start the hook in a new session.
            // Its leader's direct parent must still be in the original pane.
            let leader = Process::open(sid)?;
            let launcher = Process::open(leader.parent()?)?;
            let shell = session_id(launcher.pid as libc::pid_t)?;
            (shell, Some(ChildSession { leader, launcher }))
        };
        let mut matches = panes.into_iter().filter(|(id, _)| *id == Some(shell));
        let channel = matches.next()?.1?;
        if matches.next().is_some() { return None; }
        Some((channel, Self { pid, child }))
    }

    pub(super) fn current(&self, shell: u32) -> bool {
        // An orphan can retain the original session ID after its leader exits.
        if session_id(shell as libc::pid_t) != Some(shell) { return false; }
        let Some(child) = &self.child else { return session_id(self.pid) == Some(shell); };
        session_id(self.pid) == Some(child.leader.pid)
            && session_id(child.leader.pid as libc::pid_t) == Some(child.leader.pid)
            && session_id(child.launcher.pid as libc::pid_t) == Some(shell)
            && child.launcher.parent().is_some()
            && child.leader.parent() == Some(child.launcher.pid)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hook_process_status_requires_a_live_same_account_process() {
        let bytes = b"Name:\t\xff\nState:\tS (sleeping)\nPid:\t43\nPPid:\t27\nUid:\t9\t9\t9\t9\n";
        assert_eq!(live_parent(bytes, 43, 9), Some(27));
        assert_eq!(live_parent(bytes, 44, 9), None);
        assert_eq!(live_parent(bytes, 43, 8), None);
        assert_eq!(live_parent(&bytes[..bytes.len() - 1], 43, 9), None);
        for status in [
            b"State:\tZ\nPid:\t43\nPPid:\t27\nUid:\t9 9 9 9\n".as_slice(),
            b"State:\tS\nPid:\t43\nPPid:\t27\nUid:\t9 8 9 9\n",
            b"State:\tS\nPid:\t43\nPPid:\t27\nUid:\t9 9 9\n",
        ] {
            assert_eq!(live_parent(status, 43, 9), None);
        }
    }
}
