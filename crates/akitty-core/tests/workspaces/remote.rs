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
        let event = json!({"hook_event_name":"PermissionRequest","tool_name":"Bash",
                           "tool_input":{"command":"pwd","description":"Read current location"}});
        let directory = daemon.path.display();
        let helper = HELPER.replace('\'', "'\\''");
        let command = format!(
            "printf '%s' '{event}' | AKITTY_WORKSPACE_DIR={directory} '{helper}' permission-hook codex >{directory}/answer.tmp && mv {directory}/answer.tmp {directory}/answer{tail}\r"
        );
        self.pane_call(1, json!({"op":"input","text":command}));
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
