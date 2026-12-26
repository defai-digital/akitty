use akitty_core::request;
use base64::Engine;
use serde_json::{json, Value};
use std::time::{Duration, Instant};
fn call(value: Value) -> Value {
    let response = request(&serde_json::to_vec(&value).unwrap());
    assert_eq!(response["ok"], true, "{response}");
    response["data"].clone()
}
fn response(value: Value) -> Value {
    request(&serde_json::to_vec(&value).unwrap())
}
struct Terminal(u64);
impl Terminal {
    fn new(cols: usize, rows: usize) -> Self {
        Self(
            call(json!({"op":"create","cols":cols,"rows":rows,"headless":true}))["id"]
                .as_u64()
                .unwrap(),
        )
    }
    fn feed(&self, text: &str) {
        call(json!({"op":"feed","id":self.0,"text":text}));
    }
    fn snapshot(&self) -> Value {
        call(json!({"op":"snapshot","id":self.0,"compact":true}))
    }
}
impl Drop for Terminal {
    fn drop(&mut self) {
        call(json!({"op":"close","id":self.0}));
    }
}

// Real shell tests must not source the developer's login files or modify user
// history. A subprocess gives each test its own environment without changing
// the environment of other tests running in parallel.
fn shell_test_home() -> std::path::PathBuf {
    use std::os::unix::fs::DirBuilderExt;
    use std::sync::atomic::{AtomicUsize, Ordering};
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let nonce = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let serial = NEXT.fetch_add(1, Ordering::Relaxed);
    let home = std::env::temp_dir().join(format!("akitty-conformance-{}-{nonce}-{serial}", std::process::id()));
    std::fs::DirBuilder::new().mode(0o700).create(&home).unwrap();
    home
}

fn rerun_with_clean_shell_home() -> bool {
    let thread = std::thread::current();
    let name = thread.name().expect("named conformance test");
    const CHILD: &str = "AKITTY_CONFORMANCE_SHELL_CHILD";
    if std::env::var(CHILD).as_deref() == Ok(name) {
        return false;
    }
    let home = shell_test_home();
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture"])
        .env_clear()
        .env(CHILD, name)
        .env("HOME", &home)
        .env("ZDOTDIR", &home)
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("LANG", "en_US.UTF-8")
        .env("AKITTY_FOLDER_HISTORY", "1")
        .status();
    std::fs::remove_dir_all(&home).unwrap();
    assert!(status.unwrap().success(), "isolated shell test failed: {name}");
    true
}

#[test]
fn integrated_shell_conformance_ignores_caller_startup_files() {
    let home = shell_test_home();
    for file in [".bash_profile", ".zshenv"] {
        std::fs::write(home.join(file), "exit 77\n").unwrap();
    }
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "actual_bash_and_zsh_integration_tracks_cwd_exit_and_output", "--nocapture"])
        .env_remove("AKITTY_CONFORMANCE_SHELL_CHILD")
        .env("HOME", &home)
        .env("ZDOTDIR", &home)
        .status();
    std::fs::remove_dir_all(&home).unwrap();
    assert!(status.unwrap().success(), "caller startup files affected shell conformance");
}

#[test]
fn throughput_mode_is_process_wide_and_rejects_other_shapes() {
    let headless = call(json!({"op":"create","cols":20,"rows":3,"headless":true}))["id"].clone();
    for mode in ["ultra", "ultra", "standard"] {
        assert_eq!(call(json!({"op":"throughput","mode":mode})), json!({}));
        assert_eq!(response(json!({"op":"feed","id":headless,"text":"ok"}))["ok"], true);
    }
    for bad in [json!({"op":"throughput"}), json!({"op":"throughput","mode":"turbo"}),
                json!({"op":"throughput","mode":true}), json!({"op":"throughput","mode":"ultra","id":headless})] {
        assert_eq!(response(bad)["ok"], false);
    }
    call(json!({"op":"close","id":headless}));
}

#[test]
fn command_palette_is_bounded_deterministic_and_session_independent() {
    let all = call(json!({"op":"command_palette","query":""}));
    assert_eq!(all["version"], 1);
    assert_eq!(all["commands"].as_array().unwrap().len(), 34);
    assert_eq!(call(json!({"op":"command_palette","query":"move tab left"}))["commands"][0]["id"], "move-tab-left");
    assert_eq!(call(json!({"op":"command_palette","query":"split"})), call(json!({"op":"command_palette","query":"split"})));
    assert_eq!(call(json!({"op":"command_palette","query":"ｓｐｌｉｔ"}))["commands"][0]["id"], "split");
    assert_eq!(call(json!({"op":"command_palette","query":"nwtab"}))["commands"][0]["id"], "new-tab");
    assert_eq!(call(json!({"op":"command_palette","query":"side"}))["commands"][0]["id"], "split");
    let reorder = call(json!({"op":"command_palette","query":"reorder"}));
    assert_eq!(reorder["commands"].as_array().unwrap().iter().map(|command| command["id"].as_str().unwrap()).collect::<Vec<_>>(),
               ["move-tab-left", "move-tab-right"]);
    assert_eq!(call(json!({"op":"command_palette","query":"🚀unknown"}))["commands"], json!([]));
    assert_eq!(response(json!({"op":"command_palette","query":"x".repeat(513)}))["ok"], false);
    assert_eq!(response(json!({"op":"command_palette","query":"split","id":1}))["ok"], false);
}

#[test]
fn shell_directory_rejects_a_uri_over_the_documented_byte_limit() {
    let t = Terminal::new(20, 4);
    t.feed("\x1b]7;file://localhost/tmp/kept\x07");
    let prefix = "file://localhost/";
    let uri = format!("{prefix}{}", "x".repeat(4097 - prefix.len()));
    t.feed(&format!("\x1b]7;{uri}\x07"));
    let state = call(json!({"op":"shell_state","id":t.0}));
    assert_eq!(state["shell"]["cwd"], "/tmp/kept");
    assert_eq!(state["shell"]["rejected"], 1);
    assert_eq!(state["control"]["owner"], "human");
}

#[test]
fn program_status_is_additive_untrusted_and_never_creates_control_authority() {
    let t = Terminal::new(20, 4);
    let initial = t.snapshot();
    t.feed("\x1b]771;{\"mark\":\"busy\"}\x07");
    t.feed("\x1b]7501;state=blocked:kind=permission:app=agent:msg=QXBwcm92ZT8=\x1b\\");
    let delta =
        call(json!({"op":"snapshot", "id":t.0, "since":initial["revision"], "compact":true}));
    assert_eq!(delta["program_status"]["untrusted"], true);
    assert_eq!(delta["program_status"]["records"][0]["state"], "blocked");
    assert_eq!(delta["chrome"]["mark"], "busy");
    assert_eq!(delta["control"]["owner"], "human");
    assert_eq!(
        call(json!({"op":"control_audit", "id":t.0}))["events"],
        json!([])
    );
    t.feed("\x1b]7501;state=done\x07");
    assert_eq!(t.snapshot()["control"]["owner"], "human");
    assert_eq!(
        call(json!({"op":"command_history", "id":t.0}))["commands"],
        json!([])
    );
}

#[test]
fn schema_one_snapshots_keep_keyed_cells_unless_compact_is_requested() {
    let t = Terminal::new(20, 4);
    t.feed("\x1b[1;3;4:3;9;38;2;1;2;3;58;2;4;5;6mA\x1b[0m");
    let old = call(json!({"op":"snapshot","id":t.0}));
    let cell = &old["cells"][0];
    assert!(
        cell.is_object(),
        "schema 1 defaults to the published keyed cell shape"
    );
    assert_eq!(cell["text"], "A");
    assert_eq!(cell["fg"], json!([1, 2, 3]));
    assert_eq!(cell["ucolor"], json!([4, 5, 6]));
    assert_eq!(cell["ustyle"], 3);
    for flag in ["bold", "italic", "underline", "strike"] {
        assert_eq!(cell[flag], true);
    }
    assert_eq!(old["links"], json!([]));
    let compact = call(json!({"op":"snapshot","id":t.0,"compact":true}));
    assert!(compact["cells"][0].is_array());
    assert_eq!(compact["cells"][0][2], "A");
    assert_eq!(compact["cells"][0][3], 0x010203);
    t.feed("B");
    let delta = call(json!({"op":"snapshot","id":t.0,"since":compact["revision"],"compact":false}));
    assert_eq!(delta["partial"], true);
    assert!(delta["cells"][0].is_object());
}

