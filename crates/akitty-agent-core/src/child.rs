use portable_pty::{Child, ExitStatus};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

type Process = Box<dyn Child + Send + Sync>;
type Reaper = mpsc::SyncSender<(Process, ChildSlot)>;
static CHILDREN: AtomicUsize = AtomicUsize::new(0);
static REAPER: Mutex<Option<Reaper>> = Mutex::new(None);

/// Include deferred cleanup in the child limit, so a stalled OS reaper cannot
/// accumulate unbounded zombies, queues or threads as windows are reopened.
/// The private field makes `reserve()` the only constructor, so the count and
/// the reaper service always exist before a guard holds a slot.
pub struct ChildSlot(Reaper);
impl ChildSlot {
    pub fn reserve() -> Result<Self, String> {
        let reaper = reaper()?;
        CHILDREN.try_update(Ordering::SeqCst, Ordering::SeqCst, |n| (n < 64).then_some(n + 1))
            .map_err(|_| "terminal child cleanup limit reached")?;
        Ok(Self(reaper))
    }
}
impl Drop for ChildSlot {
    fn drop(&mut self) { CHILDREN.fetch_sub(1, Ordering::SeqCst); }
}

// Serialize the first launch. A temporary thread shortage must not permanently
// prevent every later shell launch in this process. Only keep a live sender.
fn shared_reaper(cache: &Mutex<Option<Reaper>>, start: impl FnOnce() -> Result<Reaper, String>) -> Result<Reaper, String> {
    let mut saved = cache.lock().map_err(|_| "terminal child reaper lock unavailable")?;
    if let Some(sender) = saved.as_ref() { return Ok(sender.clone()); }
    let sender = start()?;
    *saved = Some(sender.clone());
    Ok(sender)
}

fn reaper() -> Result<Reaper, String> {
    shared_reaper(&REAPER, || {
        let (tx, rx) = mpsc::sync_channel::<(Process, ChildSlot)>(64);
        thread::Builder::new().name("akitty-reaper".into()).spawn(move || {
            let mut pending: Vec<(Process, ChildSlot)> = Vec::new();
            loop {
                let next = if pending.is_empty() { rx.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected) }
                    else { rx.recv_timeout(Duration::from_millis(25)) };
                match next {
                    Ok(child) => pending.push(child),
                    Err(mpsc::RecvTimeoutError::Timeout) => {},
                    Err(mpsc::RecvTimeoutError::Disconnected) => return,
                }
                // Never use wait(): the OS can delay reaping even after SIGKILL.
                pending.retain_mut(|(child, _)| match child.try_wait() {
                    Ok(Some(_)) => false,
                    Err(e) if e.raw_os_error() == Some(libc::ECHILD) => false,
                    _ => true,
                });
            }
        }).map_err(|e| format!("cannot start terminal child reaper: {e}"))?;
        Ok(tx)
    })
}

// A PTY's foreground group is often the shell's own group. Sending HUP
// again by PID can run its exit trap twice if the first signal was handled.
fn signal_pty(pid: i32, foreground: i32, own_group: i32, child_group: i32, mut send: impl FnMut(i32) -> bool) {
    let foreground_sent = foreground > 1 && foreground != own_group && send(-foreground);
    let shell_sent = pid != foreground && pid != own_group && send(-pid);
    if !(foreground_sent && child_group == foreground || shell_sent && child_group == pid) {
        send(pid);
    }
}

const IDLE_REAP_POLL: Duration = Duration::from_millis(10);
const BURST_PAUSE: Duration = Duration::from_millis(1);

fn refill_timeout_ms(remaining: Duration) -> i32 {
    remaining.min(IDLE_REAP_POLL).as_millis() as i32
}

// A macOS PTY can return only 1 KiB per read. Sleeping after every
// read can consume the HUP grace period in scheduler delays alone.
// Count consecutive reads only while the writer keeps the PTY ready.
#[derive(Default)]
struct DrainPacing {
    burst: u8,
    poll_timed_out: bool,
}

