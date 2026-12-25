//! Opt-in measurement of the product's PTY worker, parser and model, excluding rendering.
use akitty_core::request;
use serde_json::{Value, json};
use std::path::Path;
use std::time::{Duration, Instant};

struct Session(u64);
impl Session {
    fn new() -> Self {
        let response = request(&serde_json::to_vec(&json!({
            "op": "create", "cols": 120, "rows": 40, "scrollback": 0, "shell": "/bin/sh",
        })).unwrap());
        assert_eq!(response["ok"], true, "{response}");
        Self(response["data"]["id"].as_u64().unwrap())
    }
    fn call(&self, op: &str, mut fields: Value) -> Value {
        fields["op"] = json!(op); fields["id"] = json!(self.0);
        let response = request(&serde_json::to_vec(&fields).unwrap());
        assert_eq!(response["ok"], true, "{response}");
        response["data"].clone()
    }
    fn wait_title(&self, title: &str) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let state = self.call("shell_state", json!({}));
            if state["title"] == title { return; }
            assert_ne!(state["exited"], true, "shell exited: {state}");
            assert!(Instant::now() < deadline, "waiting for {title}: {state}");
            std::thread::sleep(Duration::from_millis(1));
        }
    }
}
impl Drop for Session {
    fn drop(&mut self) { self.call("close", json!({})); }
}

fn measure(path: &Path, label: &str, pattern: &str) {
    let mut payload = pattern.repeat((8 * 1024 * 1024) / pattern.len());
    payload.push_str("\x1b[0m\r\nPTY_PAYLOAD_END\r\n");
    std::fs::write(path, &payload).unwrap();
    let session = Session::new();
    // Disable echo and output newline translation; no startup or setup is timed.
    session.call("input", json!({"text": "stty -echo -onlcr; PS1=; printf '\\033]2;ready\\007'\n"}));
    session.wait_title("ready");
    let mut samples = Vec::new();
    for sample in 0..14 {
        let title = format!("finished-{sample}");
        // POSIX shell quoting also handles a checkout or temporary directory with spaces.
        let quoted = format!("'{}'", path.to_str().unwrap().replace('\'', "'\\''"));
        let command = format!("cat {quoted}; printf '\\033]2;{title}\\007'\n");
        let start = Instant::now();
        session.call("input", json!({"text": command}));
        session.wait_title(&title);
        let elapsed = start.elapsed().as_nanos();
        if sample >= 3 { samples.push(elapsed); }
        let snapshot = session.call("snapshot", json!({"compact": true}));
        assert_eq!(snapshot["error"], Value::Null, "{snapshot}");
        assert!(snapshot["lines"].as_array().unwrap().iter().any(|line| line.as_str().unwrap().contains("PTY_PAYLOAD_END")));
    }
    samples.sort_unstable();
    let p50 = samples[samples.len() / 2] as f64 / 1e9;
    println!("PTY {label}: {:.2} MiB/s; bytes={}; p50_ms={:.3}; sorted_samples_ns={samples:?}",
             payload.len() as f64 / 1048576.0 / p50, payload.len(), p50 * 1000.0);
}

/// `cargo test --release --locked -p akitty-core --test pty_throughput -- --ignored --nocapture`.
#[test]
#[ignore = "benchmark; run explicitly in release mode"]
fn pty_throughput() {
    if cfg!(debug_assertions) { panic!("run this benchmark in release mode"); }
    let directory = std::env::temp_dir().join(format!("akitty-pty-throughput-{}", std::process::id()));
    std::fs::create_dir(&directory).unwrap();
    let path = directory.join("payload.txt");
    measure(&path, "ascii", "the quick brown fox jumps over the lazy dog 0123456789\r\n");
    measure(&path, "ansi", "\x1b[38;2;23;175;92mcolored output\x1b[0m regular output 0123456789\r\n");
    measure(&path, "unicode", "漢字かな한글 👩‍💻 e\u{301} terminal output\r\n");
    std::fs::remove_file(path).unwrap();
    std::fs::remove_dir(directory).unwrap();
}