#[test]
fn cursor_erase_and_truecolor() {
    let t = Terminal::new(20, 4);
    t.feed("abcdef\x1b[1;3H\x1b[K\x1b[38;2;1;2;3mZ");
    let s = t.snapshot();
    assert_eq!(s["lines"][0], "abZ                 ");
    // Cells are [row, col, text, fg, bg, attrs, ...] with 0xRRGGBB colours.
    assert_eq!(s["cells"][2][3], 0x010203);
    assert_eq!(s["cursor"]["col"], 3);
}
#[test]
fn alternate_screen_restores_main() {
    let t = Terminal::new(12, 3);
    t.feed("main\x1b[?1049halt");
    assert_eq!(t.snapshot()["alternate"], true);
    t.feed("\x1b[?1049l");
    let s = t.snapshot();
    assert_eq!(s["alternate"], false);
    assert!(s["lines"][0].as_str().unwrap().starts_with("main"));
}
#[test]
fn wide_and_combining_cells_keep_column_authority() {
    let t = Terminal::new(20, 3);
    t.feed("中e\u{301}😀");
    let s = t.snapshot();
    assert_eq!(s["cells"][0][5], 16, "wide");
    assert_eq!(s["cells"][1][2], "");
    assert_eq!(s["cells"][2][2], "e\u{301}");
    assert_eq!(s["cursor"]["col"], 5);
}
#[test]
fn scrolling_and_resize_preserve_content() {
    let t = Terminal::new(12, 3);
    t.feed("one\r\ntwo\r\nthree\r\nfour");
    assert!(t.snapshot()["history"].as_u64().unwrap() > 0);
    call(json!({"op":"scroll","id":t.0,"lines":2}));
    assert!(t.snapshot()["lines"][0]
        .as_str()
        .unwrap()
        .starts_with("one"));
    call(json!({"op":"resize","id":t.0,"cols":20,"rows":5}));
    assert_eq!(t.snapshot()["cols"], 20);
}
/// What the native client does with a partial snapshot: shift the held rows up by `shift`, then replace
/// the `dirty` rows. Mirrors `Snapshot.applying` in Bridge.swift.
fn merge(held: &mut Value, partial: &Value) {
    if partial.get("partial") != Some(&json!(true)) {
        *held = partial.clone();
        return;
    }
    let dirty: Vec<usize> = partial["dirty"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r.as_u64().unwrap() as usize)
        .collect();
    let shift = partial
        .get("shift")
        .map_or(0, |k| k.as_u64().unwrap() as usize);
    let rows = held["rows"].as_u64().unwrap() as usize;
    let cols = held["cols"].as_u64().unwrap() as usize;
    let mut lines: Vec<String> = held["lines"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l.as_str().unwrap().into())
        .collect();
    let mut cells: Vec<Value> = held["cells"].as_array().unwrap().clone();
    if shift > 0 {
        // Rows with no source stay blank until a dirty row covers them; every bottom row is dirty.
        lines.drain(..shift).for_each(drop);
        lines.resize(rows, " ".repeat(cols));
        cells.retain_mut(|cell| {
            let row = cell[0].as_u64().unwrap() as usize;
            if row < shift {
                return false;
            }
            cell[0] = json!(row - shift);
            true
        });
    }
    cells.retain(|cell| !dirty.contains(&(cell[0].as_u64().unwrap() as usize)));
    cells.extend(partial["cells"].as_array().unwrap().iter().cloned());
    for (slot, row) in dirty.iter().enumerate() {
        lines[*row] = partial["lines"][slot].as_str().unwrap().into();
    }
    cells.sort_by_key(|cell| (cell[0].as_u64().unwrap(), cell[1].as_u64().unwrap()));
    held["lines"] = json!(lines);
    held["cells"] = json!(cells);
    held["revision"] = partial["revision"].clone();
    held["cursor"] = partial["cursor"].clone();
}
#[test]
fn schema_one_scroll_snapshots_preserve_legacy_row_replacement_semantics() {
    for compact in [false, true] {
        let t = Terminal::new(16, 6);
        t.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
        let held = call(json!({"op":"snapshot","id":t.0,"compact":compact}));
        t.feed("\r\nseven");
        let delta = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":compact}));
        assert!(delta.get("shift").is_none(), "unnegotiated shifts corrupt older clients: {delta}");
        let full = call(json!({"op":"snapshot","id":t.0,"compact":compact}));
        assert_eq!(delta["lines"], full["lines"], "every row changed in the legacy coordinate system");
        assert_eq!(delta["cells"], full["cells"]);
    }
}
#[test]
fn scrolled_output_sends_a_shifted_partial_that_merges_to_the_full_screen() {
    let t = Terminal::new(16, 6);
    t.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
    let mut held = t.snapshot();
    // One newline past the bottom scrolls the screen by exactly one row.
    t.feed("\r\nseven");
    let partial = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true,"allow_shift":true}));
    assert_eq!(partial["partial"], true);
    assert_eq!(partial["shift"], 1);
    assert_eq!(partial["dirty"], json!([5]));
    assert_eq!(
        partial["lines"].as_array().unwrap().len(),
        1,
        "only the new bottom row is sent"
    );
    merge(&mut held, &partial);
    let full = t.snapshot();
    assert_eq!(held["lines"], full["lines"]);
    assert_eq!(held["cells"], full["cells"]);
    // Three more lines scroll by three: the three new rows are dirty and the rest is reused.
    held = full;
    t.feed("\r\neight\r\nnine\r\nten");
    let partial = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true,"allow_shift":true}));
    assert_eq!(partial["shift"], 3);
    assert_eq!(partial["dirty"], json!([3, 4, 5]));
    merge(&mut held, &partial);
    let full = t.snapshot();
    assert_eq!(held["lines"], full["lines"]);
    assert_eq!(held["cells"], full["cells"]);
}
#[test]
fn shifted_snapshots_require_opt_in_on_each_request() {
    let t = Terminal::new(16, 6);
    t.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
    let held = t.snapshot();
    t.feed("\r\nseven");
    let shifted = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"allow_shift":true}));
    assert_eq!(shifted["shift"], 1);
    let mut since = shifted["revision"].clone();
    for allow_shift in [Some(false), None] {
        t.feed("\r\neight");
        let mut request = json!({"op":"snapshot","id":t.0,"since":since});
        if let Some(value) = allow_shift { request["allow_shift"] = json!(value); }
        let legacy = call(request);
        assert!(legacy.get("shift").is_none(), "a prior opt-in cannot change later legacy responses");
        since = legacy["revision"].clone();
    }
}
#[test]
fn a_scrolled_back_viewport_partial_shifts_the_same_way() {
    let t = Terminal::new(12, 4);
    t.feed("a\r\nb\r\nc\r\nd\r\ne\r\nf");
    call(json!({"op":"scroll","id":t.0,"lines":2}));
    let mut held = t.snapshot();
    assert_eq!(held["offset"], 2);
    call(json!({"op":"scroll","id":t.0,"lines":-1}));
    let partial = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true,"allow_shift":true}));
    assert_eq!(partial["partial"], true);
    assert_eq!(partial["shift"], 1);
    assert_eq!(partial["dirty"], json!([3]));
    merge(&mut held, &partial);
    let full = t.snapshot();
    assert_eq!(held["lines"], full["lines"]);
    assert_eq!(held["cells"], full["cells"]);
}
#[test]
fn unrelated_output_gets_a_full_snapshot_without_a_shift() {
    let t = Terminal::new(16, 6);
    t.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
    let held = t.snapshot();
    t.feed("\x1b[2J\x1b[Hzzz");
    let delta = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true}));
    assert!(delta.get("shift").is_none(), "{delta}");
    assert!(
        delta.get("partial").is_none(),
        "every row changed: full snapshot"
    );
}
#[test]
fn typing_partials_stay_byte_identical_without_the_shift_key() {
    let t = Terminal::new(20, 5);
    t.feed("alpha\r\nbeta\r\ngamma\r\ndelta\r\nepsilon");
    let held = t.snapshot();
    t.feed("\x1b[1;1HZ");
    let reply = response(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true}));
    assert_eq!(reply["data"]["partial"], true);
    assert_eq!(reply["data"]["dirty"], json!([0]));
    let wire = serde_json::to_string(&reply).unwrap();
    assert!(!wire.contains("shift"), "{wire}");
}
#[test]
fn links_delta_partials_carry_only_new_link_targets() {
    let t = Terminal::new(20, 5);
    t.feed("\x1b]8;;https://a.test/\x07a\x1b]8;;\x07\r\n");
    let full = response(json!({"op":"snapshot","id":t.0,"compact":true,"links_delta":true}));
    assert_eq!(full["data"]["links"], json!(["https://a.test/"]));
    assert!(full["data"].get("links_base").is_none(), "a full snapshot carries the whole table");

    t.feed("\x1b]8;;https://b.test/\x07b\x1b]8;;\x07\r\n");
    let partial = response(json!({"op":"snapshot","id":t.0,"since":full["data"]["revision"],"compact":true,"links_delta":true}));
    assert_eq!(partial["data"]["partial"], true);
    assert_eq!(partial["data"]["links_base"], 1);
    assert_eq!(partial["data"]["links"], json!(["https://b.test/"]));

    // Without the flag a partial still carries the whole table and no base.
    t.feed("plain");
    let plain = response(json!({"op":"snapshot","id":t.0,"since":partial["data"]["revision"],"compact":true}));
    assert_eq!(plain["data"]["partial"], true);
    assert!(plain["data"].get("links_base").is_none());
    assert_eq!(plain["data"]["links"], json!(["https://a.test/", "https://b.test/"]));
}
#[test]
fn alternate_scroll_mode_is_published_in_full_and_partial_snapshots() {
    let t = Terminal::new(30, 4);
    t.feed("\x1b[?1049h\x1b[?1007l");
    let off = t.snapshot();
    assert_eq!(off["alternate"], true);
    assert_eq!(off["alternate_scroll"], false);
    t.feed("\x1b[?1007h");
    let on = call(json!({"op":"snapshot","id":t.0,"compact":true,"since":off["revision"]}));
    assert_eq!(on["alternate_scroll"], true);
}
#[test]
fn recent_text_is_bounded_and_does_not_consume_snapshot_events() {
    let t = Terminal::new(80, 8);
    for line in 0..240 { t.feed(&format!("line-{line} 中文\r\n")); }
    t.feed("\x07\x1b]52;c;aGVsbG8=\x07");
    let recent = call(json!({"op":"recent_text","id":t.0}));
    let text = recent["text"].as_str().unwrap();
    assert!(text.contains("line-239"));
    assert!(!text.contains("line-0 "));
    assert!(text.lines().count() <= 200 && text.len() <= 16384);
    assert_eq!(recent["untrusted"], true);
    let next = t.snapshot();
    assert_eq!(next["bell"], true);
    assert_eq!(next["clipboard"], json!(["hello"]));
}
#[test]
fn soft_wrapped_rows_are_reported_by_full_and_partial_snapshots() {
    let t = Terminal::new(10, 4);
    let text = "abcdefghijklmnopqrstuvwxy";
    assert_eq!(text.len(), 25);
    t.feed(text);
    let full = t.snapshot();
    assert_eq!(full["wrapped"], json!([0, 1]));
    t.feed("\x1b[4;1HZ");
    let partial = call(json!({"op":"snapshot","id":t.0,"since":full["revision"],"compact":true}));
    assert_eq!(partial["partial"], true);
    assert_eq!(partial["dirty"], json!([3]));
    assert_eq!(partial["wrapped"], json!([0, 1]));
    let hard = Terminal::new(10, 4);
    hard.feed("abc\r\ndef");
    assert!(hard.snapshot().get("wrapped").is_none());
}
#[test]
fn recent_text_joins_soft_wrapped_rows() {
    let t = Terminal::new(10, 4);
    let text = "abcdefghijklmnopqrstuvwxy";
    t.feed(text);
    let recent = call(json!({"op":"recent_text","id":t.0}));
    assert_eq!(recent["text"], json!(text));
    let wide = Terminal::new(10, 4);
    wide.feed("a中中中中中");
    assert_eq!(wide.snapshot()["wrapped"], json!([0]));
    let recent = call(json!({"op":"recent_text","id":wide.0}));
    assert_eq!(recent["text"], json!("a中中中中中"));
}
#[test]
fn restored_text_is_inert_searchable_and_precedes_fresh_output() {
    let text = "saved failure\n\x1b[?1000h\x1b]52;c;aGVsbG8=\x07\x1b]133;A\x07";
    let id = call(json!({"op":"create","cols":80,"rows":12,"headless":true,"restored_text":text}))["id"].as_u64().unwrap();
    let t = Terminal(id);
    t.feed("FRESH PROMPT");
    let snapshot = t.snapshot();
    let rendered = snapshot["lines"].as_array().unwrap().iter().map(|v|v.as_str().unwrap()).collect::<Vec<_>>().join("\n");
    assert!(rendered.find("saved failure").unwrap() < rendered.find("FRESH PROMPT").unwrap());
    assert!(rendered.contains("[End restored text - fresh session]"));
    assert_eq!(snapshot["mouse_mode"], false);
    assert_eq!(snapshot["bell"], false);
    assert_eq!(snapshot["clipboard"], json!([]));
    assert_ne!(snapshot["shell"]["ready"], true);
    assert_eq!(call(json!({"op":"find","id":t.0,"text":"saved failure"}))["found"], true);
    let selected = call(json!({"op":"select","id":t.0,"start_row":1,"start_col":0,"end_row":1,"end_col":12}));
    assert_eq!(selected["text"], "saved failure");
    assert_eq!(response(json!({"op":"create","cols":80,"rows":12,"headless":true,"restored_text":"x".repeat(16385)}))["ok"], false);
    assert_eq!(response(json!({"op":"create","cols":80,"rows":12,"headless":true,"restored_text":"\n".repeat(200)}))["ok"], false);
}
#[test]
fn restored_command_text_never_runs_in_the_fresh_shell() {
    let token = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let path = format!("/tmp/akitty-restored-{}-{token}", std::process::id());
    let id = call(json!({"op":"create","cols":80,"rows":12,"shell":"/bin/sh","cwd":"/tmp", "restored_text":format!("touch {path}\n")}))["id"].as_u64().unwrap();
    let t = Terminal(id);
    call(json!({"op":"input","id":t.0,"text":"printf '__FRESH%s__\\n' SHELL\n"}));
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        let snap = t.snapshot().to_string();
        if snap.contains("__FRESHSHELL__") { break; }
        assert!(Instant::now() < deadline, "fresh shell did not execute new input");
        std::thread::sleep(Duration::from_millis(10));
    }
    let replayed = std::path::Path::new(&path).exists();
    let _ = std::fs::remove_file(path);
    assert!(!replayed, "restored text was replayed to the PTY");
}
#[test]
fn clipboard_is_bounded_text_event_not_host_write() {
    let t = Terminal::new(20, 3);
    t.feed("\x1b]52;c;aGVsbG8=\x07");
    assert_eq!(t.snapshot()["clipboard"], json!(["hello"]));
    assert_eq!(t.snapshot()["clipboard"], json!([]));
}
#[test]
fn shell_state_reads_summaries_without_consuming_snapshot_events() {
    let t = Terminal::new(20, 3);
    t.feed("\x1b]7;file://host/tmp\x07\x07\x1b]52;c;aGVsbG8=\x07");
    let state = call(json!({"op":"shell_state","id":t.0}));
    assert_eq!(state["shell"]["untrusted"], true, "{state}");
    assert_eq!(state["control"]["owner"], "human", "{state}");
    let snapshot = t.snapshot();
    assert_eq!(snapshot["bell"], true, "{snapshot}");
    assert_eq!(snapshot["clipboard"], json!(["hello"]));
    assert_eq!(snapshot["shell"], state["shell"]);
    for field in ["title", "exited", "program_status", "control"] {
        assert_eq!(snapshot[field], state[field], "{field}: {state}");
    }
    assert_eq!(
        response(json!({"op":"shell_state","id":999_999}))["ok"],
        false
    );
}
#[test]
fn bell_is_reported_once_and_osc_terminators_do_not_ring() {
    let t = Terminal::new(20, 3);
    t.feed("\x1b]0;title\x07\x1b]52;c;aGVsbG8=\x07");
    assert_eq!(
        t.snapshot()["bell"],
        false,
        "BEL ending an OSC string is a terminator"
    );
    t.feed("\x07");
    assert_eq!(t.snapshot()["bell"], true);
    assert_eq!(t.snapshot()["bell"], false);
}
#[test]
fn malformed_sequences_and_unknown_osc_recover() {
    let t = Terminal::new(20, 3);
    t.feed("\x1b]999;unsupported\x07\x1b[0mok");
    assert!(t.snapshot()["lines"][0].as_str().unwrap().starts_with("ok"));
}
#[test]
fn stale_handles_and_invalid_dimensions_fail_closed() {
    let t = Terminal::new(10, 2);
    call(json!({"op":"close","id":t.0}));
    assert_eq!(
        request(&serde_json::to_vec(&json!({"op":"snapshot","id":t.0})).unwrap())["ok"],
        false
    );
    for (cols, rows) in [(0, 1), (1, 1), (513, 2), (512, 256)] {
        assert_eq!(
            request(
                &serde_json::to_vec(
                    &json!({"op":"create","cols":cols,"rows":rows,"headless":true})
                )
                .unwrap()
            )["ok"],
            false
        );
    }
}
#[test]
fn unchanged_generation_returns_no_frame() {
    let t = Terminal::new(10, 2);
    let s = t.snapshot();
    assert_eq!(
        call(json!({"op":"snapshot","id":t.0,"since":s["revision"]})),
        json!({"changed":false})
    );
}
#[test]
fn select_clear_drops_the_selection() {
    let t = Terminal::new(16, 6);
    t.feed("one\r\ntwo");
    let selected = call(json!({"op":"select","id":t.0,"start_row":0,"start_col":0,"end_row":0,"end_col":2}));
    assert_eq!(selected["text"], "one");
    let marked = |snapshot: &Value| {
        // Compact cells carry `selected` as attribute bit 8.
        snapshot["cells"].as_array().unwrap().iter().filter(|cell| cell[5].as_u64().unwrap() & 8 != 0).count()
    };
    let held = t.snapshot();
    assert_eq!(marked(&held), 3);
    assert_eq!(call(json!({"op":"select","id":t.0,"clear":true}))["text"], "");
    let cleared = call(json!({"op":"snapshot","id":t.0,"since":held["revision"],"compact":true}));
    assert_eq!(cleared["dirty"], json!([0]), "only the row that lost its marks is resent: {cleared}");
    assert_eq!(marked(&cleared), 0);
    // A second clear has nothing to drop and is not a revision.
    call(json!({"op":"select","id":t.0,"clear":true}));
    let idle = call(json!({"op":"snapshot","id":t.0,"since":cleared["revision"],"compact":true}));
    assert_eq!(idle, json!({"changed":false}));
    for mixed in [
        json!({"op":"select","id":t.0}),
        json!({"op":"select","id":t.0,"clear":true,"start_row":0}),
        json!({"op":"select","id":t.0,"start_row":0,"start_col":0,"end_row":0}),
        json!({"op":"select","id":t.0,"clear":false}),
    ] {
        assert_eq!(response(mixed.clone())["ok"], false, "{mixed}");
    }
}
#[test]
fn selection_and_find() {
    let t = Terminal::new(20, 3);
    t.feed("hello world");
    assert_eq!(
        call(json!({"op":"select","id":t.0,"start_row":0,"start_col":0,"end_row":0,"end_col":4}))
            ["text"],
        "hello"
    );
    assert_eq!(
        call(json!({"op":"find","id":t.0,"text":"world"}))["found"],
        true
    );
    assert_eq!(
        call(json!({"op":"find","id":t.0,"text":"absent"}))["found"],
        false
    );
}
#[test]
fn find_moves_between_literal_matches_and_highlights_the_current_one() {
    let t = Terminal::new(20, 4);
    t.feed("one two one\r\nnope\r\nwide 界 end");
    let latest = call(json!({"op":"find","id":t.0,"text":"one"}));
    assert_eq!(latest["col"], 8, "the latest hit is the rightmost one");
    assert_eq!(latest["end_col"], 11);
    assert_eq!(latest["wrapped"], false);
    let marked = |row: i64, col: i64| {
        t.snapshot()["cells"]
            .as_array()
            .unwrap()
            .iter()
            .find(|cell| cell[0] == row && cell[1] == col)
            .unwrap()[5]
            .as_u64()
            .unwrap()
    };
    let row = latest["row"].as_i64().unwrap();
    assert_eq!(
        marked(row, 8) & 192,
        192,
        "the current hit is the active highlight"
    );
    assert_eq!(
        marked(row, 0) & 192,
        64,
        "an earlier hit on the same row is highlighted, not active"
    );
    assert_eq!(
        marked(row, 4) & 64,
        0,
        "text that is not the query stays unmarked"
    );
    let previous = call(json!({"op":"find","id":t.0,"text":"one","direction":"previous"}));
    assert_eq!(previous["col"], 0);
    assert_eq!(previous["wrapped"], false);
    let wrapped = call(json!({"op":"find","id":t.0,"text":"one","direction":"previous"}));
    assert_eq!(wrapped["col"], 8);
    assert_eq!(wrapped["wrapped"], true);
    let next = call(json!({"op":"find","id":t.0,"text":"one","direction":"next"}));
    assert_eq!(next["col"], 0);
    assert_eq!(next["wrapped"], true);
    assert_eq!(
        call(json!({"op":"find","id":t.0,"text":"One"}))["found"],
        false,
        "matching stays case sensitive"
    );
    let wide = call(json!({"op":"find","id":t.0,"text":"界"}));
    assert_eq!(wide["found"], true);
    assert_eq!(
        wide["end_col"].as_u64().unwrap() - wide["col"].as_u64().unwrap(),
        2,
        "a wide hit covers both columns"
    );
    let wide_row = wide["row"].as_i64().unwrap();
    let wide_col = wide["col"].as_i64().unwrap();
    assert_eq!(marked(wide_row, wide_col) & 192, 192);
    assert_eq!(
        marked(wide_row, wide_col + 1) & 64,
        64,
        "the wide spacer is highlighted too"
    );
    t.feed("\r\n");
    for _ in 0..6 {
        t.feed("pad\r\n");
    }
    let buried = call(json!({"op":"find","id":t.0,"text":"needle-absent"}));
    assert_eq!(buried["found"], false);
    let brought = call(json!({"op":"find","id":t.0,"text":"wide"}));
    assert_eq!(brought["found"], true);
    let shown = brought["row"].as_i64().unwrap();
    assert!(
        (0..4).contains(&shown),
        "a hit in scrollback is scrolled into view"
    );
    assert_eq!(
        call(json!({"op":"find","id":t.0,"clear":true}))["found"],
        false
    );
    let cleared = t.snapshot();
    assert!(cleared["cells"]
        .as_array()
        .unwrap()
        .iter()
        .all(|cell| cell[5].as_u64().unwrap() & 64 == 0));
    assert_eq!(
        response(json!({"op":"find","id":t.0,"text":"one","direction":"sideways"}))["ok"],
        false
    );
    assert_eq!(
        response(json!({"op":"find","id":t.0,"text":""}))["ok"],
        false
    );
}
#[test]
fn find_active_mark_does_not_stick_to_scrolled_in_text() {
    let t = Terminal::new(20, 4);
    t.feed("one two one");
    assert_eq!(call(json!({"op":"find","id":t.0,"text":"one"}))["col"], 8);
    // The ring scrolls the match into history and puts other text on its old line.
    t.feed("\r\nzzzzzzzzzzzz\r\n\r\n\r\n");
    let scrolled = t.snapshot();
    let cells = scrolled["cells"].as_array().unwrap();
    assert!(
        cells
            .iter()
            .all(|cell| cell[5].as_u64().unwrap() & 128 == 0),
        "the active highlight must not stay on the line that scrolled in"
    );
    assert!(cells
        .iter()
        .filter(|cell| cell[2] == "z")
        .all(|cell| cell[5].as_u64().unwrap() & 64 == 0));
    let again = call(json!({"op":"find","id":t.0,"text":"one","direction":"next"}));
    assert_eq!(again["found"], true);
    assert!(
        (0..4).contains(&again["row"].as_i64().unwrap()),
        "next starts over and brings the match back"
    );
    let shown = t.snapshot();
    let active: Vec<_> = shown["cells"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|cell| cell[5].as_u64().unwrap() & 128 != 0)
        .map(|cell| cell[2].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        active,
        vec!["o".to_string(), "n".to_string(), "e".to_string()]
    );
}
#[test]
fn find_matches_lists_newest_hits_without_moving_the_viewport() {
    let t = Terminal::new(48, 4);
    t.feed("old MARKER-a\r\nmid MARKER-b and MARKER-b2\r\nnew MARKER-c tail");
    let before = t.snapshot();
    let listed = call(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":3}));
    let matches = listed["matches"].as_array().unwrap();
    assert_eq!(matches.len(), 3);
    assert_eq!(listed["capped"], true, "MARKER-a is older than the limit");
    assert!(matches[0]["snippet"].as_str().unwrap().contains("MARKER-c"));
    assert!(matches[1]["snippet"].as_str().unwrap().contains("MARKER-b2"), "the rightmost hit on a line is first");
    assert!(matches[2]["snippet"].as_str().unwrap().contains("MARKER-b "));
    assert!(matches.iter().all(|hit| hit["snippet"].as_str().unwrap().chars().count() <= 160));
    assert!(matches.iter().all(|hit| hit["generation"].as_u64().is_some()));
    assert!(listed["next_row_id"].is_null(), "a capped short screen has nowhere left to resume");
    assert_eq!(listed["lost"], false);
    let after = t.snapshot();
    assert_eq!(after["revision"], before["revision"]);
    assert_eq!(after["offset"], before["offset"]);
    assert!(after["cells"].as_array().unwrap().iter().all(|cell| cell[5].as_u64().unwrap() & 64 == 0));
    assert_eq!(call(json!({"op":"find_matches","id":t.0,"text":"marker"}))["matches"].as_array().unwrap().len(), 0);
    let wide = Terminal::new(20, 2);
    wide.feed("wide 界 end");
    let wide_hit = &call(json!({"op":"find_matches","id":wide.0,"text":"界"}))["matches"][0];
    assert_eq!(wide_hit["end_col"].as_u64().unwrap() - wide_hit["col"].as_u64().unwrap(), 2);
    let hit = &matches[0];
    let revealed = call(json!({
        "op":"find_reveal","id":t.0,"text":"MARKER",
        "row_id": hit["row_id"], "generation": hit["generation"],
        "col": hit["col"], "end_col": hit["end_col"]
    }));
    assert_eq!(revealed["found"], true);
    assert_eq!(revealed["expired"], false);
    assert_eq!(revealed["line"], hit["line"]);
    let shown = t.snapshot();
    let active: String = shown["cells"].as_array().unwrap().iter()
        .filter(|cell| cell[5].as_u64().unwrap() & 128 != 0)
        .map(|cell| cell[2].as_str().unwrap())
        .collect();
    assert_eq!(active, "MARKER");
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":0}))["ok"], false);
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":33}))["ok"], false);
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","max_lines":0}))["ok"], false);
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","max_lines":513}))["ok"], false);
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","extra":true}))["ok"], false);
    assert_eq!(response(json!({"op":"find_matches","id":t.0,"text":"MARKER","before_row_id":1}))["ok"], false);
    assert_eq!(response(json!({"op":"find_reveal","id":t.0,"text":"MARKER","row_id":1,"generation":1,"col":0,"end_col":6,"nope":1}))["ok"], false);
    assert_eq!(response(json!({"op":"find_reveal","id":t.0,"text":"MARKER","row_id":1,"col":0,"end_col":6}))["ok"], false);
}
#[test]
fn find_reveal_leaves_an_evicted_row_where_it_is() {
    let id = call(json!({"op":"create","cols":20,"rows":3,"headless":true,"scrollback":1}))["id"].as_u64().unwrap();
    let t = Terminal(id);
    t.feed("MARKER-gone\r\n");
    let listed = call(json!({"op":"find_matches","id":t.0,"text":"MARKER"}));
    let hit = &listed["matches"][0];
    for _ in 0..4 { t.feed("pad\r\n"); }
    let before = t.snapshot();
    assert!(before["cells"].as_array().unwrap().iter().all(|cell| cell[2] != "M" || cell[5].as_u64().unwrap() & 64 == 0));
    let revealed = call(json!({
        "op":"find_reveal","id":t.0,"text":"MARKER",
        "row_id": hit["row_id"], "generation": hit["generation"],
        "col": hit["col"], "end_col": hit["end_col"]
    }));
    assert_eq!(revealed["found"], false);
    assert_eq!(revealed["expired"], true);
    let after = t.snapshot();
    assert_eq!(after["revision"], before["revision"]);
    assert_eq!(after["offset"], before["offset"]);
    assert!(after["cells"].as_array().unwrap().iter().all(|cell| cell[5].as_u64().unwrap() & 64 == 0));
}
#[test]
fn find_reveal_scrolls_a_history_row_into_view() {
    let t = Terminal::new(20, 4);
    t.feed("MARKER-hist\r\n");
    let listed = call(json!({"op":"find_matches","id":t.0,"text":"MARKER"}));
    let hit = listed["matches"][0].clone();
    for _ in 0..6 {
        t.feed("pad\r\n");
    }
    let buried = t.snapshot();
    assert!(buried["history"].as_u64().unwrap() > 0);
    assert!(buried["lines"]
        .as_array()
        .unwrap()
        .iter()
        .all(|line| !line.as_str().unwrap().contains("MARKER")));
    let revealed = call(json!({
        "op":"find_reveal","id":t.0,"text":"MARKER",
        "row_id": hit["row_id"], "generation": hit["generation"],
        "col": hit["col"], "end_col": hit["end_col"]
    }));
    assert_eq!(revealed["found"], true);
    assert_eq!(revealed["expired"], false);
    let shown = t.snapshot();
    assert!(shown["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|line| line.as_str().unwrap().contains("MARKER")));
    let active: String = shown["cells"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|cell| cell[5].as_u64().unwrap() & 128 != 0)
        .map(|cell| cell[2].as_str().unwrap())
        .collect();
    assert_eq!(active, "MARKER");
}
#[test]
fn find_reveal_expires_when_reset_reprints_the_same_text() {
    let t = Terminal::new(20, 4);
    t.feed("MARKER\r\n");
    let listed = call(json!({"op":"find_matches","id":t.0,"text":"MARKER"}));
    let hit = listed["matches"][0].clone();
    t.feed("\x1bcMARKER\r\n");
    let before = t.snapshot();
    assert!(before["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|line| line.as_str().unwrap().contains("MARKER")));
    let revealed = call(json!({
        "op":"find_reveal","id":t.0,"text":"MARKER",
        "row_id": hit["row_id"], "generation": hit["generation"],
        "col": hit["col"], "end_col": hit["end_col"]
    }));
    assert_eq!(revealed["found"], false);
    assert_eq!(revealed["expired"], true);
    let after = t.snapshot();
    assert_eq!(after["revision"], before["revision"]);
    assert_eq!(after["offset"], before["offset"]);
    assert!(after["cells"]
        .as_array()
        .unwrap()
        .iter()
        .all(|cell| cell[5].as_u64().unwrap() & 64 == 0));
}
#[test]
fn find_matches_searches_only_the_active_screen() {
    let t = Terminal::new(20, 4);
    t.feed("MAIN-MARKER\r\n");
    t.feed("\x1b[?1049h");
    assert_eq!(
        call(json!({"op":"find_matches","id":t.0,"text":"MAIN-MARKER"}))["matches"]
            .as_array()
            .unwrap()
            .len(),
        0,
        "the hidden primary screen is not searched"
    );
    t.feed("ALT-MARKER\r\n");
    assert_eq!(
        call(json!({"op":"find_matches","id":t.0,"text":"ALT-MARKER"}))["matches"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        call(json!({"op":"find_matches","id":t.0,"text":"MAIN-MARKER"}))["matches"]
            .as_array()
            .unwrap()
            .len(),
        0
    );
    t.feed("\x1b[?1049l");
    assert_eq!(
        call(json!({"op":"find_matches","id":t.0,"text":"MAIN-MARKER"}))["matches"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        call(json!({"op":"find_matches","id":t.0,"text":"ALT-MARKER"}))["matches"]
            .as_array()
            .unwrap()
            .len(),
        0
    );
}
#[test]
fn find_matches_chunk_cursor_continues_above_the_slice() {
    let t = Terminal::new(24, 3);
    t.feed("TOP-MARKER\r\nmid\r\nBOT-MARKER\r\n");
    let first = call(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":1}));
    assert_eq!(first["matches"].as_array().unwrap().len(), 0, "the bottom row is blank");
    let mut cursor = (first["next_row_id"].as_u64().unwrap(), first["next_generation"].as_u64().unwrap());
    let second = call(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":1,"before_row_id":cursor.0,"before_generation":cursor.1}));
    assert!(second["matches"][0]["snippet"].as_str().unwrap().contains("BOT-MARKER"));
    cursor = (second["next_row_id"].as_u64().unwrap(), second["next_generation"].as_u64().unwrap());
    let mut saw_top = false;
    let mut seen = vec![second["matches"][0]["row_id"].as_u64().unwrap()];
    for _ in 0..8 {
        let page = call(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":1,"before_row_id":cursor.0,"before_generation":cursor.1}));
        for hit in page["matches"].as_array().unwrap() {
            let row_id = hit["row_id"].as_u64().unwrap();
            assert!(!seen.contains(&row_id), "a slice must not repeat a row");
            seen.push(row_id);
            if hit["snippet"].as_str().unwrap().contains("TOP-MARKER") { saw_top = true; }
        }
        match (page["next_row_id"].as_u64(), page["next_generation"].as_u64()) {
            (Some(row_id), Some(generation)) => {
                assert_ne!((row_id, generation), cursor, "the cursor moves toward the top");
                cursor = (row_id, generation);
            }
            _ => break,
        }
        if saw_top { break; }
    }
    assert!(saw_top, "the next slices must reach the older hit");
}
#[test]
fn find_matches_cursor_survives_a_scroll_between_slices() {
    let t = Terminal::new(24, 3);
    t.feed("TOP-MARKER\r\nMID-MARKER\r\nBOT-MARKER");
    let first = call(json!({"op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":1}));
    assert!(first["matches"][0]["snippet"].as_str().unwrap().contains("BOT-MARKER"));
    let seen = first["matches"][0]["row_id"].as_u64().unwrap();
    t.feed("\r\n");
    let second = call(json!({
        "op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":1,
        "before_row_id": first["next_row_id"], "before_generation": first["next_generation"]
    }));
    assert!(second["matches"][0]["snippet"].as_str().unwrap().contains("MID-MARKER"));
    assert_ne!(second["matches"][0]["row_id"].as_u64().unwrap(), seen);
    let third = call(json!({
        "op":"find_matches","id":t.0,"text":"MARKER","limit":8,"max_lines":8,
        "before_row_id": second["next_row_id"], "before_generation": second["next_generation"]
    }));
    assert!(third["matches"].as_array().unwrap().iter().any(|hit| hit["snippet"].as_str().unwrap().contains("TOP-MARKER")));
}
#[test]
fn find_reveal_keeps_the_active_mark_on_its_row_after_output_scrolls() {
    let t = Terminal::new(20, 3);
    t.feed("MARKER-a\r\nMARKER-b\r\nMARKER-c");
    let listed = call(json!({"op":"find_matches","id":t.0,"text":"MARKER"}));
    let hit = listed["matches"].as_array().unwrap().iter()
        .find(|hit| hit["snippet"].as_str().unwrap().contains("MARKER-b"))
        .unwrap()
        .clone();
    call(json!({
        "op":"find_reveal","id":t.0,"text":"MARKER",
        "row_id": hit["row_id"], "generation": hit["generation"],
        "col": hit["col"], "end_col": hit["end_col"]
    }));
    t.feed("\r\n");
    let shown = t.snapshot();
    let active_row = shown["cells"].as_array().unwrap().iter()
        .find(|cell| cell[5].as_u64().unwrap() & 128 != 0)
        .expect("the revealed row stays the active hit")[0].as_u64().unwrap() as usize;
    assert!(shown["lines"][active_row].as_str().unwrap().contains("MARKER-b"));
}
#[test]
fn actual_pty_roundtrip_resize_and_bounded_shutdown() {
    let id = call(json!({"op":"create","cols":40,"rows":8,"shell":"/bin/sh","cwd":"/tmp"}))["id"]
        .as_u64()
        .unwrap();
    let t = Terminal(id);
    call(
        json!({"op":"input","id":id,"text":"printf '\\101\\113\\111\\124\\124\\131\\137\\117\\113\\n'\r"}),
    );
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let s = t.snapshot();
        if s["lines"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v.as_str().unwrap().contains("AKITTY_OK"))
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "PTY did not produce expected command output: {s}"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    call(json!({"op":"resize","id":id,"cols":60,"rows":12}));
    call(
        json!({"op":"input","id":id,"text":"trap '' HUP; printf '\\122\\105\\101\\104\\131\\n'\r"}),
    );
    std::thread::sleep(Duration::from_millis(100));
    let start = Instant::now();
    call(json!({"op":"close","id":id}));
    assert!(start.elapsed() < Duration::from_secs(2));
}
#[test]
fn ffi_validates_buffers_and_schema() {
    use akitty_core::{akitty_abi_version, akitty_buffer_free_v1, akitty_request_v1};
    assert_eq!(akitty_abi_version(), 1);
    unsafe {
        let buffer = akitty_request_v1(std::ptr::null(), 0);
        let value: Value =
            serde_json::from_slice(std::slice::from_raw_parts(buffer.data, buffer.len)).unwrap();
        assert_eq!(value["ok"], false);
        akitty_buffer_free_v1(buffer);
        let input = br#"{"op":"version"}"#;
        let buffer = akitty_request_v1(input.as_ptr(), input.len());
        let value: Value =
            serde_json::from_slice(std::slice::from_raw_parts(buffer.data, buffer.len)).unwrap();
        assert_eq!(value["data"]["abi"], 1);
        akitty_buffer_free_v1(buffer);
    }
    assert_eq!(request(br#"{"op":"version","unknown":true}"#)["ok"], false);
    assert_eq!(request(&[0xff])["ok"], false);
}

#[test]
fn configured_scrollback_is_enforced_and_invalid_limit_rejected() {
    let id = call(json!({"op":"create","cols":10,"rows":2,"headless":true,"scrollback":3}))["id"]
        .as_u64()
        .unwrap();
    let t = Terminal(id);
    t.feed(&"line\r\n".repeat(30));
    assert!(t.snapshot()["history"].as_u64().unwrap() <= 3);
    assert_eq!(
        request(
            &serde_json::to_vec(
                &json!({"op":"create","cols":10,"rows":2,"headless":true,"scrollback":20001})
            )
            .unwrap()
        )["ok"],
        false
    );
}

#[test]
fn normal_shell_exit_preserves_success_status_for_native_pane_cleanup() {
    let id = call(json!({"op":"create","cols":30,"rows":3,"shell":"/bin/sh","cwd":"/tmp"}))["id"]
        .as_u64()
        .unwrap();
    let t = Terminal(id);
    call(json!({"op":"input","id":id,"text":"exit 0\r"}));
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let snapshot = t.snapshot();
        if snapshot["exited"] == true && snapshot["exit_code"] == 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "exit status not propagated: {snapshot}"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn bare_exit_after_failure_preserves_status_with_shell_integration() {
    if rerun_with_clean_shell_home() { return; }
    let directory = format!(
        "{}/../../macos/Sources/AkittyKit/Resources/shell-integration",
        env!("CARGO_MANIFEST_DIR")
    );
    for shell in ["/bin/bash", "/bin/zsh"] {
        let t = Terminal(call(json!({"op":"create","cols":40,"rows":8,"shell":shell,"cwd":"/tmp","shell_integration_dir":directory,"folder_history":false}))["id"].as_u64().unwrap());
        let deadline = Instant::now() + Duration::from_secs(10);
        while t.snapshot()["shell"]["ready"] != true {
            assert!(Instant::now() < deadline, "initial prompt missing in {shell}");
            std::thread::sleep(Duration::from_millis(10));
        }
        call(json!({"op":"input","id":t.0,"text":"false\rexit\r"}));
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let snapshot = t.snapshot();
            if snapshot["exited"] == true {
                assert_eq!(snapshot["exit_code"], 1, "{shell}: {snapshot}");
                assert!(snapshot["error"].is_null(), "{shell}: {snapshot}");
                break;
            }
            assert!(Instant::now() < deadline, "{shell} did not exit: {snapshot}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

#[test]
fn events_are_not_dropped_within_one_large_chunk() {
    let t = Terminal::new(20, 4);
    let titles: String = (0..200).map(|i| format!("\x1b]0;t{i:03}\x07")).collect();
    t.feed(&titles);
    assert_eq!(t.snapshot()["title"], "t199");
}
#[test]
fn rejected_input_does_not_move_the_viewport() {
    let t = Terminal::new(10, 3);
    t.feed(&"line\r\n".repeat(20));
    call(json!({"op":"scroll","id":t.0,"lines":5}));
    let before = t.snapshot();
    let response =
        request(&serde_json::to_vec(&json!({"op":"input","id":t.0,"text":"x"})).unwrap());
    assert_eq!(response["ok"], false);
    let after = t.snapshot();
    assert_eq!(before["offset"], after["offset"]);
    assert!(after["offset"].as_u64().unwrap() > 0);
}
#[test]
fn ax_code_style_kitty_graphics_frames_are_placed_and_readable() {
    use base64::Engine;
    let t = Terminal::new(40, 10);
    call(json!({"op":"cell_size","id":t.0,"width":8,"height":16}));
    t.feed("hi\x1b[3;5H");
    let (w, h) = (64usize, 32usize);
    let raw: Vec<u8> = (0..w * h * 3).map(|i| (i % 253) as u8).collect();
    let packed = base64::engine::general_purpose::STANDARD
        .encode(miniz_oxide::deflate::compress_to_vec_zlib(&raw, 1));
    for frame in 0..3 {
        let mut sequence = String::from("\x1b7\x1b[H");
        let chunks: Vec<&str> = packed
            .as_bytes()
            .chunks(4096)
            .map(|c| std::str::from_utf8(c).unwrap())
            .collect();
        for (index, chunk) in chunks.iter().enumerate() {
            let more = u8::from(index + 1 < chunks.len());
            let header = if index == 0 {
                format!("a=T,f=24,o=z,s={w},v={h},i=7,p=1,c=8,r=2,C=1,z=1,q=2,")
            } else {
                String::new()
            };
            sequence.push_str(&format!("\x1b_G{header}m={more};{chunk}\x1b\\"));
        }
        sequence.push_str("\x1b8");
        t.feed(&sequence);
        let s = t.snapshot();
        let images = s["images"].as_array().unwrap();
        assert_eq!(
            images.len(),
            1,
            "frame {frame}: placements must not accumulate"
        );
        assert_eq!(images[0]["id"], 7);
        assert_eq!(
            (images[0]["row"].as_i64(), images[0]["col"].as_i64()),
            (Some(0), Some(0))
        );
        assert_eq!(
            (
                images[0]["cols"].as_u64(),
                images[0]["rows"].as_u64(),
                images[0]["z"].as_i64()
            ),
            (Some(8), Some(2), Some(1))
        );
        assert_eq!(
            s["cursor"]["row"], 2,
            "ESC 8 and C=1 leave the cursor alone"
        );
        assert_eq!(s["cursor"]["col"], 4);
    }
    let mut out = vec![0u8; w * h * 4];
    let copied = unsafe { akitty_core::akitty_image_read_v1(t.0, 7, out.as_mut_ptr(), out.len()) };
    assert_eq!(copied, w * h * 4);
    assert_eq!(
        &out[..8],
        &[raw[0], raw[1], raw[2], 255, raw[3], raw[4], raw[5], 255]
    );
    // Too-small buffers, unknown images and unknown sessions copy nothing.
    assert_eq!(
        unsafe { akitty_core::akitty_image_read_v1(t.0, 7, out.as_mut_ptr(), 16) },
        0
    );
    assert_eq!(
        unsafe { akitty_core::akitty_image_read_v1(t.0, 99, out.as_mut_ptr(), out.len()) },
        0
    );
    assert_eq!(
        unsafe { akitty_core::akitty_image_read_v1(u64::MAX, 7, out.as_mut_ptr(), out.len()) },
        0
    );
    t.feed("\x1b_Ga=d,d=I,i=7,q=2\x1b\\");
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 0);
}
#[test]
fn fully_decorated_maximum_grid_stays_inside_the_response_cap() {
    let t = Terminal::new(512, 64);
    let uri =
        "https://example.com/a/fairly/long/path/to/make/the/link/table/entry/realistic?query=1";
    t.feed(&format!(
        "\x1b[4:3;58;2;1;2;3;9;1;3m\x1b]8;;{uri}\x07{}",
        "x".repeat(512 * 64)
    ));
    let request = serde_json::to_vec(&json!({"op":"snapshot","id":t.0,"compact":true})).unwrap();
    let buffer = unsafe { akitty_core::akitty_request_v1(request.as_ptr(), request.len()) };
    assert!(!buffer.data.is_null());
    let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
    unsafe { akitty_core::akitty_buffer_free_v1(buffer) };
    let response: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(
        response["ok"],
        true,
        "{}",
        String::from_utf8_lossy(&bytes[..bytes.len().min(200)])
    );
    assert!(bytes.len() < 8 * 1024 * 1024);
    // The ABI splices pre-serialized snapshot JSON into the envelope; it must match the value path exactly.
    assert_eq!(
        response,
        self::response(json!({"op":"snapshot","id":t.0,"compact":true}))
    );
    // Bold, italic, underline, strike and underline style 3 in attrs, then the underline colour and link index.
    assert_eq!(
        response["data"]["cells"][0],
        json!([
            0,
            0,
            "x",
            0xdae2ef,
            0x080a0d,
            1 | 2 | 4 | 32 | 3 << 8,
            0x010203,
            0
        ])
    );
    eprintln!("worst-case snapshot: {} bytes", bytes.len());
}
#[test]
fn graphics_without_c1_moves_cursor_below_the_image() {
    use base64::Engine;
    let t = Terminal::new(40, 10);
    call(json!({"op":"cell_size","id":t.0,"width":8,"height":16}));
    let pixel = base64::engine::general_purpose::STANDARD.encode([1u8, 2, 3]);
    t.feed(&format!(
        "ab\x1b_Ga=T,f=24,s=1,v=1,c=3,r=2,q=2;{pixel}\x1b\\"
    ));
    let s = t.snapshot();
    assert_eq!(
        (s["cursor"]["row"].as_i64(), s["cursor"]["col"].as_i64()),
        (Some(1), Some(5))
    );
    assert_eq!(s["images"][0]["col"], 2);
}

/// A 2x2 RGB frame (base64 of 12 zero bytes) placed without moving the cursor.
const PIXEL: &str = "AAAAAAAAAAAAAAAA";
fn frame(id: u32) -> String {
    format!("\x1b_Ga=T,f=24,s=2,v=2,i={id},q=2,C=1;{PIXEL}\x1b\\")
}

#[test]
fn images_follow_scrolls_and_leave_with_a_tiny_scrollback() {
    let id = call(json!({"op":"create","cols":12,"rows":3,"headless":true,"scrollback":2}))["id"]
        .as_u64()
        .unwrap();
    let t = Terminal(id);
    call(json!({"op":"cell_size","id":id,"width":8,"height":16}));
    t.feed("line\r\n");
    t.feed(&frame(1));
    t.feed("more\r\n");
    // The cursor is on the bottom row now; one more linefeed scrolls both
    // the text and the placement up into the two-line scrollback.
    t.feed("\r\n");
    call(json!({"op":"scroll","id":id,"lines":1}));
    let s = t.snapshot();
    let images = s["images"].as_array().unwrap();
    assert_eq!(
        images.len(),
        1,
        "the placement follows its text into scrollback"
    );
    assert_eq!(
        images[0]["row"], 1,
        "the image sits on the line it was printed on"
    );
    assert!(s["lines"][1].as_str().unwrap().starts_with("more"));
    // Once the text has left the scrollback the placement is gone for good.
    t.feed(&"tail\r\n".repeat(10));
    call(json!({"op":"scroll","id":id,"lines":5}));
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 0);
    assert_eq!(t.snapshot()["history"], 2);
}

#[test]
fn region_scrolls_move_only_the_placements_inside_the_region() {
    let t = Terminal::new(20, 10);
    call(json!({"op":"cell_size","id":t.0,"width":8,"height":16}));
    // Region lines [1, 5); the first image sits inside it (not on the border,
    // because content scrolled out of the region is discarded), the second outside.
    t.feed("\x1b[2;5r\x1b[3;1H");
    t.feed(&frame(1));
    t.feed("\x1b[9;1H");
    t.feed(&frame(2));
    t.feed("\x1b[5;1H\n");
    let s = t.snapshot();
    let row = |id: u64| {
        s["images"]
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["id"] == id)
            .unwrap()["row"]
            .as_i64()
            .unwrap()
    };
    assert_eq!((row(1), row(2)), (1, 8), "only the region placement moves");
    // Erasing the visible screen drops both; the text is gone with them.
    t.feed("\x1b[2J");
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 0);
}

#[test]
fn snapshot_reports_placement_rectangle_and_pixel_offsets() {
    use base64::Engine;
    let t = Terminal::new(40, 10);
    call(json!({"op":"cell_size","id":t.0,"width":8,"height":16}));
    let raw: Vec<u8> = (0..16 * 16 * 3).map(|i| (i % 251) as u8).collect();
    let packed = base64::engine::general_purpose::STANDARD.encode(raw);
    t.feed(&format!(
        "ab\x1b_Ga=T,f=24,s=16,v=16,i=9,x=4,y=6,w=8,h=4,X=3,Y=5,c=4,r=2,q=2,C=1;{packed}\x1b\\"
    ));
    let image = &t.snapshot()["images"][0];
    assert_eq!(image["sx"], 4);
    assert_eq!(image["sy"], 6);
    assert_eq!(image["sw"], 8);
    assert_eq!(image["sh"], 4);
    assert_eq!(image["ox"], 3);
    assert_eq!(image["oy"], 5);
    assert_eq!(image["cols"], 4);
    assert_eq!(image["rows"], 2);
    assert_eq!(image["row"], 0);
    assert_eq!(image["col"], 2);
}

#[test]
fn snapshots_report_every_visible_placement_without_the_old_64_cap() {
    let id = call(json!({"op":"create","cols":30,"rows":100,"headless":true}))["id"]
        .as_u64()
        .unwrap();
    let t = Terminal(id);
    call(json!({"op":"cell_size","id":id,"width":8,"height":16}));
    for row in 1..=80u32 {
        t.feed(&format!("\x1b[{row};1H"));
        t.feed(&frame(row));
    }
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 80);
    t.feed("\x1b[2J");
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 0);
}

#[test]
fn placeholder_fragments_above_the_cap_fail_closed() {
    let t = Terminal::new(512, 17);
    call(json!({"op":"cell_size","id":t.0,"width":8,"height":16}));
    // A 1x1 image in a 1x1 virtual placement: each isolated placeholder cell is
    // its own fragment, so 256 cells per row produce 256 visible fragments.
    t.feed("\x1b_Ga=t,f=24,s=1,v=1,i=5,q=2;AAAA\x1b\\\x1b_Ga=p,U=1,i=5,c=1,r=1,q=2\x1b\\");
    let line = format!("\x1b[38;2;0;0;5m{}", "\u{10EEEE} ".repeat(256));
    for row in 1..=16 {
        t.feed(&format!("\x1b[{row};1H{line}"));
    }
    // Exactly MAX_FRAGMENTS (4096) still serializes every visible image.
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 4096);
    // Unresolved placeholders do not produce fragments and must not exhaust the cap.
    t.feed("\x1b[17;1H\x1b[38;2;0;0;6m\u{10EEEE}");
    assert_eq!(t.snapshot()["images"].as_array().unwrap().len(), 4096);
    // One more row would truncate silently before the fix; the bound must fail closed.
    t.feed(&format!("\x1b[17;1H{line}"));
    let over = response(json!({"op":"snapshot","id":t.0,"compact":true}));
    let summary = format!("ok={} error={:?}", over["ok"], over["error"]);
    assert_eq!(over["ok"], false, "{summary}");
    assert!(
        over["error"]
            .as_str()
            .unwrap_or_default()
            .contains("fragment"),
        "{summary}"
    );
}

fn rgba(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn chrome(id: u64, document: Value) -> Value {
    let mut body = document;
    body["op"] = json!("chrome");
    body["id"] = json!(id);
    response(body)
}

#[test]
fn chrome_sequence_and_abi_replace_clear_and_expire_without_changing_title() {
    let t = Terminal::new(24, 4);
    // Push the default (unset) title, then set one, so a later pop is a real reset.
    t.feed("\x1b[22t\x1b]2;vim\x07");
    let seq = "\x1b]771;{\"status\":{\"text\":\"hel\\u0001lo\\n\",\"tone\":\"info\"},\"progress\":0.5}\x07OK";
    t.feed(&seq[..8]);
    t.feed(&seq[8..]);
    let snap = t.snapshot();
    assert_eq!(snap["title"], "vim");
    assert!(
        snap["lines"][0].as_str().unwrap().starts_with("OK"),
        "{}",
        snap["lines"][0]
    );
    assert!(!snap["lines"][0].as_str().unwrap().contains("771"));
    assert_eq!(snap["chrome"]["status"]["text"], "hello");
    assert_eq!(snap["chrome"]["status"]["tone"], "info");
    assert_eq!(snap["chrome"]["progress"], json!(0.5));
    // String terminator form, and a full replacement drops fields the new document omits.
    t.feed("\x1b]771;{\"mark\":\"busy\"}\x1b\\");
    let snap = t.snapshot();
    assert_eq!(snap["title"], "vim");
    assert!(snap["chrome"].get("status").is_none());
    assert!(snap["chrome"].get("progress").is_none());
    assert_eq!(snap["chrome"]["mark"], "busy");
    let pixel = rgba(&[9, 8, 7, 255]);
    let other = rgba(&[1, 2, 3, 255]);
    assert_eq!(
        chrome(
            t.0,
            json!({"sprite": {"w": 1, "h": 1, "frames": [pixel, other]}, "mark": 1, "status": {"text": &"x".repeat(140), "tone": "warn", "expires": 4_102_444_800_000u64}, "progress": "indeterminate"})
        )["ok"],
        true
    );
    let snap = t.snapshot();
    assert_eq!(snap["chrome"]["status"]["text"], json!("x".repeat(128)));
    assert_eq!(snap["chrome"]["status"]["tone"], "warn");
    assert_eq!(snap["chrome"]["mark"], 1);
    assert_eq!(snap["chrome"]["progress"], "indeterminate");
    assert_eq!(snap["chrome"]["sprite"]["w"], 1);
    assert_eq!(snap["chrome"]["sprite"]["frames"][0], json!(pixel));
    assert_eq!(snap["title"], "vim");
    // Already-past expiry removes the status and the progress, and keeps the mark.
    assert_eq!(
        chrome(
            t.0,
            json!({"status": {"text": "gone", "tone": "error", "expires": 0}, "progress": 1.0, "mark": "idle"})
        )["ok"],
        true
    );
    let snap = t.snapshot();
    assert!(snap["chrome"].get("status").is_none(), "{snap}");
    assert!(snap["chrome"].get("progress").is_none(), "{snap}");
    assert_eq!(snap["chrome"]["mark"], "idle");
    assert!(snap["chrome"].get("sprite").is_none());
    assert_eq!(chrome(t.0, json!({"clear": true}))["ok"], true);
    assert!(t.snapshot().get("chrome").is_none());
    t.feed("\x1b[23t");
    let snap = t.snapshot();
    assert_eq!(snap["title"], "Akitty");
    assert!(snap.get("chrome").is_none());
}

#[test]
fn chrome_rejects_sprite_limits_and_external_sources_without_replacing() {
    let t = Terminal::new(20, 3);
    assert_eq!(
        chrome(
            t.0,
            json!({"status": {"text": "kept", "tone": "info"}, "sprite": {"w": 1, "h": 1, "frames": [rgba(&[4, 5, 6, 7])]}})
        )["ok"],
        true
    );
    let too_wide = rgba(&[0u8; 33 * 4]);
    let five = vec![rgba(&[1, 1, 1, 1]); 5];
    for document in [
        json!({"sprite": {"w": 33, "h": 1, "frames": [too_wide]}}),
        json!({"sprite": {"w": 1, "h": 1, "frames": five}}),
        json!({"sprite": {"w": 0, "h": 1, "frames": [rgba(&[1, 1, 1, 1])]}}),
        json!({"sprite": {"w": 1, "h": 1, "frames": [rgba(&[1, 2, 3])]}}),
        json!({"sprite": {"w": 1, "h": 1, "path": "/tmp/akitty.png", "frames": [rgba(&[1, 1, 1, 1])]}}),
        json!({"sprite": {"w": 1, "h": 1, "url": "https://example.com/a.png"}}),
        json!({"sprite": {"w": 1, "h": 1, "shm": "kit", "source": "shm"}}),
        json!({"sprite": {"w": 1, "h": 1, "source": "file", "file": "local.png"}}),
        json!({"progress": 1.5}),
        json!({"mark": 4}),
        json!({"status": {"text": "nope", "tone": "fatal"}}),
        json!({"video": true}),
    ] {
        let reply = chrome(t.0, document);
        assert_eq!(reply["ok"], false, "{reply}");
    }
    // A rejected terminal sequence is consumed and does not replace the document or the title.
    t.feed("\x1b]2;shell\x07");
    t.feed("\x1b]771;{\"sprite\":{\"w\":1,\"h\":1,\"url\":\"https://example.com/x.png\"}}\x07NO");
    let snap = t.snapshot();
    assert_eq!(snap["title"], "shell");
    assert_eq!(snap["chrome"]["status"]["text"], "kept");
    assert_eq!(
        snap["chrome"]["sprite"]["frames"][0],
        json!(rgba(&[4, 5, 6, 7]))
    );
    assert!(
        snap["lines"][0].as_str().unwrap().starts_with("NO"),
        "{}",
        snap["lines"][0]
    );
}

#[test]
fn program_chrome_off_ignores_the_terminal_sequence_but_not_the_abi() {
    let t = Terminal::new(20, 3);
    call(json!({"op": "program_chrome", "id": t.0, "enabled": false}));
    t.feed("\x1b]771;{\"status\":{\"text\":\"from-program\",\"tone\":\"info\"}}\x07");
    assert!(t.snapshot().get("chrome").is_none());
    assert_eq!(
        chrome(
            t.0,
            json!({"status": {"text": "from-host", "tone": "error"}, "progress": 0})
        )["ok"],
        true
    );
    let snap = t.snapshot();
    assert_eq!(snap["chrome"]["status"]["text"], "from-host");
    assert_eq!(snap["chrome"]["progress"], json!(0.0));
    t.feed("\x1b]771;{\"clear\":true}\x07");
    assert_eq!(t.snapshot()["chrome"]["status"]["text"], "from-host");
    call(json!({"op": "program_chrome", "id": t.0, "enabled": true}));
    t.feed("\x1b]771;{\"status\":{\"text\":\"program-again\",\"tone\":\"warn\"}}\x07");
    assert_eq!(t.snapshot()["chrome"]["status"]["text"], "program-again");
}

#[test]
fn long_osc_52_sets_the_clipboard() {
    let t = Terminal::new(20, 3);
    let text = "A".repeat(50_000);
    let payload = base64::engine::general_purpose::STANDARD.encode(text.as_bytes());
    let wire = format!("\x1b]52;c;{payload}\x07");
    // 50_000 bytes is under the decoded clipboard cap. Base64 makes the wire longer than the OSC 771 body cap.
    assert_eq!(wire.len(), 66_676);
    t.feed(&wire);
    t.feed("\x1b]2;vim\x07OK");
    let snap = t.snapshot();
    assert_eq!(snap["clipboard"], json!([text]));
    assert_eq!(snap["title"], "vim");
    assert!(
        snap["lines"][0].as_str().unwrap().starts_with("OK"),
        "{}",
        snap["lines"][0]
    );
    assert!(!snap["lines"][0].as_str().unwrap().contains('A'));
}

#[test]
fn synchronized_output_expires_without_an_end_sequence_and_invalidates_cached_snapshot() {
    let t = Terminal::new(20, 4);
    t.feed("before\r\n\x1b[?2026hafter\x1b]2;recovered\x07");
    let first = t.snapshot();
    assert!(!first["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|line| line.as_str().unwrap().contains("after")));
    std::thread::sleep(Duration::from_millis(200));
    let next = call(json!({"op":"snapshot","id":t.0,"since":first["revision"],"compact":true}));
    assert_eq!(next["changed"], true);
    assert!(next["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|line| line.as_str().unwrap().contains("after")));
    assert_eq!(next["title"], "recovered");
    t.feed(" continues");
    assert!(t.snapshot()["lines"][1]
        .as_str()
        .unwrap()
        .starts_with("after continues"));
}

#[test]
fn synchronized_expiry_preserves_clipboard_bell_and_screen_transition() {
    let t = Terminal::new(20, 4);
    t.feed("main\x1b[?2026h\x1b[?1049halt\x07\x1b]52;c;aGVsbG8=\x07");
    assert_eq!(t.snapshot()["alternate"], false);
    std::thread::sleep(Duration::from_millis(200));
    let next = t.snapshot();
    assert_eq!(next["alternate"], true);
    assert!(next["lines"][0]
        .as_str()
        .unwrap()
        .trim_start()
        .starts_with("alt"));
    assert_eq!(next["bell"], true);
    assert_eq!(next["clipboard"], json!(["hello"]));
    assert_eq!(t.snapshot()["clipboard"], json!([]));
    t.feed("\x1b[?1049l");
    assert!(t.snapshot()["lines"][0]
        .as_str()
        .unwrap()
        .starts_with("main"));
}

#[test]
fn shell_notifications_survive_every_split_and_keep_output_separate() {
    let stream = "\x1b]7;file://localhost/tmp/a%20b\x07\x1b]133;A\x07prompt> \x1b]133;B\x07\x1b]772;ZWNobyBoaQ==\x07\x1b]133;C\x07\x1b[31mhi\x1b[0m\r\n\x1b]133;D;7\x1b\\\x1b]133;A\x07";
    for split in 0..=stream.len() {
        let t = Terminal::new(40, 4);
        t.feed(&stream[..split]);
        t.feed(&stream[split..]);
        let history = call(json!({"op":"command_history","id":t.0}));
        let command = &history["commands"][0];
        assert_eq!(command["command"], "echo hi", "split {split}");
        assert_eq!(command["exit_code"], 7);
        assert_eq!(command["cwd"], "/tmp/a b");
        assert_eq!(command["interrupted"], false);
        let output = call(json!({"op":"command_output","id":t.0,"command_id":1}));
        assert_eq!(
            base64::engine::general_purpose::STANDARD
                .decode(output["output_base64"].as_str().unwrap())
                .unwrap(),
            b"\x1b[31mhi\x1b[0m\r\n"
        );
        assert_eq!(t.snapshot()["shell"]["ready"], true);
    }
}

#[test]
fn shell_history_is_bounded_and_invalid_notifications_cannot_replace_cwd() {
    let t = Terminal::new(20, 3);
    t.feed("\x1b]7;file:///tmp\x07\x1b]7;file:///bad%00\x07");
    for _ in 0..70 {
        t.feed("\x1b]133;C\x07output\x1b]133;D;0\x07");
    }
    let h = call(json!({"op":"command_history","id":t.0}));
    assert_eq!(h["commands"].as_array().unwrap().len(), 64);
    assert_eq!(h["oldest_id"], 7);
    assert_eq!(t.snapshot()["shell"]["cwd"], "/tmp");
    assert_eq!(
        response(json!({"op":"command_output","id":t.0,"command_id":1}))["ok"],
        false
    );
}

#[test]
fn actual_bash_and_zsh_integration_tracks_cwd_exit_and_output() {
    if rerun_with_clean_shell_home() { return; }
    for shell in ["/bin/bash", "/bin/zsh"] {
        let directory = format!(
            "{}/../../macos/Sources/AkittyKit/Resources/shell-integration",
            env!("CARGO_MANIFEST_DIR")
        );
        let t = Terminal(call(json!({"op":"create","cols":100,"rows":20,"shell":shell,"cwd":"/tmp","shell_integration_dir":directory,"folder_history":false}))["id"].as_u64().unwrap());
        let deadline = Instant::now() + Duration::from_secs(10);
        while t.snapshot()["shell"]["ready"] != true {
            assert!(
                Instant::now() < deadline,
                "initial prompt missing in {shell}: {}",
                t.snapshot()
            );
            std::thread::sleep(Duration::from_millis(10));
        }
        call(json!({"op":"input","id":t.0,"text":"printf 'AKITTY-RESULT\\n'; (exit 7)\r"}));
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let h = call(json!({"op":"command_history","id":t.0}));
            if h["commands"]
                .as_array()
                .unwrap()
                .iter()
                .any(|c| c["exit_code"] == 7)
            {
                let cmd = h["commands"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|c| c["exit_code"] == 7)
                    .unwrap();
                let out = call(json!({"op":"command_output","id":t.0,"command_id":cmd["id"]}));
                let bytes = base64::engine::general_purpose::STANDARD
                    .decode(out["output_base64"].as_str().unwrap())
                    .unwrap();
                assert!(
                    String::from_utf8_lossy(&bytes).contains("AKITTY-RESULT"),
                    "{shell}: {out}"
                );
                assert_eq!(cmd["cwd"], "/private/tmp");
                break;
            }
            assert!(
                Instant::now() < deadline,
                "missing completion in {shell}: {h}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

#[test]
fn actual_shells_record_subshell_only_lines_once_with_output_and_status() {
    if rerun_with_clean_shell_home() { return; }
    for shell in ["/bin/bash", "/bin/zsh"] {
        let directory = format!(
            "{}/../../macos/Sources/AkittyKit/Resources/shell-integration",
            env!("CARGO_MANIFEST_DIR")
        );
        let t = Terminal(call(json!({"op":"create","cols":100,"rows":20,"shell":shell,"cwd":"/tmp","shell_integration_dir":directory,"folder_history":false}))["id"].as_u64().unwrap());
        let deadline = Instant::now() + Duration::from_secs(10);
        while t.snapshot()["shell"]["ready"] != true {
            assert!(
                Instant::now() < deadline,
                "initial prompt missing in {shell}: {}",
                t.snapshot()
            );
            std::thread::sleep(Duration::from_millis(10));
        }
        // macOS bash 3.2 has no PS0: the subshell itself reports the line, and the pipeline's shell restates it.
        call(
            json!({"op":"input","id":t.0,"text":"( printf 'PIPE-OUT\\n' ) | cat\r(cd / && printf 'SUB-OUT\\n'; exit 4)\r"}),
        );
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let h = call(json!({"op":"command_history","id":t.0}));
            let commands = h["commands"].as_array().unwrap();
            if let Some(sub) = commands.iter().find(|c| c["exit_code"] == 4) {
                assert_eq!(
                    sub["command"], "(cd / && printf 'SUB-OUT\\n'; exit 4)",
                    "{shell}: {h}"
                );
                let out = call(json!({"op":"command_output","id":t.0,"command_id":sub["id"]}));
                let bytes = base64::engine::general_purpose::STANDARD
                    .decode(out["output_base64"].as_str().unwrap())
                    .unwrap();
                assert!(
                    String::from_utf8_lossy(&bytes).contains("SUB-OUT"),
                    "{shell}: {out}"
                );
                let pipes: Vec<_> = commands
                    .iter()
                    .filter(|c| c["command"] == "( printf 'PIPE-OUT\\n' ) | cat")
                    .collect();
                assert_eq!(pipes.len(), 1, "{shell}: {h}");
                assert_eq!(pipes[0]["exit_code"], 0, "{shell}: {h}");
                assert_eq!(pipes[0]["interrupted"], false, "{shell}: {h}");
                break;
            }
            assert!(
                Instant::now() < deadline,
                "missing subshell record in {shell}: {h}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

#[test]
fn agent_control_requires_exact_host_approval_and_human_can_reclaim() {
    let t = Terminal::new(30, 4);
    t.feed("\x1b]7;file:///tmp\x07\x1b]133;A\x07");
    let lease = call(json!({"op":"control_acquire","id":t.0,"actor":"agent"}))["lease"].clone();
    assert_eq!(
        response(json!({"op":"input_bytes","id":t.0,"bytes":[65]}))["ok"],
        false
    );
    assert_eq!(
        response(
            json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":1,"command":"echo hi"})
        )["ok"],
        false
    );
    assert_eq!(
        response(
            json!({"op":"command_authorize","id":t.0,"lease":lease,"command":"echo hi","expected_cwd":"/elsewhere"})
        )["ok"],
        false
    );
    let authorization = call(json!({"op":"command_authorize","id":t.0,"lease":lease,"command":"echo hi","expected_cwd":"/tmp"}))["authorization"].clone();
    assert_eq!(
        response(
            json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":authorization,"command":"echo changed"})
        )["ok"],
        false
    );
    assert_eq!(
        response(
            json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":authorization,"command":"echo hi"})
        )["ok"],
        false
    );
    // An arbitrary program printing prompt/completion notifications cannot mint authority.
    t.feed("\x1b]133;D;0\x07\x1b]133;A\x07");
    assert_eq!(
        response(
            json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":authorization,"command":"echo hi"})
        )["ok"],
        false
    );
    call(json!({"op":"control_reclaim","id":t.0}));
    assert_eq!(
        response(
            json!({"op":"command_authorize","id":t.0,"lease":lease,"command":"echo hi","expected_cwd":"/tmp"})
        )["ok"],
        false
    );
    let audit = call(json!({"op":"control_audit","id":t.0}));
    assert!(audit["events"]
        .as_array()
        .unwrap()
        .iter()
        .any(|e| e["event"] == "human_reclaimed"));
    assert_eq!(t.snapshot()["control"]["agent"], false);
}

#[test]
fn folder_history_switch_reaches_the_integrated_shell() {
    if rerun_with_clean_shell_home() { return; }
    let directory = format!(
        "{}/../../macos/Sources/AkittyKit/Resources/shell-integration",
        env!("CARGO_MANIFEST_DIR")
    );
    // zsh disables folder history explicitly; bash preserves the fixture's inherited value.
    for (shell, setting, expected) in [("/bin/zsh", json!(false), "FOLDER-HISTORY=0"),
        ("/bin/bash", json!(null), "FOLDER-HISTORY=1")] {
        let t = Terminal(call(json!({"op":"create","cols":100,"rows":20,"shell":shell,"cwd":"/tmp","shell_integration_dir":directory,"folder_history":setting}))["id"].as_u64().unwrap());
        let deadline = Instant::now() + Duration::from_secs(10);
        while t.snapshot()["shell"]["ready"] != true {
            assert!(Instant::now() < deadline, "initial prompt missing: {}", t.snapshot());
            std::thread::sleep(Duration::from_millis(10));
        }
        call(json!({"op":"input","id":t.0,"text":" printf 'FOLDER-HISTORY=%s\\n' \"${AKITTY_FOLDER_HISTORY-unset}\"\r"}));
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let h = call(json!({"op":"command_history","id":t.0}));
            if let Some(cmd) = h["commands"].as_array().unwrap().iter().find(|c| c["exit_code"] == 0) {
                let out = call(json!({"op":"command_output","id":t.0,"command_id":cmd["id"]}));
                let bytes = base64::engine::general_purpose::STANDARD
                    .decode(out["output_base64"].as_str().unwrap())
                    .unwrap();
                assert!(String::from_utf8_lossy(&bytes).contains(expected), "{setting}: {out}");
                break;
            }
            assert!(Instant::now() < deadline, "missing completion: {h}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

#[test]
fn actual_agent_dispatch_is_once_only_and_retains_control_until_released() {
    if rerun_with_clean_shell_home() { return; }
    let directory = format!(
        "{}/../../macos/Sources/AkittyKit/Resources/shell-integration",
        env!("CARGO_MANIFEST_DIR")
    );
    let t = Terminal(call(json!({"op":"create","cols":100,"rows":20,"shell":"/bin/zsh","cwd":"/tmp","shell_integration_dir":directory,"folder_history":false}))["id"].as_u64().unwrap());
    let deadline = Instant::now() + Duration::from_secs(10);
    while t.snapshot()["shell"]["ready"] != true {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(10));
    }
    let lease =
        call(json!({"op":"control_acquire","id":t.0,"actor":"test-agent"}))["lease"].clone();
    let command = "printf 'AGENT-ONCE\\n'; (exit 9)";
    let grant = call(json!({"op":"command_authorize","id":t.0,"lease":lease,"command":command,"expected_cwd":"/private/tmp"}))["authorization"].clone();
    call(
        json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":grant,"command":command}),
    );
    assert_eq!(
        response(
            json!({"op":"command_execute","id":t.0,"lease":lease,"authorization":grant,"command":command})
        )["ok"],
        false
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let h = call(json!({"op":"command_history","id":t.0}));
        if h["commands"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["exit_code"] == 9)
        {
            break;
        }
        assert!(Instant::now() < deadline, "{h}");
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(t.snapshot()["control"]["agent"], true);
    assert_eq!(
        response(json!({"op":"input","id":t.0,"text":"echo BAD\r"}))["ok"],
        false
    );
    call(json!({"op":"control_release","id":t.0,"lease":lease}));
    call(json!({"op":"input","id":t.0,"text":"echo HUMAN\r"}));
}

#[test]
fn shell_metadata_overflow_is_rejected_without_leaking_into_grid() {
    let t = Terminal::new(20, 3);
    t.feed(&format!("\x1b]772;{}\x07SAFE", "x".repeat(70_000)));
    let snapshot = t.snapshot();
    assert_eq!(snapshot["shell"]["rejected"], 1);
    assert!(snapshot["lines"][0].as_str().unwrap().starts_with("SAFE"));
}

#[test]
fn host_theme_recolours_the_session_and_rejects_invalid_colours() {
    let t = Terminal::new(10, 2);
    t.feed("a");
    call(json!({"op": "theme", "id": t.0, "foreground": 0x102030, "background": 0xf0f0f0, "ansi": [0, 0xaa0000]}));
    let cell = &t.snapshot()["cells"][0];
    assert_eq!(cell[3], 0x102030);
    assert_eq!(cell[4], 0xf0f0f0);
    for bad in [
        json!({"op": "theme", "id": t.0, "background": 0x1000000}),
        json!({"op": "theme", "id": t.0, "ansi": vec![0; 17]}),
        json!({"op": "theme", "id": t.0, "palette": [1]}),
    ] {
        assert_eq!(response(bad)["ok"], false);
    }
    call(json!({"op": "theme", "id": t.0}));
    assert_eq!(t.snapshot()["cells"][0][4], 0x080a0d, "an empty theme restores the built-in colours");
}

#[test]
fn shell_state_reports_the_pty_device_that_children_inherit() {
    let headless = Terminal::new(10, 2);
    assert!(call(json!({"op":"shell_state","id":headless.0}))["tty_device"].is_null());
    let dir = std::env::temp_dir().join(format!("akitty-tty-{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let out = dir.join("tty");
    let id = call(json!({"op":"create","cols":40,"rows":8,"shell":"/bin/sh","cwd":"/tmp"}))["id"].as_u64().unwrap();
    let device = call(json!({"op":"shell_state","id":id}))["tty_device"].as_u64().expect("PTY session reports its device");
    // The shell's own controlling terminal is the device the host reports.
    let command = format!("stat -f %r \"$(tty)\" > '{}'\n", out.display());
    call(json!({"op":"input","id":id,"text":command}));
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut seen = String::new();
    while Instant::now() < deadline {
        seen = std::fs::read_to_string(&out).unwrap_or_default();
        if seen.ends_with('\n') { break; }
        std::thread::sleep(Duration::from_millis(20));
    }
    call(json!({"op":"close","id":id}));
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(seen.trim().parse::<u64>().ok(), Some(device), "child tty {seen:?}");
}