impl DrainPacing {
    fn backoff(&mut self, flowing: bool) -> Option<Duration> {
        if flowing {
            self.burst += 1;
            if self.burst < 8 { return None; }
        } else if self.poll_timed_out {
            // A dry read just after a timeout needs another interruptible
            // wait. Sleeping here could leave a new writer blocked.
            return None;
        }
        let pause = if self.burst > 0 { BURST_PAUSE } else { IDLE_REAP_POLL };
        self.burst = 0;
        Some(pause)
    }

    fn polled(&mut self, result: i32, timeout: i32, elapsed: Duration) {
        // Readiness followed by EOF or an error must fall back to sleep
        // instead of repeatedly polling a hung-up descriptor.
        self.poll_timed_out = result == 0 && timeout > 0;
        if self.poll_timed_out || elapsed >= BURST_PAUSE { self.burst = 0; }
    }
}

/// Owns kill/reap responsibility even when parsing unwinds or worker handoff fails.
pub struct ChildGuard {
    child: Option<Process>,
    slot: Option<ChildSlot>,
    fd: i32,
    reaped: bool,
    cleanup_attempted: bool,
    exit_code: Option<u32>,
}
impl ChildGuard {
    pub fn new(child: Process, fd: i32, slot: ChildSlot) -> Self {
        Self { child: Some(child), slot: Some(slot), fd, reaped: false, cleanup_attempted: false, exit_code: None }
    }
    pub fn exit_code(&self) -> Option<u32> { self.exit_code }
    pub fn try_wait(&mut self) -> std::io::Result<Option<ExitStatus>> {
        let result = self.child.as_mut().unwrap().try_wait()?;
        if let Some(status) = &result {
            self.reaped = true;
            self.exit_code = Some(status.exit_code());
        }
        Ok(result)
    }
    fn wait_until(&mut self, deadline: Instant, progress: &mut impl FnMut() -> bool) -> Result<bool, String> {
        let mut pacing = DrainPacing::default();
        loop {
            if self.try_wait().map_err(|e| e.to_string())?.is_some() { return Ok(true); }
            if Instant::now() >= deadline { return Ok(false); }
            let flowing = progress();
            if let Some(delay) = pacing.backoff(flowing) {
                thread::sleep(delay.min(deadline.saturating_duration_since(Instant::now())));
            }
            if flowing || pacing.poll_timed_out {
                let started = Instant::now();
                let timeout = refill_timeout_ms(deadline.saturating_duration_since(started));
                let mut probe = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
                // SAFETY: one valid pollfd. Readiness is only a hint.
                let result = unsafe { libc::poll(&mut probe, 1, timeout) };
                pacing.polled(result, timeout, started.elapsed());
            }
        }
    }
    pub fn finish(&mut self) -> Result<(), String> {
        self.finish_with(|| false)
    }
    /// Run one bounded, nonblocking host operation between reap attempts.
    /// Return true while bytes are flowing to allow a burst of up to eight reads.
    /// The host must keep the PTY open throughout shutdown.
    pub fn finish_with(&mut self, mut progress: impl FnMut() -> bool) -> Result<(), String> {
        if self.reaped { return Ok(()); }
        if self.cleanup_attempted { return Err("terminal child cleanup is deferred".into()); }
        self.cleanup_attempted = true;
        if self.try_wait().map_err(|e| e.to_string())?.is_some() { return Ok(()); }
        let pid = self.child.as_ref().unwrap().process_id()
            .and_then(|p| i32::try_from(p).ok()).filter(|&p| p > 1)
            .ok_or("terminal child has no valid process id")?;
        // SAFETY: getpgrp reads the calling process's group.
        let own_group = unsafe { libc::getpgrp() };
        for signal in [libc::SIGHUP, libc::SIGKILL] {
            // SAFETY: the host keeps the master open. A HUP handler can
            // switch foreground jobs before escalation, so sample it anew.
            let foreground = unsafe { libc::tcgetpgrp(self.fd) };
            // SAFETY: the unreaped child still owns its PID. If its group
            // is unknown or a group signal fails, target the child directly.
            let child_group = unsafe { libc::getpgid(pid) };
            signal_pty(pid, foreground, own_group, child_group, |target| {
                // SAFETY: only this child or a distinct PTY group is targeted.
                unsafe { libc::kill(target, signal) == 0 }
            });
            let grace = if signal == libc::SIGHUP { 300 } else { 700 };
            if self.wait_until(Instant::now() + Duration::from_millis(grace), &mut progress)? { return Ok(()); }
        }
        Err("terminal child did not exit within 1 second; cleanup continues in background".into())
    }
}
impl Drop for ChildGuard {
    fn drop(&mut self) {
        if !self.cleanup_attempted { let _ = self.finish(); }
        if !self.reaped {
            // reserve() initializes this service before spawning. At most 64 slots
            // exist, so the 64-entry queue always has space for this owned slot.
            let slot = self.slot.take().unwrap();
            let sender = slot.0.clone();
            if let Err(error) = sender.try_send((self.child.take().unwrap(), slot)) {
                eprintln!("terminal child reaper unavailable: {error}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, atomic::AtomicBool};

    #[test]
    fn shutdown_signals_each_group_once_and_falls_back_to_the_child() {
        let targets = |foreground, own, group, fails| {
            let mut sent = Vec::new();
            signal_pty(20, foreground, own, group, |target| {
                sent.push(target);
                target != fails
            });
            sent
        };
        assert_eq!(targets(20, 10, 20, 0), [-20]);
        assert_eq!(targets(30, 10, 20, 0), [-30, -20]);
        assert_eq!(targets(30, 10, 30, 0), [-30, -20]);
        assert_eq!(targets(10, 10, 20, 0), [-20]);
        assert_eq!(targets(20, 20, 20, 0), [20]);
        for foreground in [-1, 0, 1] {
            assert_eq!(targets(foreground, 10, 20, 0), [-20]);
        }
        assert_eq!(targets(20, 10, 20, -20), [-20, 20]);
        assert_eq!(targets(30, 10, 20, -20), [-30, -20, 20]);
        assert_eq!(targets(30, 10, 20, -30), [-30, -20]);
        assert_eq!(targets(20, 10, -1, 0), [-20, 20]);
        assert_eq!(targets(30, 10, 40, 0), [-30, -20, 20]);
    }

    #[test]
    fn short_hangup_reads_share_a_bounded_backoff() {
        let mut pacing = DrainPacing::default();
        let active = Some(Duration::from_millis(1));
        let idle = Some(Duration::from_millis(10));
        assert_eq!(pacing.backoff(false), idle);
        // Simulate 32 KiB returned in 1 KiB chunks without a timing threshold.
        for read in 1..=32 {
            assert_eq!(pacing.backoff(true), if read % 8 == 0 { active } else { None });
            pacing.polled(1, 10, Duration::ZERO);
        }
        assert_eq!(pacing.backoff(true), None);
        assert_eq!(pacing.backoff(false), active);
        assert_eq!(pacing.backoff(false), idle);
    }

    #[test]
    fn refill_pauses_end_a_burst_and_only_a_real_timeout_rearms_the_poll() {
        let mut pacing = DrainPacing::default();
        for _ in 0..7 { assert_eq!(pacing.backoff(true), None); }
        pacing.polled(1, 10, BURST_PAUSE);
        assert_eq!(pacing.backoff(true), None);
        for (result, timeout) in [(1, 10), (-1, 10), (0, 0)] {
            pacing.polled(0, 10, IDLE_REAP_POLL);
            assert!(pacing.poll_timed_out);
            assert_eq!(pacing.backoff(false), None);
            pacing.polled(result, timeout, Duration::ZERO);
            assert!(!pacing.poll_timed_out);
            assert_eq!(pacing.backoff(false), Some(IDLE_REAP_POLL));
        }
    }

    #[test]
    fn failed_reaper_start_does_not_poison_the_next_launch() {
        let cache = Mutex::new(None);
        let first = shared_reaper(&cache, || Err("no threads available".into()));
        assert_eq!(first.unwrap_err(), "no threads available");
        let (tx, _rx) = mpsc::sync_channel(1);
        shared_reaper(&cache, || Ok(tx)).unwrap();
        shared_reaper(&cache, || panic!("a running reaper must be reused")).unwrap();
    }

    #[derive(Debug)]
    struct DelayedChild(Arc<AtomicBool>);
    impl portable_pty::ChildKiller for DelayedChild {
        fn kill(&mut self) -> std::io::Result<()> { panic!("use explicit, nonblocking signals"); }
        fn clone_killer(&self) -> Box<dyn portable_pty::ChildKiller + Send + Sync> { Box::new(Self(self.0.clone())) }
    }
    impl Child for DelayedChild {
        fn try_wait(&mut self) -> std::io::Result<Option<ExitStatus>> {
            Ok(self.0.load(Ordering::SeqCst).then(|| ExitStatus::with_exit_code(0)))
        }
        fn wait(&mut self) -> std::io::Result<ExitStatus> { panic!("blocking wait would hang PTY shutdown"); }
        fn process_id(&self) -> Option<u32> { None }
    }
    #[test]
    fn refill_wait_respects_the_remaining_grace_period() {
        assert_eq!(refill_timeout_ms(Duration::ZERO), 0);
        assert_eq!(refill_timeout_ms(Duration::from_micros(999)), 0);
        assert_eq!(refill_timeout_ms(Duration::from_micros(3_500)), 3);
        assert_eq!(refill_timeout_ms(Duration::MAX), 10);
    }

    #[test]
    fn reap_checks_resume_after_a_burst_then_a_silent_writer() {
        use std::io::{ErrorKind, Read, Write};
        use std::os::fd::AsRawFd;
        use std::os::unix::net::UnixStream;

        let (mut reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        writer.write_all(&[1; 16]).unwrap();
        let ready = Arc::new(AtomicBool::new(false));
        let mut child = ChildGuard::new(Box::new(DelayedChild(ready.clone())), reader.as_raw_fd(), ChildSlot::reserve().unwrap());
        let mut reads = 0;
        let mut dry = 0;
        let deadline = Instant::now() + Duration::from_secs(1);
        assert!(child.wait_until(deadline, &mut || match reader.read(&mut [0]) {
            Ok(1) => { reads += 1; true }
            Err(e) if e.kind() == ErrorKind::WouldBlock => {
                dry += 1;
                if dry == 2 { ready.store(true, Ordering::SeqCst); }
                false
            }
            other => panic!("unexpected drain result {other:?}"),
        }).unwrap());
        assert_eq!((reads, dry), (16, 2));
    }

    #[test]
    fn delayed_reaping_has_a_deadline_and_retains_child_ownership() {
        let ready = Arc::new(AtomicBool::new(false));
        let mut child = ChildGuard::new(Box::new(DelayedChild(ready.clone())), -1, ChildSlot::reserve().unwrap());
        let start = Instant::now();
        let mut calls = 0;
        assert!(!child.wait_until(start + Duration::from_millis(40), &mut || { calls += 1; false }).unwrap());
        assert!(calls <= 4);
        assert!(start.elapsed() < Duration::from_millis(500));
        // Drop transfers ownership without another wait, then the one shared
        // reaper releases the child once the kernel reports it is reapable.
        child.cleanup_attempted = true;
        let weak = Arc::downgrade(&ready);
        drop(child);
        assert!(weak.strong_count() > 1);
        ready.store(true, Ordering::SeqCst);
        for _ in 0..100 {
            if weak.strong_count() == 1 { return; }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("deferred child was not reaped");
    }
}