fn cpu(who: libc::c_int) -> f64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    // SAFETY: getrusage fills the zeroed rusage this frame owns.
    let usage = unsafe { libc::getrusage(who, usage.as_mut_ptr()); usage.assume_init() };
    let seconds = |time: libc::timeval| time.tv_sec as f64 + time.tv_usec as f64 / 1e6;
    seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// CPU time of the calling thread, so the driver's own polling is not charged to a mode.
fn driver_cpu() -> f64 {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: clock_gettime fills the timespec this frame owns.
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut time); }
    time.tv_sec as f64 + time.tv_nsec as f64 / 1e9
}

struct Flood { mibs: f64, cpu_ms_per_mib: f64, spread: f64, echo_ms: Vec<f64>, redraw_ms: Vec<f64> }

/// `count` real sessions print at once while one more answers, like a pane the user types in:
/// in turn with a few bytes and with 3 KiB, which is a small redraw and enough to need a turn. Every session must finish with its own final line on screen.
fn flood(paths: &[std::path::PathBuf], bytes: &[usize], count: usize, repeat: usize, mode: &str) -> Flood {
    let response = request(&serde_json::to_vec(&json!({"op": "throughput", "mode": mode})).unwrap());
    assert_eq!(response["ok"], true, "{response}");
    let children = cpu(libc::RUSAGE_CHILDREN);
    let sessions: Vec<_> = (0..count).map(|_| Session::new()).collect();
    let quiet = Session::new();
    for session in &sessions {
        session.call("input", json!({"text": "stty -echo -onlcr; PS1=; printf '\\033]2;ready\\007'\n"}));
    }
    quiet.call("input", json!({"text": "stty -echo; PS1=; b=$(printf '%03072d' 0); printf '\\033]2;ready\\007'; while read x; do case $x in r*) printf '\\r%s' \"$b\";; esac; printf '\\033]2;%s\\007' \"$x\"; done\n"}));
    for session in sessions.iter().chain([&quiet]) { session.wait_title("ready"); }
    std::thread::sleep(Duration::from_millis(50));
    let own = cpu(libc::RUSAGE_SELF) - driver_cpu();
    let start = Instant::now();
    let mut total = 0;
    for (index, session) in sessions.iter().enumerate() {
        let file = index % paths.len();
        total += bytes[file] * repeat;
        let files = format!("'{}' ", paths[file].to_str().unwrap()).repeat(repeat);
        session.call("input", json!({"text": format!("cat {files}; printf '\\r\\nEND-{index}\\r\\n\\033]2;done\\007'\n")}));
    }
    let mut finished = vec![None; count];
    let mut quiet_ms = [Vec::new(), Vec::new()];
    let mut probe = 0;
    while finished.iter().any(Option::is_none) {
        assert!(start.elapsed() < Duration::from_secs(60), "{mode}: a flooding session never finished");
        let sent = Instant::now();
        probe += 1;
        let kind = probe % 2;
        let title = format!("{}{probe}", ["e", "r"][kind]);
        quiet.call("input", json!({"text": format!("{title}\n")}));
        while quiet.call("shell_state", json!({}))["title"] != title.as_str() {
            assert!(sent.elapsed() < Duration::from_secs(20), "{mode}: the quiet session stopped answering");
            std::thread::sleep(Duration::from_micros(50));
        }
        quiet_ms[kind].push(sent.elapsed().as_secs_f64() * 1000.0);
        for (index, session) in sessions.iter().enumerate() {
            if finished[index].is_none() && session.call("shell_state", json!({}))["title"] == "done" {
                finished[index] = Some(start.elapsed().as_secs_f64());
            }
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let own = cpu(libc::RUSAGE_SELF) - driver_cpu() - own;
    for (index, session) in sessions.iter().enumerate() {
        let snapshot = session.call("snapshot", json!({"compact": true}));
        assert_eq!(snapshot["error"], Value::Null, "{snapshot}");
        assert!(snapshot["lines"].as_array().unwrap().iter().any(|line| line.as_str().unwrap().contains(&format!("END-{index}"))));
    }
    // The shells and the `cat`s they waited for are only accounted once they are reaped.
    drop((sessions, quiet));
    let used = own + cpu(libc::RUSAGE_CHILDREN) - children;
    let times: Vec<f64> = finished.into_iter().flatten().collect();
    let last = times.iter().copied().fold(0.0, f64::max);
    let mib = total as f64 / 1048576.0;
    let [echo_ms, redraw_ms] = quiet_ms;
    Flood {
        mibs: mib / last, cpu_ms_per_mib: used * 1000.0 / mib,
        spread: times.iter().copied().fold(f64::MAX, f64::min) / last, echo_ms, redraw_ms,
    }
}

/// Standard and Ultra with several busy sessions, in alternating order:
/// `cargo test --release --locked -p akitty-core --test pty_throughput pty_many_sessions -- --ignored --nocapture`.
#[test]
#[ignore = "benchmark; run explicitly in release mode"]
fn pty_many_sessions() {
    if cfg!(debug_assertions) { panic!("run this benchmark in release mode"); }
    let directory = std::env::temp_dir().join(format!("akitty-pty-many-{}", std::process::id()));
    std::fs::create_dir(&directory).unwrap();
    let patterns = [
        "the quick brown fox jumps over the lazy dog 0123456789\r\n",
        "\x1b[38;2;23;175;92mcolored output\x1b[0m regular output 0123456789\r\n",
        "漢字かな한글 👩‍💻 e\u{301} terminal output\r\n",
    ];
    let (paths, bytes): (Vec<_>, Vec<_>) = patterns.iter().enumerate().map(|(index, pattern)| {
        let payload = pattern.repeat((1024 * 1024) / pattern.len());
        let path = directory.join(format!("payload-{index}.txt"));
        std::fs::write(&path, &payload).unwrap();
        (path, payload.len())
    }).unzip();
    let median = |values: &mut Vec<f64>, at: f64| {
        values.sort_by(f64::total_cmp);
        values[((values.len() - 1) as f64 * at) as usize]
    };
    for count in [1, 2, 4, 8, 16, 32] {
        let repeat = 64 / count;
        let mut results = [Vec::new(), Vec::new()];
        for round in 0..6 {
            for step in 0..2 {
                let mode = (round + step) % 2;
                results[mode].push(flood(&paths, &bytes, count, repeat, ["standard", "ultra"][mode]));
            }
        }
        for (mode, runs) in ["standard", "ultra"].iter().zip(&results) {
            let column = |value: fn(&Flood) -> f64| runs.iter().map(value).collect::<Vec<_>>();
            // Percentiles per run first: a slower run takes more probes and must not weigh more.
            let latency = |values: fn(&Flood) -> &Vec<f64>| {
                let at = |point: f64| median(&mut runs.iter().map(|run| median(&mut values(run).clone(), point)).collect(), 0.5);
                let worst = runs.iter().flat_map(|run| values(run).iter().copied()).fold(0.0, f64::max);
                format!("{:.2}/{:.2}/{worst:.2}", at(0.5), at(0.95))
            };
            let mut rates = column(|run| run.mibs);
            let middle = median(&mut rates, 0.5);
            println!("SESSIONS {count:>2} {mode:<8} total {middle:>6.1} MiB/s ({:.1}-{:.1}); CPU {:>5.1} ms/MiB; first/last finish {:.2}; quiet pane p50/p95/max ms: echo {}, 3 KiB {}",
                rates[0], rates[rates.len() - 1], median(&mut column(|run| run.cpu_ms_per_mib), 0.5), median(&mut column(|run| run.spread), 0.5),
                latency(|run| &run.echo_ms), latency(|run| &run.redraw_ms));
        }
    }
    std::fs::remove_dir_all(directory).unwrap();
}
