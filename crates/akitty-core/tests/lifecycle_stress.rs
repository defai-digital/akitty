//! Required bounded PTY lifecycle stress; increase AKITTY_STRESS_ROUNDS for a soak.
use akitty_core::request;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

struct Session(u64);
impl Session {
    fn new() -> Self {
        Self(call(json!({"op":"create","cols":80,"rows":12,"shell":"/bin/sh","cwd":"/tmp","scrollback":100}))["id"].as_u64().unwrap())
    }
    fn command(&self, op: &str, mut args: Value) -> Value {
        args["op"] = op.into(); args["id"] = self.0.into(); call(args)
    }
}
impl Drop for Session {
    fn drop(&mut self) { call(json!({"op":"close","id":self.0})); }
}
fn call(value: Value) -> Value {
    let reply = request(&serde_json::to_vec(&value).unwrap());
    assert_eq!(reply["ok"], true, "{reply}"); reply["data"].clone()
}
fn descriptors() -> usize {
    // SAFETY: F_GETFD only queries descriptor validity; it does not change ownership.
    (0..4096).filter(|fd| unsafe { libc::fcntl(*fd, libc::F_GETFD) } >= 0).count()
}
#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn mach_port_deallocate(task: libc::mach_port_t, name: libc::mach_port_t) -> libc::kern_return_t;
}

// The `mach2` crate is not an Akitty dependency; this test uses the existing libc Mach bindings.
#[cfg(target_os = "macos")]
#[allow(deprecated)]
fn task_resources() -> Option<(usize, usize)> {
    // SAFETY: task_info writes at most info_count mach_task_basic_info integers into `info`. task_threads
    // allocates a thread-port array that this function releases and deallocates. Both inspect the current task.
    unsafe {
        let task = libc::mach_task_self_;
        let mut info: libc::mach_task_basic_info = std::mem::zeroed();
        let mut info_count = libc::MACH_TASK_BASIC_INFO_COUNT;
        if libc::task_info(task, libc::MACH_TASK_BASIC_INFO, &mut info as *mut _ as libc::task_info_t, &mut info_count) != libc::KERN_SUCCESS {
            return None;
        }
        let rss = info.resident_size as usize;
        let mut ports: *mut libc::thread_act_t = std::ptr::null_mut();
        let mut port_count = 0;
        if libc::task_threads(task, &mut ports, &mut port_count) != libc::KERN_SUCCESS {
            return None;
        }
        for index in 0..port_count {
            mach_port_deallocate(task, *ports.add(index as usize));
        }
        libc::vm_deallocate(task, ports as libc::vm_address_t, port_count as usize * std::mem::size_of::<libc::thread_act_t>());
        Some((rss, port_count as usize))
    }
}

#[cfg(target_os = "linux")]
fn task_resources() -> Option<(usize, usize)> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let field = |name: &str| status.lines().find_map(|line| line.strip_prefix(name));
    let rss = field("VmRSS:")?.trim().strip_suffix(" kB")?.trim().parse::<usize>().ok()?;
    let threads = field("Threads:")?.trim().parse().ok()?;
    Some((rss.checked_mul(1024)?, threads))
}

fn wait_for(mut check: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !check() {
        assert!(Instant::now() < deadline, "lifecycle condition timed out");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn concurrent_pty_resize_output_expiry_exit_and_cleanup_settle() {
    let rounds = std::env::var("AKITTY_STRESS_ROUNDS").ok().map(|v| v.parse::<usize>().unwrap()).unwrap_or(12);
    assert!((1..=1000).contains(&rounds));
    // Include first-use reaper initialization in the resource bound.
    let baseline = descriptors();
    let (baseline_rss, baseline_threads) = task_resources().expect("task resource sampling is required");
    for round in 0..rounds {
        let sessions: Vec<_> = (0..8).map(|_| Session::new()).collect();
        let mut pids = Vec::new();
        for session in &sessions {
            session.command("input", json!({"text":"stty -echo; printf '\\033[2J\\033[HPID:%s\\n' $$\r"}));
            wait_for(|| {
                let snapshot = session.command("snapshot", json!({"compact":true}));
                let pid = snapshot["lines"].as_array().unwrap().iter().filter_map(|line| line.as_str()?.trim().strip_prefix("PID:")?.parse::<i32>().ok()).next();
                if let Some(pid) = pid { pids.push(pid); true } else { false }
            });
            for step in 0..12 {
                session.command("resize", json!({"cols":60+step,"rows":12+step%4}));
                session.command("input", json!({"text":"printf 'load\\n'\r"}));
            }
            // An interrupted synchronized update must recover in the PTY worker without UI polling.
            session.command("input", json!({"text":"printf '\\033[?2026hRECOVERED\\n'; sleep 0.3; printf 'AFTER\\n'\r"}));
        }
        for session in &sessions {
            wait_for(|| session.command("snapshot", json!({"compact":true}))["lines"].as_array().unwrap().iter().any(|line| line.as_str().unwrap().contains("RECOVERED")));
        }
        // Half exit normally, half are closed during continuous output.
        for (index, session) in sessions.iter().enumerate() {
            session.command("input", json!({"text":if index%2 == 0 { "exit 0\r" } else { "while :; do printf 'busy\\n'; done\r" }}));
        }
        let started = Instant::now();
        std::thread::scope(|scope| {
            for session in &sessions {
                scope.spawn(move || {
                    let reply = request(&serde_json::to_vec(&json!({"op":"close","id":session.0})).unwrap());
                    if reply["ok"] != true {
                        // Bounded close may hand a killed child to the shared reaper.
                        // This is acceptable only if the PID and descriptors settle below.
                        assert_eq!(reply["error"], "terminal child did not exit within 1 second; cleanup continues in background", "{reply}");
                        eprintln!("round {round}: bounded close used background reaping");
                    }
                });
            }
        });
        assert!(started.elapsed() < Duration::from_secs(5), "close exceeded bound");
        drop(sessions); // Exercise idempotent close too.
        wait_for(|| pids.iter().all(|pid| {
            // SAFETY: signal zero checks only these test-owned child PIDs.
            (unsafe { libc::kill(*pid, 0) }) == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
        }));
        wait_for(|| descriptors() <= baseline + 2);
        let rss_bound = baseline_rss + 64 * 1024 * 1024;
        wait_for(|| {
            task_resources().is_some_and(|(rss, threads)| threads <= baseline_threads + 2 && rss <= rss_bound)
        });
        let (rss, threads) = task_resources().expect("task resource sampling is required");
        eprintln!("round {round}: 8 children reaped; descriptors {} (baseline {baseline}); threads {threads} (baseline {baseline_threads}); rss {rss} (baseline {baseline_rss})", descriptors());
    }
}
