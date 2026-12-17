use super::*;

impl Client {
    fn permission(&mut self, request: Value) -> Value {
        self.rpc(json!({"version":3, "permission":request}))
    }

    fn review(&mut self, daemon: &Daemon) -> (Client, Value) {
        let offer = ok(self.rpc(json!({"op":"prepare_permission_review", "pane":1})));
        let mut control = daemon.connect();
        let bind = json!({"op":"bind","name":"hooks","pane":1,"key":offer["key"]});
        let identity = ok(control.permission(bind.clone()));
        assert_eq!(identity["instance"], offer["instance"]);
        assert_eq!(identity["attachment"], offer["attachment"]);
        assert_eq!(daemon.connect().permission(bind)["ok"], false);
        (control, identity)
    }

    fn hook(&mut self, daemon: &Daemon, tail: &str) {
        self.launch_hook(daemon, 1, "", tail);
    }

    fn launch_hook(&mut self, daemon: &Daemon, pane: u32, launcher: &str, tail: &str) {
        let event = json!({"hook_event_name":"PermissionRequest","tool_name":"Bash",
                           "tool_input":{"command":"pwd","description":"Read current location"}});
        let directory = daemon.path.display();
        let helper = HELPER.replace('\'', "'\\''");
        let command = format!(
            "printf '%s' '{event}' | AKITTY_WORKSPACE_DIR={directory} {launcher} '{helper}' permission-hook codex >{directory}/answer.tmp && mv {directory}/answer.tmp {directory}/answer{tail}\r"
        );
        self.pane_call(pane, json!({"op":"input","text":command}));
    }
}

fn workspace(daemon: &Daemon) -> Client {
    let mut writer = daemon.connect();
    assert_eq!(ok(writer.rpc(json!({"op":"hello"})))["ssh_permission_protocol"], 3);
    ok(writer.rpc(json!({"op":"create_layout","name":"hooks","shell":"/bin/sh"})));
    writer
}

fn answer(daemon: &Daemon) -> String {
    let path = daemon.path.join("answer");
    let result = wait(|| fs::read_to_string(&path).ok());
    fs::remove_file(path).unwrap();
    result
}

#[test]
fn permission_is_one_time_and_stopping_one_review_does_not_end_the_shell() {
    let daemon = Daemon::start();
    let mut writer = workspace(&daemon);
    writer.hook(&daemon, "");
    assert_eq!(answer(&daemon), "");
    let (mut control, identity) = writer.review(&daemon);
    for (action, expected) in [("cancel", None), ("deny", Some("deny")), ("allow", Some("allow"))] {
        writer.hook(&daemon, "");
        let request = ok(control.permission(json!({"op":"next"})))["request"].clone();
        assert_eq!(request["review"]["command"], "pwd");
        let ticket = &request["ticket"];
        assert!(ticket.as_str().is_some_and(|s| s.len() == 64));
        assert_eq!(ok(control.permission(json!({"op":"check","ticket":ticket})))["current"], true);
        let decision = json!({"op":"decide","ticket":ticket,"allow":action == "allow"});
        if let Some(expected) = expected {
            assert_eq!(ok(control.permission(decision.clone()))["receipt"], format!("{expected}_sent"));
            let response: Value = serde_json::from_str(&answer(&daemon)).unwrap();
            assert_eq!(response["hookSpecificOutput"]["decision"]["behavior"], expected);
        } else {
            ok(control.permission(json!({"op":"cancel","ticket":ticket})));
            assert_eq!(answer(&daemon), "");
        }
        assert_eq!(control.permission(decision)["ok"], false);
    }
    writer.hook(&daemon, "");
    let request = ok(control.permission(json!({"op":"next"})))["request"].clone();
    let (mut replacement, next) = writer.review(&daemon);
    assert_ne!(next["attachment"], identity["attachment"]);
    assert_eq!(next["instance"], identity["instance"]);
    assert_eq!(answer(&daemon), "");
    assert_eq!(ok(replacement.permission(json!({"op":"receipt","ticket":request["ticket"]})))["receipt"], "cancelled");
    ok(writer.rpc(json!({"op":"end"})));
}

