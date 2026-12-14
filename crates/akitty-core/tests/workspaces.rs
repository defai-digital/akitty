use serde_json::{Value, json};
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const HELPER: &str = env!("CARGO_BIN_EXE_akitty-workspace");

struct Daemon {
    path: PathBuf,
    child: Child,
}

impl Daemon {
    fn start() -> Self {
        Self::launch(|_| Command::new(HELPER))
    }

    fn launch(make: impl FnOnce(&PathBuf) -> Command) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = PathBuf::from(format!(
            "/tmp/ak-ws-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let child = make(&path)
            .arg("serve")
            .env("AKITTY_WORKSPACE_DIR", &path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let daemon = Self { path, child };
        // The socket pathname can exist before the listener accepts connections.
        wait(|| match UnixStream::connect(daemon.path.join("session.sock")) {
            Ok(_) => Some(()),
            Err(error) if matches!(error.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused) => None,
            Err(error) => panic!("workspace listener failed: {error}"),
        });
        daemon
    }

    fn connect(&self) -> Client {
        let stream = UnixStream::connect(self.path.join("session.sock")).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(4)))
            .unwrap();
        Client(stream)
    }

    fn create(&self, name: &str) -> Client {
        let mut client = self.connect();
        ok(client
            .rpc(json!({"op": "create", "name": name, "shell": "/bin/sh", "scrollback": 400})));
        client
    }
}

#[cfg(all(target_os = "macos", debug_assertions))]
#[path = "workspaces/local.rs"]
mod local;

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.path);
    }
}

struct Client(UnixStream);
impl Client {
    fn rpc(&mut self, request: Value) -> Value {
        rpc(&mut self.0, request)
    }
    fn call(&mut self, mut request: Value) -> Value {
        request["id"] = json!(0);
        ok(self.rpc(json!({"op":"call", "request":request})))
    }
    fn input(&mut self, text: &str) {
        self.call(json!({"op":"input", "text":text}));
    }
    fn snapshot(&mut self) -> Value {
        self.call(json!({"op":"snapshot", "compact":true}))
    }
}

fn rpc(link: &mut (impl Read + Write), mut request: Value) -> Value {
    if request["version"].is_null() {
        request["version"] = json!(1);
    }
    let bytes = serde_json::to_vec(&request).unwrap();
    link.write_all(&(bytes.len() as u32).to_be_bytes()).unwrap();
    link.write_all(&bytes).unwrap();
    link.flush().unwrap();
    let mut header = [0; 4];
    link.read_exact(&mut header).unwrap();
    let mut reply = vec![0; u32::from_be_bytes(header) as usize];
    link.read_exact(&mut reply).unwrap();
    serde_json::from_slice(&reply).unwrap()
}

fn ok(response: Value) -> Value {
    assert_eq!(response["ok"], true, "{response}");
    response["data"].clone()
}

fn wait<T>(mut predicate: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(7);
    loop {
        if let Some(value) = predicate() {
            return value;
        }
        assert!(Instant::now() < deadline, "workspace condition timed out");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn line_with<'a>(snapshot: &'a Value, prefix: &str) -> Option<&'a str> {
    snapshot["lines"]
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .find_map(|line| line.trim().strip_prefix(prefix))
}

