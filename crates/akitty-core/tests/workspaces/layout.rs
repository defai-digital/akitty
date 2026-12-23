use super::*;

impl Client {
    pub(super) fn pane_call(&mut self, pane: u32, mut request: Value) -> Value {
        request["id"] = json!(0);
        ok(self.rpc(json!({"op":"pane_call","pane":pane,"request":request})))
    }

    pub(super) fn pane_screen(&mut self, pane: u32) -> Value {
        self.pane_call(pane, json!({"op":"snapshot","compact":true}))
    }

    pub(super) fn add(&mut self, pane: u32, placement: &str) -> Value {
        ok(self.rpc(json!({"op":"add_pane","relative_to":pane,"placement":placement})))
    }

    fn watch(&mut self, daemon: &Daemon, pane: u32) -> Client {
        let offer = ok(self.rpc(json!({"op":"prepare_pane_updates","pane":pane})));
        let mut watcher = daemon.connect();
        ok(watcher.rpc(json!({"op":"subscribe_updates","name":"group","key":offer["key"]})));
        watcher
    }
}

fn layout(daemon: &Daemon) -> Client {
    let mut client = daemon.connect();
    assert_eq!(ok(client.rpc(json!({"op":"hello"})))["workspace_layouts"], true);
    let open = ok(client.rpc(json!({"op":"create_layout","name":"group","shell":"/bin/sh"})));
    assert_eq!(open["layout"], json!({"selected":1,"tabs":[{"panes":[1],"focused":1,"weights":[1]}]}));
    assert!(open.get("controls").is_none());
    client
}