#[test]
fn detached_permission_hooks_follow_only_their_launching_pane() {
    let daemon = Daemon::start();
    let mut writer = workspace(&daemon);
    writer.add(1, "tab");
    let (mut control, _) = writer.review(&daemon);
    // The agent can start the helper directly or start a shell that runs it.
    // Only the first pane has opted in. A second session boundary is unrelated.
    for (pane, launcher) in [(2, "setsid -fw"), (1, "setsid -fw setsid -fw")] {
        writer.launch_hook(&daemon, pane, launcher, "");
        assert_eq!(answer(&daemon), "");
    }
    for (launcher, allow) in [("setsid -fw", false), ("setsid -fw sh -c '\"$@\"; :' hook", true)] {
        writer.launch_hook(&daemon, 1, launcher, "");
        let request = ok(control.permission(json!({"op":"next"})))["request"].clone();
        assert_eq!(request["review"]["command"], "pwd");
        let ticket = &request["ticket"];
        let receipt = ok(control.permission(json!({"op":"decide","ticket":ticket,"allow":allow})));
        let expected = if allow { "allow" } else { "deny" };
        assert_eq!(receipt["receipt"], format!("{expected}_sent"));
        let response: Value = serde_json::from_str(&answer(&daemon)).unwrap();
        assert_eq!(response["hookSpecificOutput"]["decision"]["behavior"], expected);
    }
    ok(writer.rpc(json!({"op":"end"})));
}

fn interrupted_hook(detach_leader: bool) {
    let daemon = Daemon::start();
    let mut writer = workspace(&daemon);
    let (mut control, _) = writer.review(&daemon);
    // The foreground launcher and the surviving hook publish separate
    // completion markers. Never infer delivery from the launcher's exit.
    fs::write(daemon.path.join("record"), r#"
        cd "$AKITTY_WORKSPACE_DIR" || exit 1
        "$@" >old.tmp && mv old.tmp old
    "#).unwrap();
    let (outer, inner) = if detach_leader { ("setsid -fw ", "") } else { ("", "setsid ") };
    let launcher = format!(
        "{outer}sh -c 'exec 3<&0; {inner}sh {0}/record \"$@\" <&3 & while [ ! -e {0}/finish ]; do sleep 0.02; done' hook",
        daemon.path.display()
    );
    writer.launch_hook(&daemon, 1, &launcher, "");
    let ticket = ok(control.permission(json!({"op":"next"})))["request"]["ticket"].clone();
    assert!(ticket.is_string());
    fs::write(daemon.path.join("finish"), b"").unwrap();
    assert_eq!(answer(&daemon), "");
    // Submit before a control operation or the periodic check cleans up the
    // previous request. A dead launcher cannot reserve the review slot.
    writer.hook(&daemon, "");
    assert_eq!(wait(|| fs::read_to_string(daemon.path.join("old")).ok()), "");
    assert!(!daemon.path.join("answer").exists(), "fresh hook was rejected");
    let next = ok(control.permission(json!({"op":"next"})))["request"]["ticket"].clone();
    assert!(next.is_string() && next != ticket);
    assert_eq!(ok(control.permission(json!({"op":"check","ticket":ticket})))["current"], false);
    assert_eq!(control.permission(json!({"op":"decide","ticket":ticket,"allow":true}))["ok"], false);
    assert_eq!(ok(control.permission(json!({"op":"receipt","ticket":ticket})))["receipt"], "cancelled");
    ok(control.permission(json!({"op":"cancel","ticket":next})));
    assert_eq!(answer(&daemon), "");
    ok(writer.rpc(json!({"op":"end"})));
}

#[test]
fn detached_permission_is_withdrawn_when_its_launcher_exits() {
    interrupted_hook(false);
}

#[test]
fn detached_permission_is_withdrawn_when_its_session_leader_exits() {
    interrupted_hook(true);
}

#[test]
fn an_exited_shell_cannot_deliver_a_pending_permission() {
    let daemon = Daemon::start();
    let mut writer = workspace(&daemon);
    let (mut control, _) = writer.review(&daemon);
    writer.hook(&daemon, " &");
    let ticket = ok(control.permission(json!({"op":"next"})))["request"]["ticket"].clone();
    assert!(ticket.is_string());
    writer.pane_call(1, json!({"op":"input","text":"exit\r"}));
    wait(|| (writer.pane_screen(1)["exited"] == true).then_some(()));
    assert_eq!(ok(control.permission(json!({"op":"check","ticket":ticket})))["current"], false);
    assert_eq!(control.permission(json!({"op":"decide","ticket":ticket,"allow":true}))["ok"], false);
    wait(|| (ok(control.permission(json!({"op":"receipt","ticket":ticket})))["receipt"] == "cancelled").then_some(()));
    ok(writer.rpc(json!({"op":"end"})));
}