#[test]
fn detach_keeps_live_process_and_modes_then_end_removes_name() {
    let daemon = Daemon::start();
    let mut client = daemon.create("build");
    let started = ok(client.rpc(json!({"op":"hello"})));
    assert_eq!(started["protocol"], 1);
    let mode = fs::metadata(daemon.path.join("session.sock"))
        .unwrap()
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);

    let mut second = daemon.connect();
    assert_eq!(
        second.rpc(json!({"op":"attach","name":"build"}))["ok"],
        false
    );
    assert_eq!(
        second.rpc(json!({"op":"call","request":{"op":"input","id":0,"text":"exit\n"}}))["ok"],
        false
    );
    assert_eq!(
        client.rpc(json!({"op":"call","request":{"op":"control_acquire","id":0,"actor":"agent"}}))
            ["ok"],
        false
    );
    assert_eq!(client.rpc(json!({"op":"hello","version":0}))["ok"], false);

    let gate = daemon.path.join("continue");
    let done = daemon.path.join("done");
    client.input(&format!(
        "printf '\\033[?1049h\\033[?2004h\\033[2J\\033[H'; printf 'PID=%s\\n' \"$$\"; while [ ! -e '{}' ]; do sleep 0.02; done; stty raw -echo; printf '\\a\\033]52;c;aGk=\\007\\033[H\\033[6n'; dd bs=1 count=6 of=/dev/null 2>/dev/null; stty sane; printf 'PID-AFTER=%s\\n' \"$$\"; : > '{}'\n",
        gate.display(), done.display()
    ));
    let pid = wait(|| line_with(&client.snapshot(), "PID=")?.parse::<u32>().ok());
    drop(client);
    wait(|| (ok(second.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    fs::write(&gate, "").unwrap();

    wait(|| done.exists().then_some(()));

    let mut attached = daemon.connect();
    ok(attached.rpc(json!({"op":"attach","name":"build"})));
    attached.call(json!({"op":"resize","cols":84,"rows":24}));
    let snapshot = wait(|| {
        let snapshot = attached.snapshot();
        (snapshot["cols"] == 84
            && snapshot["rows"] == 24
            && line_with(&snapshot, "PID-AFTER=").and_then(|p| p.parse::<u32>().ok()) == Some(pid))
        .then_some(snapshot)
    });
    assert_eq!(snapshot["alternate"], true);
    assert_eq!(snapshot["bracketed_paste"], true);
    assert_eq!(snapshot["cols"], 84);
    assert_eq!(snapshot["rows"], 24);
    assert_eq!(snapshot["clipboard"], json!([]));
    assert_ne!(snapshot["bell"], true);
    let since = snapshot["revision"].clone();
    attached.input("exit 7\n");
    let exited = wait(|| {
        let snapshot = attached.call(json!({"op":"snapshot","since":since,"compact":true}));
        (snapshot["exited"] == true).then_some(snapshot)
    });
    assert_eq!(exited["exit_code"], 7);
    ok(attached.rpc(json!({"op":"end"})));
    assert_eq!(ok(second.rpc(json!({"op":"list"}))), json!([]));
}

#[test]
fn reattached_exited_workspace_can_resize_for_review_without_restarting() {
    let daemon = Daemon::start();
    let mut client = daemon.create("finished");
    client.input("printf '\\nresult=%d\\n' 42; exit 7\n");
    drop(client);

    let mut review = daemon.connect();
    wait(|| {
        let entries = ok(review.rpc(json!({"op":"list"})));
        (entries[0]["exited"] == true && entries[0]["attached"] == false).then_some(())
    });
    ok(review.rpc(json!({"op":"attach","name":"finished"})));
    let before = review.snapshot();
    assert_eq!(before["exit_code"], 7);
    review.call(json!({"op":"cell_size","width":10,"height":18}));
    review.call(json!({"op":"resize","cols":72,"rows":20}));
    let after = review.call(json!({"op":"snapshot","since":before["revision"],"compact":true}));
    assert_eq!(after["cols"], 72);
    assert_eq!(after["rows"], 20);
    assert_eq!(after["exit_code"], 7);
    assert_eq!(line_with(&after, "result="), Some("42"));
    assert_eq!(
        review.rpc(json!({"op":"call","request":{"op":"input","id":0,"text":"x"}}))["ok"],
        false
    );
    ok(review.rpc(json!({"op":"end"})));
}

#[test]
fn relay_death_drops_writer_and_thirty_sessions_remain_attachable() {
    let daemon = Daemon::start();
    let mut relay = Command::new(HELPER)
        .arg("relay")
        .env("AKITTY_WORKSPACE_DIR", &daemon.path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    struct Pipes(std::process::ChildStdout, std::process::ChildStdin);
    impl Read for Pipes {
        fn read(&mut self, data: &mut [u8]) -> std::io::Result<usize> {
            self.0.read(data)
        }
    }
    impl Write for Pipes {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            self.1.write(data)
        }
        fn flush(&mut self) -> std::io::Result<()> {
            self.1.flush()
        }
    }
    let mut pipes = Pipes(relay.stdout.take().unwrap(), relay.stdin.take().unwrap());
    ok(rpc(
        &mut pipes,
        json!({"op":"create","name":"relay","shell":"/bin/sh"}),
    ));
    relay.kill().unwrap();
    relay.wait().unwrap();
    let mut listing = daemon.connect();
    wait(|| (ok(listing.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    for index in 1..30 {
        drop(daemon.create(&format!("build-{index}")));
    }
    assert_eq!(
        ok(listing.rpc(json!({"op":"list"})))
            .as_array()
            .unwrap()
            .len(),
        30
    );
    for name in
        std::iter::once("relay".to_owned()).chain((1..30).map(|index| format!("build-{index}")))
    {
        let mut client = daemon.connect();
        ok(client.rpc(json!({"op":"attach","name":name})));
        assert_eq!(client.snapshot()["exited"], false);
        ok(client.rpc(json!({"op":"end"})));
    }
}

#[test]
fn malformed_frames_release_attachment_without_ending_the_session() {
    let daemon = Daemon::start();
    let mut client = daemon.create("retained");
    client.0.write_all(&u32::MAX.to_be_bytes()).unwrap();
    assert_eq!(client.0.read(&mut [0]).unwrap(), 0);
    let mut replacement = daemon.connect();
    ok(replacement.rpc(json!({"op":"attach","name":"retained"})));
    assert_eq!(replacement.snapshot()["exited"], false);
    ok(replacement.rpc(json!({"op":"end"})));
}

#[test]
fn concurrent_create_reserves_the_name_and_failed_launch_returns_it() {
    let daemon = Daemon::start();
    let mut client = daemon.connect();
    let bad = client.rpc(json!({"op":"create","name":"retry","shell":"not-an-absolute-path"}));
    assert_eq!(bad["ok"], false);
    assert_eq!(ok(client.rpc(json!({"op":"list"}))), json!([]));
    let barrier = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        let writers = (0..2)
            .map(|_| {
                scope.spawn(|| {
                    let mut client = daemon.connect();
                    barrier.wait();
                    let result =
                        client.rpc(json!({"op":"create","name":"retry","shell":"/bin/sh"}));
                    (result["ok"] == true, client)
                })
            })
            .collect::<Vec<_>>();
        let mut attached = Vec::new();
        for writer in writers {
            let (success, client) = writer.join().unwrap();
            if success {
                attached.push(client);
            }
        }
        assert_eq!(attached.len(), 1);
        ok(attached[0].rpc(json!({"op":"end"})));
    });
    assert_eq!(ok(client.rpc(json!({"op":"list"}))), json!([]));
}