fn reattach(daemon: &Daemon) -> (Client, Value) {
    let mut client = daemon.connect();
    wait(|| (ok(client.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    let state = ok(client.rpc(json!({"op":"attach_layout","name":"group"})));
    (client, state["layout"].clone())
}

#[test]
fn recent_text_belongs_only_to_the_attached_pane() {
    let daemon = Daemon::start();
    let mut writer = layout(&daemon);
    writer.add(1, "split");
    let mut other = daemon.connect();
    let read = json!({"op":"pane_call","pane":1,"request":{"op":"recent_text","id":0}});
    assert_eq!(other.rpc(read)["ok"], false);
    writer.pane_call(1, json!({"op":"input","text":"printf '\\n%s%s\\n' PHONE_ HISTORY\r"}));
    wait(|| {
        let response = writer.pane_call(1, json!({"op":"recent_text"}));
        response["text"].as_str()?.contains("PHONE_HISTORY").then_some(())
    });
    let sibling = writer.pane_call(2, json!({"op":"recent_text"}));
    assert!(!sibling["text"].as_str().unwrap().contains("PHONE_HISTORY"));
    assert_eq!(writer.rpc(json!({"op":"pane_call","pane":3,"request":{"op":"recent_text","id":0}}))["ok"], false);
}

#[test]
fn only_mac_layout_writers_retain_bounded_window_dimensions() {
    let daemon = Daemon::start();
    let mut client = daemon.connect();
    let reply = ok(client.rpc(json!({"op":"create_layout","name":"group","shell":"/bin/sh"})));
    assert_eq!(reply["supports_window_size"], cfg!(target_os = "macos"));
    let original = reply["layout"].clone();
    assert!(original.get("window_size").is_none());
    let mut saved = original.clone();
    for (width, height) in [(400, 250), (16_384, 16_384), (768, 542)] {
        saved["window_size"] = json!({"width":width,"height":height});
        let result = client.rpc(json!({"op":"save_layout","layout":saved}));
        assert_eq!(result["ok"], cfg!(target_os = "macos"));
    }
    for size in [
        json!({"width":399,"height":250}), json!({"width":400,"height":249}),
        json!({"width":16_385,"height":542}), json!({"width":768,"height":16_385}),
        json!({"width":768,"height":542,"x":0}), json!({"width":768}),
        json!({"width":768.5,"height":542}), json!({"width":768,"height":-1}),
    ] {
        let mut invalid = original.clone();
        invalid["window_size"] = size;
        assert_eq!(client.rpc(json!({"op":"save_layout","layout":invalid}))["ok"], false);
    }
    drop(client);
    let (mut client, restored) = reattach(&daemon);
    let expected = if cfg!(target_os = "macos") { &saved } else { &original };
    assert_eq!(&restored, expected);
    let added = client.add(1, "split");
    assert_eq!(added["layout"].get("window_size"), expected.get("window_size"));
    let removed = ok(client.rpc(json!({"op":"end_panes","panes":[2]})));
    assert_eq!(&removed["layout"], expected);
    // An older writer can still save the flat layout and clear the old size.
    ok(client.rpc(json!({"op":"save_layout","layout":original})));
    drop(client);
    let (mut client, restored) = reattach(&daemon);
    assert_eq!(restored, original);
    ok(client.rpc(json!({"op":"end"})));
}

#[test]
fn compact_binary_and_json_snapshots_share_the_same_workspace_connection() {
    let daemon = Daemon::start();
    for grouped in [false, true] {
        let mut data = if grouped { layout(&daemon) } else { daemon.create("legacy") };
        let mut frame = if grouped {
            data.add(1, "split");
            json!({"op":"pane_call", "pane":2})
        } else {
            json!({"op":"call"})
        };
        frame["request"] = json!({"op":"input", "id":0,
            "text":"printf '\\033[2J\\033[H\\033[32mFRAME\\033[0m\\n'; exit 0\r"});
        ok(data.rpc(frame.clone()));
        frame["request"] = json!({"op":"snapshot", "id":0, "compact":true});
        let plain = wait(|| {
            let screen = ok(data.rpc(frame.clone()));
            (screen["exited"] == true && line_with(&screen, "FRAME").is_some()).then_some(screen)
        });
        let count = plain["cells"].as_array().unwrap().len();
        assert!(count >= 5 && plain["cells_binary"].is_null());
        frame["request"]["cells"] = json!("binary");
        send_request(&mut data.0, frame.clone());
        let payload = read_payload(&mut data.0);
        let separator = payload.iter().position(|&byte| byte == 0).unwrap();
        let screen = ok(serde_json::from_slice(&payload[..separator]).unwrap());
        let block = &payload[separator + 1..];
        // Five ASCII cells at the origin, without optional colour or link fields.
        for (col, letter) in b"FRAME".iter().enumerate() {
            let record = &block[col * 17..][..17];
            assert_eq!(&record[..4], &0i32.to_le_bytes());
            assert_eq!(&record[4..6], &(col as u16).to_le_bytes());
            assert_eq!(&record[14..], &[0, 1, *letter]);
        }
        assert_eq!(screen["lines"], plain["lines"]);
        assert_eq!(screen["cells"], json!([]));
        assert_eq!(screen["cells_binary"], json!({"version":1, "count":count, "bytes":block.len()}));

        // The next frame must decode as ordinary JSON without inheriting the
        // previous request's cell encoding or consuming residual block bytes.
        frame["request"].as_object_mut().unwrap().remove("cells");
        assert_eq!(ok(data.rpc(frame))["cells"], plain["cells"]);
        if grouped {
            assert_eq!(data.pane_screen(1)["exited"], false);
        }
        ok(data.rpc(json!({"op":"end"})));
    }
}

#[test]
fn stacked_columns_require_an_aware_client_and_keep_each_original_shell() {
    let daemon = Daemon::start();
    let mut data = layout(&daemon);
    assert_eq!(ok(daemon.connect().rpc(json!({"op":"hello"})))["workspace_stacks"], true);
    data.add(1, "split");
    let first = data.add(1, "below");
    assert_eq!(first["layout"]["tabs"][0], json!({
        "panes":[1,3,2], "focused":3, "weights":[1,1], "row_weights":[[1,1],[1]]
    }));
    let mut layout = data.add(2, "below")["layout"].clone();
    assert_eq!(layout["tabs"][0]["panes"], json!([1,3,2,4]));
    layout["tabs"][0]["weights"] = json!([2,5]);
    layout["tabs"][0]["row_weights"] = json!([[5,2],[3,7]]);
    ok(data.rpc(json!({"op":"save_layout","layout":layout})));
    for rows in [json!([[1],[1]]), json!([[1,2,3],[]]), json!([[1,2],[1,0]]), json!([[1,1],[1,1],[1]])] {
        let mut invalid = layout.clone();
        invalid["tabs"][0]["row_weights"] = rows;
        assert_eq!(data.rpc(json!({"op":"save_layout","layout":invalid}))["ok"], false);
    }
    let mut pids = Vec::new();
    for id in 1..=4 {
        data.pane_call(id, json!({"op":"input","text":"printf '\\nPID=%s.\\n' \"$$\"\r"}));
        let pid = wait(|| shell_pid(&data.pane_screen(id), "PID="));
        assert!(!pids.contains(&pid));
        pids.push(pid);
    }
    drop(data);
    let mut picker = daemon.connect();
    let group = wait(|| {
        let list = ok(picker.rpc(json!({"op":"list"})));
        (list[0]["attached"] == false).then(|| list[0]["workspace_id"].clone())
    });
    let mut request = json!({"op":"attach_listed","name":"group","workspace_id":group});
    for unsupported in [json!({"op":"attach_layout","name":"group"}), request.clone()] {
        let error = picker.rpc(unsupported);
        assert_eq!(error["ok"], false);
        assert!(error["error"].as_str().unwrap().contains("stacked panes"));
        assert_eq!(ok(picker.rpc(json!({"op":"list"})))[0]["attached"], false);
    }
    request["supports_stacks"] = json!(true);
    assert_eq!(ok(picker.rpc(request))["layout"], layout);
    for id in 1..=4 {
        picker.pane_call(id, json!({"op":"input","text":"printf '\\nAFTER=%s.\\n' \"$$\"\r"}));
        let pid = wait(|| shell_pid(&picker.pane_screen(id), "AFTER="));
        assert_eq!(pid, pids[id as usize - 1]);
    }
    let flat = ok(picker.rpc(json!({"op":"end_panes","panes":[3,4]})));
    assert_eq!(flat["layout"], json!({"selected":2,"tabs":[{"panes":[1,2],"weights":[2,5],"focused":2}]}));
    drop(picker);
    let (mut older, saved) = reattach(&daemon);
    assert_eq!(saved, flat["layout"]);
    ok(older.rpc(json!({"op":"end"})));
}

#[test]
fn ending_a_whole_column_then_splitting_keeps_proportions_canonical() {
    let daemon = Daemon::start();
    let mut data = layout(&daemon);
    data.add(1, "split");
    data.add(2, "below");
    let mut saved = data.add(1, "below")["layout"].clone();
    saved["tabs"][0]["weights"] = json!([2,5]);
    saved["tabs"][0]["row_weights"] = json!([[5,2],[3,7]]);
    ok(data.rpc(json!({"op":"save_layout","layout":saved})));
    let single = ok(data.rpc(json!({"op":"end_panes","panes":[1,4]})));
    assert_eq!(single["layout"]["tabs"][0], json!({
        "panes":[2,3],"weights":[1],"row_weights":[[3,7]],"focused":2
    }));
    let split = data.add(2, "split");
    assert_eq!(split["layout"]["tabs"][0], json!({
        "panes":[2,3,5],"weights":[1,1],"row_weights":[[3,7],[1]],"focused":5
    }));
    ok(data.rpc(json!({"op":"end_panes","panes":[3]})));
    let mut flat = split["layout"].clone();
    flat["tabs"][0] = json!({"panes":[2,5],"focused":5,"weights":[4,9]});
    ok(data.rpc(json!({"op":"save_layout","layout":flat})));
    let last = ok(data.rpc(json!({"op":"end_panes","panes":[2]})));
    assert_eq!(last["layout"]["tabs"][0], json!({"panes":[5],"weights":[1],"focused":5}));
    ok(data.rpc(json!({"op":"end"})));
}

#[test]
fn starter_is_one_creation_and_retains_every_shell_after_a_lost_reply() {
    let daemon = Daemon::start();
    let mut data = daemon.connect();
    assert_eq!(ok(data.rpc(json!({"op":"hello"})))["workspace_starters"], true);
    let request = json!({"op":"create_starter", "name":"group", "starter":"five", "shell":"/bin/sh", "cwd":daemon.path});
    for invalid in [json!(null), json!("Three"), json!("six"), json!(5), json!({"three":null}), json!([])] {
        let mut bad = request.clone();
        bad["starter"] = invalid;
        assert_eq!(data.rpc(bad)["ok"], false);
    }
    let mut bad = request.clone();
    bad["command"] = json!("unexpected");
    assert_eq!(data.rpc(bad)["ok"], false);
    assert_eq!(ok(data.rpc(json!({"op":"list"}))), json!([]));

    // Lose the reply to a complete request. Only a fresh listing and attach
    // can establish what happened, never a second create.
    send_request(&mut data.0, request);
    drop(data);
    let mut picker = daemon.connect();
    let list = wait(|| {
        let list = ok(picker.rpc(json!({"op":"list"})));
        (list[0]["attached"] == false).then_some(list)
    });
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["pane_count"], 5);
    assert_eq!(picker.rpc(json!({"op":"attach","name":"group"}))["ok"], false);
    let opened = ok(picker.rpc(json!({"op":"attach_listed","name":"group","workspace_id":list[0]["workspace_id"]})));
    assert_eq!(opened["layout"], json!({"selected":1,"tabs":[
        {"panes":[1,2],"weights":[1,1],"focused":1},
        {"panes":[3,4],"weights":[1,1],"focused":3},
        {"panes":[5],"weights":[1],"focused":5}
    ]}));
    assert!(opened.get("controls").is_none());
    let mut ids = std::collections::BTreeSet::new();
    for pane in 1..=5 {
        picker.pane_call(pane, json!({"op":"input","text":"printf '\\nPID=%s.\\n' \"$$\"\r"}));
        let pid = wait(|| shell_pid(&picker.pane_screen(pane), "PID="));
        assert!(ids.insert(pid));
    }
    assert_eq!(picker.add(5, "split")["pane"], 6);
    ok(picker.rpc(json!({"op":"end"})));
}

#[test]
fn listed_identity_survives_pane_replacement_but_not_workspace_recreation() {
    let daemon = Daemon::start();
    let mut data = layout(&daemon);
    let mut picker = daemon.connect();
    let hello = ok(picker.rpc(json!({"op":"hello"})));
    assert_eq!(hello["workspace_ids"], true);
    assert_eq!(hello["pane_limit"], 8);
    assert_eq!(hello["pty_limit"], 32);
    let listing = ok(picker.rpc(json!({"op":"list"})));
    let id = &listing[0]["workspace_id"];
    assert_eq!(id.as_str().unwrap().len(), 64);
    assert!(listing[0]["idle_seconds"].is_u64());
    let request = json!({"op":"attach_listed","name":"group","workspace_id":id});
    data.add(1, "split");
    ok(data.rpc(json!({"op":"end_panes","panes":[1]})));
    drop(data);
    wait(|| (ok(picker.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    assert_eq!(picker.rpc(json!({"op":"attach_listed","name":"group"}))["ok"], false);
    assert_eq!(picker.rpc(json!({"op":"attach_listed","name":"group","workspace_id":id,"pane":2}))["ok"], false);
    let restored = ok(picker.rpc(request.clone()));
    assert_eq!(restored["workspace_id"], *id);
    assert_eq!(restored["layout"]["selected"], 2);
    ok(picker.rpc(json!({"op":"end"})));
    drop(layout(&daemon));
    let replacement = wait(|| {
        let list = ok(picker.rpc(json!({"op":"list"})));
        (list[0]["attached"] == false).then(|| list[0]["workspace_id"].clone())
    });
    assert_ne!(replacement, *id);
    let stale = picker.rpc(request);
    assert_eq!(stale["ok"], false);
    assert!(stale["error"].as_str().unwrap().contains("replaced"));
    assert_eq!(picker.rpc(json!({"op":"end"}))["ok"], false);
    let current = ok(picker.rpc(json!({"op":"attach_listed","name":"group","workspace_id":replacement})));
    assert_eq!(current["workspace_id"], replacement);
    ok(picker.rpc(json!({"op":"end"})));
}

#[test]
fn tabs_splits_sizes_pids_and_output_survive_detach_then_panes_end_individually() {
    let daemon = Daemon::start();
    let mut data = layout(&daemon);
    let split = data.add(1, "split");
    assert_eq!(split["layout"]["tabs"][0]["panes"], json!([1,2]));
    assert_eq!(split["pane"], 2);
    let tab = data.add(2, "tab");
    assert_eq!(tab["layout"]["tabs"][1]["panes"], json!([3]));
    let mut other = daemon.connect();
    assert_eq!(other.rpc(json!({"op":"attach_layout","name":"group"}))["ok"], false);
    assert_eq!(ok(other.rpc(json!({"op":"list"})))[0]["pane_count"], 3);
    let mut watchers = (1..=3).map(|id| data.watch(&daemon, id)).collect::<Vec<_>>();
    let mut pids = Vec::new();
    for id in 1..=3 {
        // macOS sh can restore the launch geometry during startup. Wait for
        // a real shell response before testing resize ordering and retention.
        data.pane_call(id, json!({"op":"input","text":format!("printf '\\nPID-{id}=%s.\\n' \"$$\"\r")}));
        let label = format!("PID-{id}=");
        let pid = wait(|| shell_pid(&data.pane_screen(id), &label));
        assert!(!pids.contains(&pid));
        pids.push(pid);

        data.pane_call(id, json!({"op":"resize","cols":60 + id,"rows":20 + id}));
        // Emit the label and value together so shell diagnostics cannot split them.
        data.pane_call(id, json!({"op":"input","text":"printf '\\nSIZE=%s\\n' \"$(stty size)\"\r"}));
        let expected = format!("{} {}", 20 + id, 60 + id);
        wait(|| (line_with(&data.pane_screen(id), "SIZE=")? == expected).then_some(()));
    }
    let expected = json!({"selected":2,"tabs":[
        {"panes":[3],"focused":3,"weights":[1]},
        {"panes":[1,2],"focused":2,"weights":[2,5]}
    ]});
    ok(data.rpc(json!({"op":"save_layout","layout":expected})));
    for watcher in &mut watchers {
        assert_eq!(ok(watcher.rpc(json!({"op":"wait_update"})))["changed"], true);
    }
    data.pane_call(3, json!({"op":"input","text":"printf '\\nresult=%d\\n' 42; exit 7\r"}));
    drop(data);
    for watcher in &mut watchers { assert_eq!(watcher.0.read(&mut [0]).unwrap(), 0); }
    assert_eq!(other.rpc(json!({"op":"attach","name":"group"}))["ok"], false);
    assert_eq!(other.rpc(json!({"op":"end"}))["ok"], false);
    let (mut data, saved) = reattach(&daemon);
    assert_eq!(saved, expected);
    wait(|| (data.pane_screen(3)["exit_code"] == 7).then_some(()));
    assert_eq!(line_with(&data.pane_screen(3), "result="), Some("42"));
    assert_eq!(ok(other.rpc(json!({"op":"list"})))[0]["exited"], false);
    for id in 1..=3 {
        let snapshot = data.pane_screen(id);
        assert_eq!(snapshot["cols"], 60 + id);
        assert_eq!(snapshot["rows"], 20 + id);
        assert_eq!(shell_pid(&snapshot, &format!("PID-{id}=")).unwrap(), pids[id as usize - 1]);
        assert!(line_with(&snapshot, &format!("PID-{}=", id % 3 + 1)).is_none());
    }
    let mut ended = data.watch(&daemon, 1);
    let mut kept = data.watch(&daemon, 2);
    let state = ok(data.rpc(json!({"op":"end_panes","panes":[1,3]})));
    assert_eq!(state["layout"]["selected"], 2);
    assert_eq!(state["layout"]["tabs"][0]["panes"], json!([2]));
    assert_eq!(ended.0.read(&mut [0]).unwrap(), 0);
    assert_eq!(data.rpc(json!({"op":"pane_call","pane":1,"request":{"op":"snapshot","id":0}}))["ok"], false);
    data.pane_call(2, json!({"op":"input","text":"printf '\\nalive=%s.\\n' \"$$\"\r"}));
    assert_eq!(ok(kept.rpc(json!({"op":"wait_update"})))["changed"], true);
    let pid = wait(|| shell_pid(&data.pane_screen(2), "alive="));
    assert_eq!(pid, pids[1]);
    assert_eq!(data.add(2, "tab")["pane"], 4);
    ok(data.rpc(json!({"op":"end"})));
    assert_eq!(kept.0.read(&mut [0]).unwrap(), 0);
    assert_eq!(ok(other.rpc(json!({"op":"list"}))), json!([]));
}

#[test]
fn immediate_shell_exit_keeps_the_first_and_last_output_through_reattach() {
    let daemon = Daemon::start();
    let script = daemon.path.join("immediate");
    // No input or startup handshake. Exercise a fast exit and a burst larger than
    // a reader slot. Disable wrapping so the first line stays on screen.
    for burst in ["", "printf '\\033[?7l%81920s\\r\\033[?7h' ''"] {
        fs::write(&script, format!("#!/bin/sh\nprintf 'FIRST=ready\\n'\n{burst}\nprintf 'LAST=done\\n'\nexit 7\n")).unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        let mut data = daemon.connect();
        ok(data.rpc(json!({"op":"create_layout","name":"group","shell":script,"cwd":daemon.path})));
        drop(data);
        let (mut data, _) = reattach(&daemon);
        let frame = wait(|| {
            let screen = data.pane_screen(1);
            (screen["exited"] == true).then_some(screen)
        });
        assert_eq!(frame["exit_code"], 7);
        assert_eq!(line_with(&frame, "FIRST="), Some("ready"));
        assert_eq!(line_with(&frame, "LAST="), Some("done"));
        assert_eq!(ok(data.rpc(json!({"op":"end"}))), json!({}));
    }
}

#[test]
fn end_drains_hangup_messages_only_for_selected_panes_and_keeps_natural_exit_output() {
    let daemon = Daemon::start();
    let script = daemon.path.join("on-close");
    // Write more than a short terminal message before marking the trap
    // complete. Killing a blocked writer must not count as a graceful exit.
    fs::write(&script, r#"#!/bin/sh
trap 'echo start >>"closed-$$"; printf "%32768s\n" goodbye && echo done >>"closed-$$"; exit 0' HUP
echo "ready=$$."
read -r value
echo "result=$value"
exit 7
"#).unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let mut data = daemon.connect();
    ok(data.rpc(json!({"op":"create_layout","name":"group","shell":script,"cwd":daemon.path})));
    for id in 1..4 { data.add(id, "split"); }
    let closed = (1..=4).map(|id| {
        let pid = wait(|| shell_pid(&data.pane_screen(id), "ready="));
        daemon.path.join(format!("closed-{pid}"))
    }).collect::<Vec<_>>();
    let response = ok(data.rpc(json!({"op":"end_panes","panes":[1,3]})));
    assert!(response.get("cleanup_warning").is_none(), "{response}");
    assert_eq!(response["layout"]["tabs"][0]["panes"], json!([2,4]));
    let check_trap = |index: usize| {
        let result = fs::read_to_string(&closed[index])
            .unwrap_or_else(|error| panic!("missing hangup record for pane {}: {error}", index + 1));
        assert_eq!(result, "start\ndone\n", "hangup handler for pane {}", index + 1);
    };
    check_trap(0);
    check_trap(2);
    assert!(!closed[1].exists() && !closed[3].exists());
    data.pane_call(2, json!({"op":"input","text":"still-here\r"}));
    wait(|| (data.pane_screen(2)["exit_code"] == 7).then_some(()));
    drop(data);
    let (mut data, _) = reattach(&daemon);
    assert_eq!(line_with(&data.pane_screen(2), "result="), Some("still-here"));
    assert_eq!(data.pane_screen(4)["exited"], false);
    assert_eq!(ok(data.rpc(json!({"op":"end"}))), json!({}));
    assert!(!closed[1].exists());
    check_trap(3);
}

#[test]
fn invalid_edits_keep_the_complete_layout_and_never_redirect_terminal_input() {
    let daemon = Daemon::start();
    let mut data = layout(&daemon);
    let initial = data.add(1, "split")["layout"].clone();
    for invalid in [
        json!({"selected":2,"tabs":[]}),
        json!({"selected":1,"tabs":[{"panes":[1],"focused":1,"weights":[1]}]}),
        json!({"selected":2,"tabs":[{"panes":[1,2,2],"focused":2,"weights":[1,2,3]}]}),
        json!({"selected":1,"tabs":[{"panes":[1,2],"focused":2,"weights":[1,2]}]}),
        json!({"selected":2,"tabs":[{"panes":[1,2],"focused":2,"weights":[1,0]}]}),
        json!({"selected":2,"tabs":[{"panes":[1,2],"focused":2,"weights":[1,1000001]}]}),
        json!({"selected":2,"tabs":[{"panes":[1,2],"focused":2,"weights":[1]}]}),
        json!({"selected":2,"tabs":[{"panes":[2,3],"focused":2,"weights":[1,2]}]}),
        json!({"selected":2,"tabs":[{"panes":[1,2],"focused":2,"weights":[1,2],"extra":0}]}),
    ] {
        assert_eq!(data.rpc(json!({"op":"save_layout","layout":invalid}))["ok"], false);
    }
    for invalid in [
        json!({"op":"add_pane","relative_to":42,"placement":"tab"}),
        json!({"op":"add_pane","relative_to":1,"placement":"window"}),
        json!({"op":"end_panes","panes":[1,2]}),
        json!({"op":"end_panes","panes":[1,1]}),
        json!({"op":"end_panes","panes":[1,99]}),
        json!({"op":"end_panes","panes":[]}),
        json!({"op":"end","pane":1}),
        json!({"op":"end","panes":[1]}),
        json!({"op":"call","request":{"id":2,"op":"input","text":"exit\r"}}),
        json!({"op":"pane_call","pane":3,"request":{"id":1,"op":"input","text":"exit\r"}}),
        json!({"op":"pane_call","pane":1,"request":{"id":1,"op":"control_acquire","actor":"client"}}),
        json!({"op":"prepare_updates"}),
    ] { assert_eq!(data.rpc(invalid.clone())["ok"], false, "{invalid}"); }
    drop(data);
    let (mut data, current) = reattach(&daemon);
    assert_eq!(initial, current);
    for id in 1..=2 { assert_eq!(data.pane_screen(id)["exited"], false); }
    ok(data.rpc(json!({"op":"end_panes","panes":[1]})));
    drop(data);
    let mut single = daemon.connect();
    wait(|| (ok(single.rpc(json!({"op":"list"})))[0]["attached"] == false).then_some(()));
    ok(single.rpc(json!({"op":"attach","name":"group"})));
    assert_eq!(single.snapshot()["exited"], false);
    assert_eq!(single.rpc(json!({"op":"add_pane","relative_to":2,"placement":"split"}))["ok"], false);
    ok(single.rpc(json!({"op":"end"})));
}

#[test]
fn failed_shell_launch_does_not_leave_a_hidden_pane_or_consume_a_slot() {
    let daemon = Daemon::start();
    let cwd = daemon.path.join("start");
    fs::create_dir(&cwd).unwrap();
    let mut data = daemon.connect();
    let initial = ok(data.rpc(json!({"op":"create_layout","name":"group","shell":"/bin/sh","cwd":cwd})));
    fs::rename(&cwd, daemon.path.join("moved")).unwrap();
    assert_eq!(data.rpc(json!({"op":"add_pane","relative_to":1,"placement":"tab"}))["ok"], false);
    drop(data);
    let (mut data, saved) = reattach(&daemon);
    assert_eq!(initial["layout"], saved);
    fs::create_dir(&cwd).unwrap();
    for _ in 1..8 { data.add(1, "tab"); }
    assert_eq!(data.rpc(json!({"op":"add_pane","relative_to":1,"placement":"split"}))["ok"], false);
    assert_eq!(ok(data.rpc(json!({"op":"list"})))[0]["pane_count"], 8);
    ok(data.rpc(json!({"op":"end"})));
}

fn limited_daemon(files: u32) -> Daemon {
    Daemon::launch(|home| {
        let mut command = Command::new("/bin/sh");
        command.env("HOME", home).args([
            "-c", "ulimit -n \"$1\" || exit 1; shift; exec \"$@\"", "_", &files.to_string(), HELPER,
        ]);
        command
    })
}

#[test]
fn wake_pipe_pressure_refuses_launch_before_shell_startup_and_releases_the_reservation() {
    let daemon = limited_daemon(14);
    let mut client = daemon.connect();
    let shell = daemon.path.join("fixture-shell");
    fs::write(&shell, "#!/bin/sh\n: >started\nexec /bin/sh\n").unwrap();
    fs::set_permissions(&shell, fs::Permissions::from_mode(0o700)).unwrap();
    let request = json!({"op":"create_layout","name":"group","shell":shell,"cwd":daemon.path});
    for _ in 0..3 {
        let refused = client.rpc(request.clone());
        assert_eq!(refused["ok"], false, "{refused}");
        assert!(refused["error"].as_str().unwrap().contains("wake pipe"), "{refused}");
        assert_eq!(ok(client.rpc(json!({"op":"list"}))), json!([]));
        assert!(!daemon.path.join("started").exists());
    }
}

#[test]
fn reduced_file_table_only_advertises_panes_that_can_start() {
    for files in [50, 51] {
        let daemon = limited_daemon(files);
        let mut data = layout(&daemon);
        let hello = ok(data.rpc(json!({"op":"hello"})));
        let count = hello["pty_limit"].as_u64().unwrap();
        // Some macOS kernels have a smaller usable table at 50 than at 51.
        if files == 50 && cfg!(target_os = "macos") {
            assert!((1..=2).contains(&count));
        } else {
            assert_eq!(count, 2);
        }
        let _first = data.watch(&daemon, 1);
        let second = data.rpc(json!({"op":"add_pane","relative_to":1,"placement":"split"}));
        if count == 1 {
            assert!(second["error"].as_str().unwrap().contains("limit"), "{second}");
        } else {
            assert_eq!(ok(second)["pane"], 2);
            let _watch = data.watch(&daemon, 2);
            data.pane_call(2, json!({"op":"input","text":"printf '\\nREADY=%s.\\n' \"$$\"\r"}));
            wait(|| shell_pid(&data.pane_screen(2), "READY="));
        }
        assert_eq!(ok(data.rpc(json!({"op":"list"})))[0]["pane_count"], count);
        assert_eq!(ok(data.rpc(json!({"op":"end"}))), json!({}));
    }
}

#[test]
fn final_account_slot_has_one_winner_across_workspace_writers() {
    let daemon = limited_daemon(96);
    let mut left = layout(&daemon);
    let mut right = daemon.connect();
    let duplicate = right.rpc(json!({"op":"attach_layout","name":"group"}));
    assert!(duplicate["error"].as_str().unwrap().contains("already attached"));
    ok(right.rpc(json!({"op":"create_layout","name":"right","shell":"/bin/sh"})));
    left.add(1, "split");
    right.add(1, "split");

    let start = std::sync::Barrier::new(2);
    let add = |writer: &mut Client| {
        start.wait();
        writer.rpc(json!({"op":"add_pane","relative_to":1,"placement":"tab"}))
    };
    let replies = std::thread::scope(|scope| {
        let first = scope.spawn(|| add(&mut left));
        let second = add(&mut right);
        [first.join().unwrap(), second]
    });
    assert_eq!(replies.iter().filter(|r| r["ok"] == true).count(), 1, "{replies:?}");
    let refused = replies.iter().find(|r| r["ok"] == false).unwrap();
    assert!(refused["error"].as_str().unwrap().contains("5 of 5"));
    let list = ok(left.rpc(json!({"op":"list"})));
    let mut sizes: Vec<_> = list.as_array().unwrap().iter().map(|row| row["pane_count"].as_u64().unwrap()).collect();
    sizes.sort_unstable();
    assert_eq!(sizes, [2, 3]);
    ok(left.rpc(json!({"op":"end"})));
    ok(right.rpc(json!({"op":"end"})));
}

#[test]
fn fd_limit_pane_capacity_is_explicit_and_returns_after_end() {
    let daemon = limited_daemon(96);
    let mut data = daemon.connect();
    let hello = ok(data.rpc(json!({"op":"hello"})));
    assert_eq!(hello["pty_limit"], 5);
    assert_eq!(hello["pane_limit"], 5);

    let opened = ok(data.rpc(json!({"op":"create_starter", "name":"group",
        "starter":"five", "shell":"/bin/sh", "cwd":daemon.path})));
    let initial = opened["layout"].clone();
    let watchers: Vec<_> = (1..=5).map(|id| data.watch(&daemon, id)).collect();
    assert_eq!(ok(data.rpc(json!({"op":"list"})))[0]["pane_count"], 5);
    data.pane_call(1, json!({"op":"input","text":"printf '\\nBEFORE=%s.\\n' \"$$\"\r"}));
    let pid = wait(|| shell_pid(&data.pane_screen(1), "BEFORE="));

    let assert_limit = |response: Value| {
        assert_eq!(response["ok"], false, "{response}");
        let error = response["error"].as_str().unwrap().to_ascii_lowercase();
        assert!(error.contains("pane") && error.contains("limit"), "{response}");
    };
    assert_limit(data.rpc(json!({"op":"add_pane","relative_to":1,"placement":"split"})));
    let mut other = daemon.connect();
    assert_limit(other.rpc(json!({"op":"create","name":"other","shell":"/bin/sh"})));
    drop(other);
    let listed = ok(data.rpc(json!({"op":"list"})));
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["pane_count"], 5);
    drop(watchers);
    drop(data);

    let (mut data, current) = reattach(&daemon);
    assert_eq!(current, initial);
    data.pane_call(1, json!({"op":"input","text":"printf '\\nAFTER=%s.\\n' \"$$\"\r"}));
    let after = wait(|| shell_pid(&data.pane_screen(1), "AFTER="));
    assert_eq!(after, pid);
    ok(data.rpc(json!({"op":"end"})));

    let mut fresh = daemon.connect();
    ok(fresh.rpc(json!({"op":"create","name":"other","shell":"/bin/sh"})));
    ok(fresh.rpc(json!({"op":"end"})));
}
