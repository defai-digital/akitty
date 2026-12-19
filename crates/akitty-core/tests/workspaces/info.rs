use super::*;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStringExt;
use std::process::Output;

const MISSING: &str = "missing/relative-workspace";

fn offline<T: AsRef<OsStr>>(args: &[T], workspace: Option<&str>) -> Output {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "ak-info-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir(&dir).unwrap();
    let mut command = Command::new(HELPER);
    command.args(args).current_dir(&dir).env_remove("HOME");
    match workspace {
        Some(path) => command.env("AKITTY_WORKSPACE_DIR", path),
        None => command.env_remove("AKITTY_WORKSPACE_DIR"),
    };
    let output = command.output().unwrap();
    fs::remove_dir(&dir).expect("offline command left files behind");
    output
}

fn assert_usage(output: &Output) {
    assert!(!output.status.success());
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
    .to_lowercase();
    assert!(text.contains("usage"), "expected usage, got: {text}");
    assert!(
        !text.contains("panicked"),
        "argument handling panicked: {text}"
    );
}

#[test]
fn version_and_help_work_offline_without_creating_files() {
    let expected = format!("akitty-workspace {}\n", env!("CARGO_PKG_VERSION"));
    for workspace in [None, Some(MISSING)] {
        let version = offline(&["--version"], workspace);
        assert!(version.status.success());
        assert_eq!(String::from_utf8(version.stdout).unwrap(), expected);
        let help = offline(&["--help"], workspace);
        assert!(help.status.success());
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&help.stdout),
            String::from_utf8_lossy(&help.stderr)
        )
        .to_lowercase();
        assert!(
            text.contains("usage") && text.contains("akitty-workspace"),
            "{text}"
        );
    }
}

#[test]
fn installed_capabilities_match_live_features_and_bound_runtime_capacity() {
    let daemon = Daemon::start();
    let hello = ok(daemon.connect().rpc(json!({"op": "hello"})));
    let live = hello["pty_limit"].as_u64().unwrap();
    assert!((1..=32).contains(&live));
    assert_eq!(hello["pane_limit"], live.min(8));
    assert_eq!(hello["protocol"], 1);
    assert_eq!(hello["ssh_permission_protocol"], json!(cfg!(target_os = "linux").then_some(3)));
    let review = if cfg!(target_os = "linux") {
        "preview"
    } else {
        "unavailable"
    };
    for workspace in [None, Some(MISSING)] {
        let output = offline(&["--capabilities"], workspace);
        assert!(output.status.success());
        let report: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(report["scope"], "installed_helper");
        assert_eq!(report["os"], std::env::consts::OS);
        assert_eq!(report["arch"], std::env::consts::ARCH);
        assert_eq!(report["ssh_permission_review"], review);
        let mut installed = hello.clone();
        installed["pane_limit"] = json!(8);
        installed["pty_limit"] = json!(32);
        assert_eq!(report["capabilities"], installed);
    }
}

#[test]
fn extra_and_non_utf8_arguments_report_usage_without_panicking() {
    for (args, workspace) in [
        (&["--version", "extra"][..], None),
        (&["--capabilities", "extra"][..], Some(MISSING)),
    ] {
        assert_usage(&offline(args, workspace));
    }
    let non_utf8 = std::ffi::OsString::from_vec(vec![b'-', b'-', 0xff]);
    assert_usage(&offline(&[non_utf8], None));
}
