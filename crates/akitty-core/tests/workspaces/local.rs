use super::*;

fn local_daemon() -> Daemon {
    Daemon::launch(|path| {
        fs::create_dir(path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        let app = path.join("test.app/Contents");
        let binary = app.join("MacOS/akitty-workspace");
        let resources = app.join("Resources/shell-integration");
        fs::create_dir_all(binary.parent().unwrap()).unwrap();
        fs::create_dir_all(&resources).unwrap();
        fs::copy(HELPER, &binary).unwrap();
        let source = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../macos/Sources/AkittyKit/Resources/shell-integration");
        for file in ["bashrc", "akitty.bash", ".zshenv", "akitty.zsh"] {
            fs::copy(source.join(file), resources.join(file)).unwrap();
        }
        // Reproduce the GUI's soft limit in the test child only. exec keeps
        // this harness as the direct parent of the isolated debug helper.
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", r#"ulimit -S -n 256 && exec "$@""#, "fixture"])
            .arg(binary)
            .env_remove("BASH_ENV")
            .env("AKITTY_AGENT_TOKEN", "fixture-only")
            .env("HOME", path)
            .env("ZDOTDIR", path)
            .env("AKITTY_WORKSPACE_TEST_PARENT", "1");
        command
    })
}

fn control(channel: &mut Client, action: Value) -> Value {
    channel.rpc(json!({"version":2, "local":action}))
}

fn start(daemon: &Daemon, shell: &str) -> (Client, Value) {
    start_named(daemon, shell, "local")
}

fn start_named(daemon: &Daemon, shell: &str, name: &str) -> (Client, Value) {
    let mut data = daemon.connect();
    let ids = ok(control(
        &mut data,
        json!({"op":"create","name":name,"cwd":daemon.path,
        "shell":shell,"scrollback":50,"folder_history":false}),
    ));
    wait(|| (data.snapshot()["shell"]["ready"] == true).then_some(()));
    (data, ids)
}

fn bind(daemon: &Daemon, ids: &Value) -> Client {
    bind_named(daemon, ids, "local")
}

fn bind_named(daemon: &Daemon, ids: &Value, name: &str) -> Client {
    let mut channel = daemon.connect();
    let mut request = ids.clone();
    request["name"] = json!(name);
    request["op"] = json!("bind");
    let details = ok(control(&mut channel, request));
    assert!(details["tty_device"].as_u64().unwrap() > 0);
    channel
}

fn reattach(daemon: &Daemon, ids: &Value) -> (Client, Value) {
    let mut observer = daemon.connect();
    wait(|| (ok(observer.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    let mut data = daemon.connect();
    let fresh = ok(control(&mut data, json!({"op":"attach","name":"local","instance":ids["instance"]})));
    assert_eq!(fresh["instance"], ids["instance"]);
    assert_ne!(fresh["attachment"], ids["attachment"]);
    assert_ne!(fresh["secret"], ids["secret"]);
    (data, fresh)
}

fn review(id: &str) -> Value {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: time points to a writable timespec.
    assert_eq!(unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut time) }, 0);
    let deadline = (time.tv_sec as u64 + 15) * 1_000_000_000 + time.tv_nsec as u64;
    json!({"op":"review","request_id":id,"command":"printf 'x' >> proof","pid":123,"deadline_ns":deadline})
}

fn decide(ticket: &Value, decision: &str) -> Value {
    json!({"op":"decide","request_id":ticket["request_id"],"ticket":ticket["ticket"],"decision":decision})
}

#[test]
fn a_manually_started_daemon_does_not_pass_its_trust_token_to_the_shell() {
    let daemon = local_daemon();
    let (mut data, _) = start(&daemon, "/bin/bash");
    data.input("if [ -z \"$AKITTY_AGENT_TOKEN\" ]; then touch isolated; else touch exposed; fi\r");
    wait(|| (daemon.path.join("isolated").exists() || daemon.path.join("exposed").exists()).then_some(()));
    ok(data.rpc(json!({"op":"end"})));
    assert!(daemon.path.join("isolated").exists());
    assert!(!daemon.path.join("exposed").exists());
}

#[test]
fn concurrent_workspaces_with_equal_request_ids_reject_each_others_decisions() {
    let daemon = local_daemon();
    let (mut left, first) = start_named(&daemon, "/bin/bash", "left");
    let (mut right, second) = start_named(&daemon, "/bin/bash", "right");
    let mut a = bind_named(&daemon, &first, "left");
    let mut b = bind_named(&daemon, &second, "right");
    let one = ok(control(&mut a, review("equal")));
    let mut request = review("equal");
    request["command"] = json!("printf 'y' >> proof");
    let two = ok(control(&mut b, request));
    assert_ne!(one["ticket"], two["ticket"]);
    assert!(one.get("lease").is_none() && two.get("lease").is_none());
    assert_eq!(control(&mut a, decide(&two, "allow"))["ok"], false);
    assert_eq!(control(&mut b, decide(&one, "deny"))["ok"], false);
    assert_eq!(left.snapshot()["control"]["agent"], true);
    assert_eq!(right.snapshot()["control"]["agent"], true);
    ok(control(&mut a, decide(&one, "deny")));
    ok(control(&mut b, decide(&two, "deny")));
    ok(left.rpc(json!({"op":"end"})));
    ok(right.rpc(json!({"op":"end"})));
    assert!(!daemon.path.join("proof").exists());
}

#[test]
fn same_user_clients_and_unprivileged_relays_cannot_negotiate_local_control() {
    let daemon = Daemon::start();
    let response = control(
        &mut daemon.connect(),
        json!({"op":"create","name":"unsigned","cwd":daemon.path,
        "shell":"/bin/bash","scrollback":50,"folder_history":false}),
    );
    assert_eq!(response["ok"], false);
    assert!(response["error"].as_str().unwrap().contains("signed AkiTTY app"), "{response}");
    assert_eq!(ok(daemon.connect().rpc(json!({"op":"list"}))), json!([]));
    let daemon = local_daemon();
    let mut legacy = daemon.create("legacy");
    assert_eq!(control(&mut legacy, review("legacy"))["ok"], false);
    assert_eq!(legacy.rpc(json!({"op":"call","request":{"id":0,"op":"shell_state"}}))["ok"], false);
    ok(legacy.rpc(json!({"op":"end"})));
}

#[test]
fn binding_is_single_use_and_an_old_attachment_cannot_revoke_its_replacement() {
    let daemon = local_daemon();
    let (mut data, ids) = start(&daemon, "/bin/bash");
    let mut forged = ids.clone();
    forged["name"] = json!("local");
    forged["op"] = json!("bind");
    forged["secret"] = json!("wrong");
    assert_eq!(control(&mut daemon.connect(), forged.clone())["ok"], false);
    let mut old = bind(&daemon, &ids);
    forged["secret"] = ids["secret"].clone();
    assert_eq!(control(&mut daemon.connect(), forged.clone())["ok"], false);
    assert_eq!(data.rpc(json!({"op":"call","request":{"op":"command_execute","id":0,"lease":1,"authorization":2,"command":"true"}}))["ok"], false);
    let before = ok(control(&mut old, review("before")));
    assert_eq!(data.snapshot()["control"]["agent"], true);
    assert_eq!(data.rpc(json!({"op":"call","request":{"id":0,"op":"input","text":"x"}}))["ok"], false);
    drop(data);
    let (mut replacement, fresh) = reattach(&daemon, &ids);
    assert_eq!(replacement.snapshot()["control"]["agent"], false);
    let mut current = bind(&daemon, &fresh);
    assert_eq!(control(&mut daemon.connect(), forged)["ok"], false);
    assert_eq!(control(&mut current, review("before"))["ok"], false);
    let after = ok(control(&mut current, review("after")));
    // The daemon also retires the old socket even if its peer retains it.
    assert_eq!(old.0.read(&mut [0]).unwrap(), 0);
    drop(old);
    assert_eq!(control(&mut current, decide(&before, "allow"))["ok"], false);
    assert_eq!(replacement.snapshot()["control"]["agent"], true);
    ok(control(&mut current, decide(&after, "deny")));
    assert_eq!(replacement.snapshot()["control"]["agent"], false);
    assert!(!daemon.path.join("proof").exists());
    ok(replacement.rpc(json!({"op":"end"})));
    let (data, new_ids) = start(&daemon, "/bin/bash");
    assert_ne!(new_ids["instance"], ids["instance"]);
    drop(data);
    let mut list = daemon.connect();
    wait(|| (ok(list.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    assert_eq!(list.rpc(json!({"op":"attach","name":"local"}))["ok"], false);
    assert_eq!(
        control(&mut daemon.connect(), json!({"op":"attach","name":"local","instance":ids["instance"]}))["ok"],
        false
    );
    let (mut end, _) = reattach(&daemon, &new_ids);
    ok(end.rpc(json!({"op":"end"})));
}

#[test]
fn control_eof_reclaim_and_expiry_revoke_pending_without_ending_the_shell() {
    let daemon = local_daemon();
    let (mut data, ids) = start(&daemon, "/bin/zsh");
    let mut channel = bind(&daemon, &ids);
    let mut invalid = review("expired");
    invalid["deadline_ns"] = json!(1);
    assert_eq!(control(&mut channel, invalid)["ok"], false);
    let mut brief = review("brief");
    brief["deadline_ns"] = json!(brief["deadline_ns"].as_u64().unwrap() - 14_800_000_000);
    let ticket = ok(control(&mut channel, brief));
    // An idle client must not keep a pending lease past its deadline.
    wait(|| (data.snapshot()["control"]["agent"] == false).then_some(()));
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    assert_eq!(ok(control(&mut channel, json!({"op":"receipt","request_id":"brief"})))["state"], "expired");
    let ticket = ok(control(&mut channel, review("cancelled")));
    ok(control(&mut channel, decide(&ticket, "cancel")));
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    let ticket = ok(control(&mut channel, review("denied")));
    ok(control(&mut channel, decide(&ticket, "deny")));
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    let ticket = ok(control(&mut channel, review("reclaimed")));
    ok(control(&mut channel, json!({"op":"reclaim"})));
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    let ticket = ok(control(&mut channel, review("closed")));
    let mut changed = decide(&ticket, "allow");
    changed["command"] = json!("true");
    // Invalid frames end this control channel and invalidate the review.
    let mut wire = json!({"version":2,"local":changed}).to_string().into_bytes();
    let mut frame = (wire.len() as u32).to_be_bytes().to_vec();
    frame.append(&mut wire);
    channel.0.write_all(&frame).unwrap();
    assert_eq!(channel.0.read(&mut [0]).unwrap(), 0);
    wait(|| (data.snapshot()["control"]["agent"] == false).then_some(()));
    assert!(!daemon.path.join("proof").exists());
    assert_eq!(data.snapshot()["exited"], false);
    ok(data.rpc(json!({"op":"end"})));
}

#[test]
fn changed_kernel_directory_invalidates_approval_even_if_shell_reports_the_old_path() {
    let daemon = local_daemon();
    let (mut data, ids) = start(&daemon, "/bin/bash");
    let mut channel = bind(&daemon, &ids);
    let work = daemon.path.join("work");
    let moved = daemon.path.join("moved");
    fs::create_dir(&work).unwrap();
    data.input("cd work\r");
    wait(|| {
        let snapshot = data.snapshot();
        (snapshot["shell"]["ready"] == true && snapshot["shell"]["cwd"].as_str()?.ends_with("/work"))
            .then_some(())
    });
    let ticket = ok(control(&mut channel, review("moved")));
    assert!(ticket["directory"].as_str().unwrap().ends_with("/work"));
    fs::rename(&work, &moved).unwrap();
    fs::create_dir(&work).unwrap();
    let refused = control(&mut channel, decide(&ticket, "allow"));
    assert_eq!(refused["ok"], false, "{refused}");
    assert!(refused["error"].as_str().unwrap().contains("directory changed"));
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    assert_eq!(data.snapshot()["control"]["agent"], false);
    ok(data.rpc(json!({"op":"end"})));
    assert!(!work.join("proof").exists());
    assert!(!moved.join("proof").exists());
}

#[test]
fn lost_reply_is_resolved_read_only_and_dispatch_never_repeats() {
    let daemon = local_daemon();
    let (data, ids) = start(&daemon, "/bin/bash");
    let mut channel = bind(&daemon, &ids);
    let ticket = ok(control(&mut channel, review("once")));
    let wire = json!({"version":2,"local":decide(&ticket,"allow")}).to_string();
    channel.0.write_all(&(wire.len() as u32).to_be_bytes()).unwrap();
    channel.0.write_all(wire.as_bytes()).unwrap();
    wait(|| (fs::read(daemon.path.join("proof")).ok()?.as_slice() == b"x").then_some(()));
    drop(channel); // Intentionally never read the dispatch receipt.
    drop(data);
    let (mut data, fresh) = reattach(&daemon, &ids);
    let mut channel = bind(&daemon, &fresh);
    let receipt = ok(control(&mut channel, json!({"op":"receipt","request_id":"once"})));
    assert_eq!(receipt["state"], "dispatched");
    assert_eq!(control(&mut channel, decide(&ticket, "allow"))["ok"], false);
    assert_eq!(control(&mut channel, review("once"))["ok"], false);
    assert_eq!(data.snapshot()["control"]["agent"], false);
    ok(data.rpc(json!({"op":"end"})));
    assert_eq!(fs::read(daemon.path.join("proof")).unwrap(), b"x");
}

#[test]
fn an_edited_prompt_and_a_foreground_program_reporting_a_prompt_are_not_ready() {
    let daemon = local_daemon();
    let (mut data, ids) = start(&daemon, "/bin/bash");
    let mut channel = bind(&daemon, &ids);
    data.input("echo unsent");
    assert_eq!(control(&mut channel, review("edited"))["error_code"], "shell_not_ready");
    data.input("\x15/bin/sh -c 'printf \"\\033]133;A\\007\\033]133;B\\007\"; touch active; sleep 20'\r");
    wait(|| (daemon.path.join("active").exists() && data.snapshot()["shell"]["ready"] == true).then_some(()));
    let refused = control(&mut channel, review("foreground"));
    assert_eq!(refused["ok"], false, "{refused}");
    assert_eq!(refused["error_code"], "shell_not_ready");
    assert!(refused["error"].as_str().unwrap().contains("foreground"));
    assert_eq!(data.snapshot()["control"]["agent"], false);
    assert!(!daemon.path.join("proof").exists());
    ok(data.rpc(json!({"op":"end"})));
}

/// Actual live descriptor count (not the process' fd table capacity) and threads.
fn resources(daemon: &Daemon) -> (usize, i32) {
    let pid = daemon.child.id() as i32;
    let mut files = vec![0u8; 2048 * size_of::<libc::proc_fdinfo>()];
    // SAFETY: proc_pidinfo writes at most files.len() bytes. We only use its return count.
    let bytes = unsafe {
        libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, files.as_mut_ptr().cast(), files.len() as i32)
    };
    assert!(bytes > 0 && (bytes as usize) < files.len());
    // SAFETY: proc_taskinfo contains only integer fields.
    let mut task: libc::proc_taskinfo = unsafe { std::mem::zeroed() };
    let size = size_of_val(&task) as i32;
    // SAFETY: the flavor matches the writable buffer and its size.
    assert_eq!(
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTASKINFO, 0, (&raw mut task).cast(), size) },
        size
    );
    (bytes as usize / size_of::<libc::proc_fdinfo>(), task.pti_threadnum)
}

#[test]
#[ignore = "qualification with 32 simultaneous PTYs and 1,000 authenticated fixture attachments"]
fn full_daemon_reattachment_does_not_leak_sessions_descriptors_or_threads() {
    let daemon = local_daemon();
    let mut observer = daemon.connect();
    let mut sessions = std::collections::VecDeque::new();
    let channels = |name: &str, start: Value| {
        let mut data = daemon.connect();
        let mut ids = ok(control(&mut data, start));
        ids["op"] = json!("bind");
        ids["name"] = json!(name);
        let mut channel = daemon.connect();
        let device = ok(control(&mut channel, ids.clone()))["tty_device"].clone();
        assert!(device.as_u64().unwrap() > 0);
        (data, channel, ids["instance"].clone(), device)
    };
    for index in 0..32 {
        let name = format!("job-{index}");
        let (mut data, channel, instance, device) = channels(
            &name,
            json!({"op":"create","name":name,
            "cwd":daemon.path,"shell":"/bin/bash","scrollback":50,"folder_history":false}),
        );
        wait(|| (data.snapshot()["shell"]["ready"] == true).then_some(()));
        data.input(&format!("echo $$ > {name}.before\r"));
        wait(|| {
            (daemon.path.join(format!("{name}.before")).exists() && data.snapshot()["shell"]["ready"] == true)
                .then_some(())
        });
        sessions.push_back((name, data, channel, instance, device));
    }
    let excess = observer.rpc(json!({"op":"create","name":"excess","shell":"/bin/sh"}));
    assert!(excess["error"].as_str().unwrap().contains("limit"));
    let baseline = resources(&daemon);
    for index in 0..1000 {
        let (name, data, mut channel, instance, device) = sessions.pop_front().unwrap();
        let ticket = ok(control(&mut channel, review(&format!("attempt-{index}"))));
        // Leave an unconsumed review at each detach. The daemon must notice
        // data EOF, close its partner, and revoke the lease before reattachment.
        drop(data);
        assert_eq!(channel.0.read(&mut [0]).unwrap(), 0);
        drop(channel);
        // A registry poll or retry here would hide early control EOF.
        let (mut fresh, mut current, current_instance, current_device) =
            channels(&name, json!({"op":"attach","name":name,"instance":instance}));
        assert_eq!((current_instance, current_device), (instance.clone(), device.clone()));
        assert_eq!(control(&mut current, decide(&ticket, "allow"))["ok"], false);
        assert_eq!(fresh.snapshot()["control"]["agent"], false);
        sessions.push_back((name, fresh, current, instance, device));
    }
    let settled = wait(|| {
        let count = resources(&daemon);
        (count.0 <= baseline.0 && count.1 <= baseline.1).then_some(count)
    });
    eprintln!("32 live workspaces, 1000 reattachments, (fds, threads) {baseline:?} -> {settled:?}");
    for (name, mut data, _control, _, _) in sessions {
        data.input(&format!("echo $$ > {name}.after\r"));
        let before = fs::read(daemon.path.join(format!("{name}.before"))).unwrap();
        assert!(!before.is_empty());
        wait(|| (fs::read(daemon.path.join(format!("{name}.after"))).ok()? == before).then_some(()));
        ok(data.rpc(json!({"op":"end"})));
    }
    assert_eq!(ok(observer.rpc(json!({"op":"list"}))), json!([]));
    assert!(!daemon.path.join("proof").exists());
}

fn pane_binding(record: &Value) -> Value {
    let mut values = record.clone();
    values.as_object_mut().unwrap().remove("pane").unwrap();
    values
}

#[test]
fn starter_binds_each_local_pane_separately_and_starts_without_a_decision() {
    let daemon = local_daemon();
    let mut data = daemon.connect();
    let opened = ok(control(&mut data, json!({"op":"create_starter","name":"local","starter":"five",
        "shell":"/bin/bash","cwd":daemon.path,"scrollback":50,"folder_history":false})));
    let records = opened["controls"].as_array().unwrap();
    assert_eq!(records.len(), 5);
    let mut channels = Vec::new();
    for pane in 1..=5 {
        let record = &records[pane as usize - 1];
        assert_eq!(record["pane"], pane);
        let channel = bind(&daemon, &pane_binding(record));
        wait(|| (data.pane_screen(pane)["shell"]["ready"] == true).then_some(()));
        assert_eq!(data.pane_screen(pane)["control"]["agent"], false);
        channels.push(channel);
    }
    let tickets: Vec<_> = channels.iter_mut().map(|channel| ok(control(channel, review("same")))).collect();
    assert!(!daemon.path.join("proof").exists());
    assert_eq!(control(&mut channels[4], decide(&tickets[0], "allow"))["ok"], false);
    for (index, (channel, ticket)) in channels.iter_mut().zip(&tickets).enumerate() {
        ok(control(channel, decide(ticket, if index == 2 { "allow" } else { "deny" })));
    }
    wait(|| (fs::read(daemon.path.join("proof")).ok()?.as_slice() == b"x").then_some(()));
    ok(data.rpc(json!({"op":"end"})));
    assert_eq!(fs::read(daemon.path.join("proof")).unwrap(), b"x");
}

#[test]
fn reviewed_stacks_keep_their_pane_bindings_and_require_a_compatible_attachment() {
    let daemon = local_daemon();
    let mut data = daemon.connect();
    let opened = ok(control(&mut data, json!({"op":"create_layout","name":"local","cwd":daemon.path,
        "shell":"/bin/bash","scrollback":50,"folder_history":false})));
    let first = pane_binding(&opened["controls"][0]);
    let added = data.add(1, "below");
    let second = pane_binding(&added["controls"][0]);
    assert_eq!(added["layout"]["tabs"][0]["row_weights"], json!([[1,1]]));
    let mut lower = bind(&daemon, &second);
    wait(|| (data.pane_screen(2)["shell"]["ready"] == true).then_some(()));
    let pending = ok(control(&mut lower, review("stacked")));
    drop(data);
    let mut probe = daemon.connect();
    wait(|| (ok(probe.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    let mut request = json!({"op":"attach_layout","name":"local","instance":first["instance"],
        "workspace_id":opened["workspace_id"]});
    let old = control(&mut daemon.connect(), request.clone());
    assert_eq!(old["ok"], false);
    assert!(old["error"].as_str().unwrap().contains("stacked panes"));
    assert_eq!(ok(probe.rpc(json!({"op":"list"})))[0]["attached"], false);
    request["supports_stacks"] = json!(true);
    let mut data = daemon.connect();
    let fresh = ok(control(&mut data, request));
    assert_eq!(fresh["layout"], added["layout"]);
    assert_eq!(fresh["controls"][0]["instance"], first["instance"]);
    assert_eq!(fresh["controls"][1]["instance"], second["instance"]);
    let mut upper = bind(&daemon, &pane_binding(&fresh["controls"][0]));
    let mut lower = bind(&daemon, &pane_binding(&fresh["controls"][1]));
    let receipt = json!({"op":"receipt","request_id":"stacked"});
    assert_eq!(control(&mut lower, decide(&pending, "allow"))["ok"], false);
    assert_eq!(ok(control(&mut upper, receipt.clone()))["state"], "unknown");
    assert_eq!(ok(control(&mut lower, receipt))["state"], "cancelled");
    ok(data.rpc(json!({"op":"end"})));
}

#[test]
fn reviews_and_receipts_stay_with_the_original_pane_when_a_sibling_closes() {
    let daemon = local_daemon();
    let mut data = daemon.connect();
    let opened = ok(control(&mut data, json!({"op":"create_layout","name":"local","cwd":daemon.path,
        "shell":"/bin/bash","scrollback":50,"folder_history":false})));
    let first = pane_binding(&opened["controls"][0]);
    let added = data.add(1, "split");
    let second = pane_binding(&added["controls"][0]);
    assert_ne!(first["instance"], second["instance"]);
    let mut left = bind(&daemon, &first);
    let mut right = bind(&daemon, &second);
    for id in 1..=2 {
        wait(|| (data.pane_screen(id)["shell"]["ready"] == true).then_some(()));
    }
    let a = ok(control(&mut left, review("same")));
    let mut write_y = review("same");
    write_y["command"] = json!("printf 'y' >> proof");
    let b = ok(control(&mut right, write_y));
    assert_ne!(a["ticket"], b["ticket"]);
    assert_eq!(control(&mut left, decide(&b, "allow"))["ok"], false);
    assert_eq!(control(&mut right, decide(&a, "allow"))["ok"], false);
    ok(control(&mut left, decide(&a, "deny")));
    assert_eq!(data.pane_screen(1)["control"]["agent"], false);
    assert_eq!(data.pane_screen(2)["control"]["agent"], true);
    let abandoned = ok(control(&mut left, review("cancel")));
    drop(data);
    let mut probe = daemon.connect();
    wait(|| (ok(probe.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    for channel in [&mut left, &mut right] { assert_eq!(channel.0.read(&mut [0]).unwrap(), 0); }
    assert_eq!(probe.rpc(json!({"op":"attach_layout","name":"local"}))["ok"], false);
    let group = opened["workspace_id"].as_str().unwrap();
    assert_eq!(probe.rpc(json!({"op":"attach_listed","name":"local","workspace_id":group}))["ok"], false);
    let wrong = control(&mut daemon.connect(), json!({"op":"attach_layout","name":"local",
        "instance":first["instance"],"workspace_id":"different"}));
    assert_eq!(wrong["ok"], false);
    let legacy = control(&mut daemon.connect(), json!({"op":"attach","name":"local","instance":first["instance"]}));
    assert_eq!(legacy["ok"], false);
    let mut data = daemon.connect();
    let fresh = ok(control(&mut data, json!({"op":"attach_layout","name":"local",
        "instance":first["instance"],"workspace_id":group})));
    assert_eq!(fresh["workspace_id"], group);
    assert_eq!(fresh["controls"][0]["instance"], first["instance"]);
    assert_eq!(fresh["controls"][1]["instance"], second["instance"]);
    assert_ne!(fresh["controls"][1]["attachment"], second["attachment"]);
    let mut left = bind(&daemon, &pane_binding(&fresh["controls"][0]));
    let mut right = bind(&daemon, &pane_binding(&fresh["controls"][1]));
    assert_eq!(control(&mut left, decide(&abandoned, "allow"))["ok"], false);
    assert_eq!(control(&mut right, decide(&b, "allow"))["ok"], false);
    let receipt = json!({"op":"receipt","request_id":"same"});
    assert_eq!(ok(control(&mut left, receipt.clone()))["state"], "denied");
    assert_eq!(ok(control(&mut right, receipt))["state"], "cancelled");
    let _ = ok(control(&mut left, review("closing")));
    let ticket = ok(control(&mut right, review("keep")));
    ok(data.rpc(json!({"op":"end_panes","panes":[1]})));
    assert_eq!(left.0.read(&mut [0]).unwrap(), 0);
    assert_eq!(ok(control(&mut right, decide(&ticket, "allow")))["state"], "dispatched");
    wait(|| (fs::read(daemon.path.join("proof")).ok()?.as_slice() == b"x").then_some(()));
    ok(control(&mut right, json!({"op":"reclaim"})));
    assert_eq!(data.pane_screen(2)["control"]["agent"], false);
    drop(data);
    let listed = wait(|| {
        let list = ok(probe.rpc(json!({"op":"list"})));
        assert_eq!(list[0]["workspace_id"], group);
        (list[0]["attached"] == false).then_some(list)
    });
    assert_eq!(listed[0]["approval_instance"], second["instance"]);
    let mut replacement = daemon.connect();
    let ids = ok(control(&mut replacement, json!({"op":"attach","name":"local","instance":second["instance"]})));
    let mut surviving = bind(&daemon, &ids);
    assert_eq!(ok(control(&mut surviving, json!({"op":"receipt","request_id":"keep"})))["state"], "dispatched");
    ok(replacement.rpc(json!({"op":"end"})));
    assert_eq!(fs::read(daemon.path.join("proof")).unwrap(), b"x");
}
