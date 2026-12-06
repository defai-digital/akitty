//! Random-input stability check through the C ABI: random VT input (CSI, SGR, OSC, DCS, Kitty graphics and
//! Unicode placeholders, wide, combining and emoji text, C0/C1 controls) interleaved with resize, scroll,
//! select, find, theme and snapshot requests. Any caught panic fails the run, and every partial snapshot is
//! applied to the held frame the way the Mac app applies it and compared with a full snapshot taken at the
//! same revision.
//!
//! `cargo test` runs a few seeds. For a long run:
//! `FUZZ_SEED=1 FUZZ_RUNS=600 cargo test -p akitty-core --test fuzz_oracle -- --ignored --nocapture`
//! (debug builds keep overflow checks and debug assertions on).
use akitty_core::{akitty_buffer_free_v1, akitty_request_v1};
use serde_json::{json, Value};

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 { self.0 ^= self.0 << 13; self.0 ^= self.0 >> 7; self.0 ^= self.0 << 17; self.0 }
    fn below(&mut self, n: usize) -> usize { (self.next() % n.max(1) as u64) as usize }
    fn chance(&mut self, percent: usize) -> bool { self.below(100) < percent }
    fn pick<'a>(&mut self, items: &[&'a str]) -> &'a str { items[self.below(items.len())] }
}
fn number(rng: &mut Rng) -> String {
    match rng.below(10) {
        0 => String::new(),
        1 => "0".into(),
        2 => format!("{}", rng.below(70000)),
        3 => format!("{}", u32::MAX as u64 + rng.below(10) as u64),
        4 => "99999999999999999999".into(),
        5 => format!("{}", 1 + rng.below(3)),
        _ => format!("{}", rng.below(300)),
    }
}
fn csi(rng: &mut Rng) -> String {
    let mut s = String::from("\x1b[");
    if rng.chance(30) { s.push_str(rng.pick(&["?", ">", "=", "<"])); }
    for i in 0..rng.below(6) {
        if i > 0 { s.push_str(if rng.chance(20) { ":" } else { ";" }); }
        s.push_str(&number(rng));
    }
    if rng.chance(10) { s.push_str(rng.pick(&[" ", "!", "\"", "$", "'", "*", "#"])); }
    s.push((b'@' + rng.below(63) as u8) as char);
    s
}
fn sgr(rng: &mut Rng) -> String {
    let opts = ["0", "1", "2", "3", "4", "4:3", "4:0", "4:5", "5", "7", "8", "9", "21", "22", "23", "24", "27", "29", "53",
        "38;5;200", "48;5;17", "38;2;10;20;30", "48;2;1;2;3", "58;2;9;9;9", "58:2::9:9:9", "38:2::1:2:3", "39", "49", "59", "90", "107"];
    let n = 1 + rng.below(4);
    format!("\x1b[{}m", (0..n).map(|_| rng.pick(&opts)).collect::<Vec<_>>().join(";"))
}
fn payload(rng: &mut Rng, max: usize) -> String {
    let len = rng.below(max);
    (0..len).map(|_| match rng.below(10) { 0 => '中', 1 => ';', 2 => '=', 3 => ':', 4 => '?', _ => (b'!' + rng.below(90) as u8) as char }).collect()
}
fn terminator(rng: &mut Rng) -> &'static str {
    match rng.below(10) { 0 => "", 1 => "\x18", 2 => "\x1b", 3 => "\u{9c}", 4..=6 => "\x07", _ => "\x1b\\" }
}
fn osc(rng: &mut Rng) -> String {
    let kind = rng.pick(&["0", "1", "2", "4", "7", "8", "9", "10", "11", "12", "22", "52", "104", "110", "111", "112", "133", "633", "777", "1337", "99", "3008", "771", "5522", ""]);
    let body = match kind {
        "4" => (0..1 + rng.below(4)).map(|_| format!("{};{}", rng.below(300), rng.pick(&["?", "rgb:ff/00/aa", "#123456", "bogus"]))).collect::<Vec<_>>().join(";"),
        "8" => format!("{};{}", rng.pick(&["", "id=x", "id=y:z"]), rng.pick(&["", "https://example.test/a", "file:///tmp/x", "javascript:x", "http://\u{1}"])),
        "52" => format!("{};{}", rng.pick(&["c", "p", "", "cpqs01234567x", "中"]), rng.pick(&["?", "aGVsbG8=", "!!", ""])),
        "133" => rng.pick(&["A", "B", "C", "D;0", "D;1", "P;k=i", "Z"]).to_string(),
        "10" | "11" | "12" => rng.pick(&["?", "rgb:1/2/3", "#abc", "nonsense"]).to_string(),
        _ => payload(rng, 60),
    };
    format!("\x1b]{kind};{body}{}", terminator(rng))
}
fn kitty(rng: &mut Rng) -> String {
    let keys = ["a", "f", "t", "s", "v", "i", "I", "p", "P", "Q", "H", "V", "x", "y", "w", "h", "c", "r", "z", "m", "q", "U", "o", "S", "O", "d", "X", "Y", "C", "N"];
    let mut parts = Vec::new();
    if rng.chance(70) {
        // A plausible small transmit/put.
        let (w, h) = (1 + rng.below(4), 1 + rng.below(4));
        parts.push(format!("a={}", rng.pick(&["T", "t", "p", "f", "a", "d", "q", "c"])));
        parts.push(format!("f={}", rng.pick(&["32", "24", "100"])));
        parts.push(format!("s={w}"));
        parts.push(format!("v={h}"));
        if rng.chance(70) { parts.push(format!("i={}", 1 + rng.below(6))); }
        if rng.chance(30) { parts.push(format!("p={}", 1 + rng.below(3))); }
        if rng.chance(20) { parts.push(format!("P={},Q={}", 1 + rng.below(6), rng.below(3))); }
        if rng.chance(20) { parts.push("U=1".into()); }
        if rng.chance(30) { parts.push(format!("m={}", rng.below(2))); }
        if rng.chance(20) { parts.push(format!("d={}", rng.pick(&["a", "A", "i", "I", "p", "c", "f", "z", "r", "n"]))); }
        if rng.chance(20) { parts.push(format!("r={},c={}", rng.below(5), rng.below(5))); }
        if rng.chance(20) { parts.push("o=z".into()); }
        let bytes = w * h * if parts.iter().any(|p| p == "f=24") { 3 } else { 4 };
        let raw: Vec<u8> = (0..bytes).map(|_| rng.below(256) as u8).collect();
        let data = if rng.chance(85) { base64(&raw) } else { payload(rng, 20) };
        format!("\x1b_G{};{}{}", parts.join(","), data, terminator(rng))
    } else {
        for _ in 0..rng.below(8) { parts.push(format!("{}={}", rng.pick(&keys), number(rng))); }
        format!("\x1b_G{};{}{}", parts.join(","), payload(rng, 40), terminator(rng))
    }
}
fn base64(bytes: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
        for i in 0..4 { if i <= chunk.len() { out.push(T[(n >> (18 - 6 * i) & 63) as usize] as char); } else { out.push('='); } }
    }
    out
}
fn text(rng: &mut Rng) -> String {
    match rng.below(12) {
        0 => "中文字".into(),
        1 => "e\u{301}a\u{308}\u{20dd}".into(),
        2 => "👩\u{200d}💻🇯🇵1\u{fe0f}\u{20e3}✌\u{1f3fd}".into(),
        3 => "\u{5d0}\u{5d1} عربي".into(),
        4 => "\u{200b}\u{feff}\u{fe0f}\u{e0100}".into(),
        5 => (0..rng.below(300)).map(|_| 'x').collect(),
        6 => "\u{85}\u{9b}31m\u{90}q".into(),
        7 => ["\r", "\n", "\t", "\x08", "\x07", "\x0e", "\x0f", "\x0b", "\x0c", "\x00", "\x7f"][rng.below(11)].into(),
        _ => payload(rng, 30),
    }
}
fn sequence(rng: &mut Rng) -> String {
    match rng.below(21) {
        0..=3 => csi(rng),
        4 | 5 => sgr(rng),
        6 | 7 => osc(rng),
        8 | 9 => kitty(rng),
        10 => format!("\x1bP{}{}", rng.pick(&["$qm", "$q r", "+q544e", "tmux;\x1b\x1b[31m", "1;2|x", "q#0;2;0;0;0"]), terminator(rng)),
        11 => format!("\x1b{}", rng.pick(&["7", "8", "c", "D", "E", "H", "M", "=", ">", "#8", "(0", "(B", ")0", "*0", "N", "O", "n", "o", "~", "}", "|", "%G", " F", "Z", "^x\x1b\\", "X\x07"])),
        12 => format!("\x1b[{}{}", rng.pick(&["?1049", "?1047", "?47", "?2026", "?7", "?6", "?69", "?25", "?1000", "?1006", "?2004", "?1004", "?2027", "4", "20", "?5", "?3"]), rng.pick(&["h", "l", "$p"])),
        13 => format!("\x1b[{};{}r", number(rng), number(rng)),
        14 => format!("\x1b[{};{}s", number(rng), number(rng)),
        15 => format!("\x1b[{}{}", number(rng), rng.pick(&["b", "@", "P", "X", "L", "M", "S", "T", "I", "Z", "J", "K", "?J", "?K", "g", "E", "F", "G", "d", "H"])),
        16 => placeholders(rng),
        _ => text(rng),
    }
}
/// Kitty Unicode placeholders: U+10EEEE cells whose foreground encodes an image id (and optionally the
/// row/column diacritics), placed for a small virtual image so the snapshot resolves fragments.
fn placeholders(rng: &mut Rng) -> String {
    let image = 1 + rng.below(4);
    let mut s = String::new();
    if rng.chance(50) {
        s.push_str(&format!("\x1b_Ga=T,U=1,f=24,s=1,v=1,i={image},c={},r={},q=2;AAAA\x1b\\", 1 + rng.below(8), 1 + rng.below(4)));
    }
    s.push_str(&format!("\x1b[38;2;0;0;{image}m"));
    if rng.chance(30) { s.push_str(&format!("\x1b[58;2;0;0;{}m", rng.below(3))); }
    let marks = ['\u{305}', '\u{30d}', '\u{30e}', '\u{310}', '\u{312}'];
    let many = rng.chance(10);
    for _ in 0..1 + rng.below(if many { 600 } else { 12 }) {
        s.push('\u{10EEEE}');
        for _ in 0..rng.below(3) { let mark = rng.below(marks.len()); s.push(marks[mark]); }
        if rng.chance(20) { s.push(' '); }
    }
    s.push_str("\x1b[39;59m");
    s
}
fn chunk(rng: &mut Rng) -> String {
    (0..1 + rng.below(40)).map(|_| sequence(rng)).collect()
}


fn send(log: &mut Vec<Value>, value: Value) -> Value {
    log.push(value.clone());
    let body = serde_json::to_vec(&value).unwrap();
    // SAFETY: a live slice, and the buffer is freed once with its own pointer and length.
    let raw = unsafe {
        let buffer = akitty_request_v1(body.as_ptr(), body.len());
        let bytes = std::slice::from_raw_parts(buffer.data, buffer.len).to_vec();
        akitty_buffer_free_v1(buffer);
        bytes
    };
    let response: Value = match raw.iter().position(|byte| *byte == 0) {
        Some(nul) => {
            let head: Value = serde_json::from_slice(&raw[..nul]).expect("binary head is JSON");
            let meta = &head["data"]["cells_binary"];
            assert_eq!(meta["bytes"].as_u64().unwrap() as usize, raw.len() - nul - 1, "binary block length");
            let count = meta["count"].as_u64().unwrap() as usize;
            assert!(count == 0 || (raw.len() - nul - 1) % count == 0 || meta["stride"].is_null(), "block {meta}");
            head
        }
        None => serde_json::from_slice(&raw).expect("reply is JSON"),
    };
    {
        let mut stats = STATS.lock().unwrap();
        let op = value["op"].as_str().unwrap_or("?").to_string();
        let key = if response["ok"] == true { op } else { format!("{op} ERR {}", response["error"].as_str().unwrap_or("").chars().take(50).collect::<String>()) };
        *stats.entry(key).or_insert(0) += 1;
        if let Some(images) = response["data"]["images"].as_array() {
            if !images.is_empty() { *stats.entry("snapshot with images".into()).or_insert(0) += 1; }
            if images.iter().any(|i| !i["dw"].is_null()) { *stats.entry("snapshot with placeholder fragments".into()).or_insert(0) += 1; }
        }
        if response["data"]["alternate"] == true { *stats.entry("snapshot on alternate".into()).or_insert(0) += 1; }
        if response["data"]["history"].as_u64().unwrap_or(0) > 0 { *stats.entry("snapshot with history".into()).or_insert(0) += 1; }
        if !response["data"]["shift"].is_null() { *stats.entry("snapshot shifted partial".into()).or_insert(0) += 1; }
        if response["data"]["matches"].as_array().is_some_and(|m| !m.is_empty()) { *stats.entry("find_matches hits".into()).or_insert(0) += 1; }
    }
    if let Some(error) = response["error"].as_str()
        && error.contains("panic")
    {
        panic!("{error} after {} requests; last: {}", log.len(), log.last().map(Value::to_string).unwrap_or_default());
    }
    response
}

static STATS: std::sync::Mutex<std::collections::BTreeMap<String, usize>> = std::sync::Mutex::new(std::collections::BTreeMap::new());
fn check_snapshot(data: &Value, log: &[Value]) {
    let (Some(cols), Some(rows)) = (data["cols"].as_u64(), data["rows"].as_u64()) else { return };
    let cursor = &data["cursor"];
    if cursor["visible"] == true && let (Some(r), Some(c)) = (cursor["row"].as_u64(), cursor["col"].as_u64()) {
        assert!(r < rows && c <= cols, "cursor {r},{c} outside {cols}x{rows} after {:?}", log.last());
    }
    if let Some(cells) = data["cells"].as_array() {
        let mut last = None;
        for cell in cells {
            let (r, c) = if let Some(a) = cell.as_array() { (a[0].as_u64().unwrap(), a[1].as_u64().unwrap()) }
                else { (cell["row"].as_u64().unwrap(), cell["col"].as_u64().unwrap()) };
            assert!(r < rows && c < cols, "cell {r},{c} outside {cols}x{rows}");
            if let Some(prev) = last { assert!(prev < (r, c), "cells out of order {prev:?} then {:?}", (r, c)); }
            last = Some((r, c));
        }
    }
    if let Some(lines) = data["lines"].as_array()
        && data["dirty"].is_null()
    {
        assert_eq!(lines.len() as u64, rows, "line count");
    }
}

/// A compact snapshot as rows of lines and cells, links resolved to their targets.
#[derive(Clone, Debug, PartialEq)]
struct Held { revision: u64, cols: usize, lines: Vec<String>, cells: Vec<Vec<Value>> }

fn resolve(data: &Value, rows: usize) -> Vec<Vec<Value>> {
    let links = data["links"].as_array().cloned().unwrap_or_default();
    let mut out = vec![Vec::new(); rows];
    for cell in data["cells"].as_array().unwrap() {
        let mut cell = cell.as_array().unwrap().clone();
        if cell.len() == 8 { let index = cell[7].as_u64().unwrap() as usize; cell[7] = links.get(index).cloned().unwrap_or(json!(format!("BAD LINK {index}"))); }
        let row = cell[0].as_u64().unwrap() as usize;
        out[row].push(Value::Array(cell));
    }
    out
}

fn full(log: &mut Vec<Value>, id: u64) -> Option<Held> {
    let reply = send(log, json!({"op":"snapshot","id":id,"compact":true}));
    if reply["ok"] != true { return None; }
    let data = &reply["data"];
    check_snapshot(data, log);
    let rows = data["rows"].as_u64().unwrap() as usize;
    let lines = data["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()).collect();
    Some(Held { revision: data["revision"].as_u64().unwrap(), cols: data["cols"].as_u64().unwrap() as usize, lines, cells: resolve(data, rows) })
}

/// Applies a partial the way the Mac app does and checks it against a full snapshot taken right after.
fn check_partial(log: &mut Vec<Value>, id: u64, held: Held, allow_shift: bool) -> Option<Held> {
    let reply = send(log, json!({"op":"snapshot","id":id,"compact":true,"since":held.revision,"allow_shift":allow_shift}));
    if reply["ok"] != true { return None; }
    let data = &reply["data"];
    check_snapshot(data, log);
    if data["changed"] == false {
        // Nothing to apply; the held frame must still equal the screen.
        let truth = full(log, id)?;
        assert_eq!(held.lines, truth.lines, "unchanged reply but the lines moved");
        assert_eq!(held.cells, truth.cells, "unchanged reply but the cells moved");
        return Some(truth);
    }
    let rows = data["rows"].as_u64().unwrap() as usize;
    let mut next = held.clone();
    if data["changed"] == false {
        // Nothing to apply.
    } else if let Some(dirty) = data["dirty"].as_array() {
        let dirty: Vec<usize> = dirty.iter().map(|d| d.as_u64().unwrap() as usize).collect();
        let lines = data["lines"].as_array().unwrap();
        assert_eq!(lines.len(), dirty.len(), "partial lines per dirty row");
        assert_eq!(held.lines.len(), rows, "a partial across a resize");
        assert_eq!(held.cols, data["cols"].as_u64().unwrap() as usize, "a partial across a width change");
        if let Some(k) = data["shift"].as_u64() {
            let k = k as usize;
            assert!(allow_shift, "shift without opt-in");
            assert!((1..rows).contains(&k), "shift {k} of {rows}");
            assert!((rows - k..rows).all(|r| dirty.contains(&r)), "shift {k} leaves exposed rows clean: {dirty:?}");
            next.lines.drain(..k); next.lines.extend(std::iter::repeat_n(String::new(), k));
            next.cells.drain(..k); next.cells.extend(std::iter::repeat_n(Vec::new(), k));
            for row in &mut next.cells { for cell in row { cell[0] = json!(cell[0].as_u64().unwrap() - k as u64); } }
        }
        let incoming = resolve(data, rows);
        for (slot, row) in dirty.iter().enumerate() {
            next.lines[*row] = lines[slot].as_str().unwrap().to_string();
            next.cells[*row] = incoming[*row].clone();
        }
        for (row, cells) in incoming.iter().enumerate() {
            assert!(cells.is_empty() || dirty.contains(&row), "partial carries cells for clean row {row}");
        }
    } else {
        next = Held { revision: 0, cols: data["cols"].as_u64().unwrap() as usize, lines: data["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()).collect(), cells: resolve(data, rows) };
    }
    next.revision = data["revision"].as_u64().unwrap_or(held.revision);
    let truth = full(log, id)?;
    // Time alone can change the screen between the two requests (a synchronized update expiring); the
    // revision says whether it did, and only an unchanged revision makes the two comparable.
    if truth.revision != next.revision {
        let mut stats = STATS.lock().unwrap();
        *stats.entry("oracle skipped: revision moved".into()).or_insert(0) += 1;
        return Some(truth);
    }
    *STATS.lock().unwrap().entry("oracle compared".into()).or_insert(0) += 1;
    for row in 0..truth.lines.len().min(next.lines.len()) {
        if next.lines[row] != truth.lines[row] || next.cells[row] != truth.cells[row] {
            let ops: Vec<String> = log.iter().rev().take(8).map(|v| { let t = v.to_string(); t.chars().take(160).collect() }).collect();
            panic!("row {row} differs after applying partial: dirty {:?} shift {:?} cols {} rows {}\n held line {:?}\n truth line {:?}\n held cells {:?}\n truth cells {:?}\nrecent (newest first):\n{}",
                data["dirty"], data["shift"], data["cols"], data["rows"], next.lines[row], truth.lines[row],
                next.cells[row].iter().take(6).collect::<Vec<_>>(), truth.cells[row].iter().take(6).collect::<Vec<_>>(), ops.join("\n"));
        }
        assert_eq!(next.cells[row], truth.cells[row], "cells of row {row} after applying partial (shift {:?})", data["shift"]);
    }
    assert_eq!(next.lines.len(), truth.lines.len(), "row count");
    Some(truth)
}

fn run(seed: u64, steps: usize) {
    let mut rng = Rng(seed | 1);
    let mut log = Vec::new();
    let (tiny_cols, tiny_rows) = (rng.chance(20), rng.chance(20));
    let mut cols = 2 + rng.below(if tiny_cols { 3 } else { 200 });
    let mut rows = 1 + rng.below(if tiny_rows { 3 } else { 60 });
    let mut create = json!({"op":"create","cols":cols,"rows":rows,"headless":true});
    if rng.chance(50) { create["scrollback"] = json!(rng.below(500)); }
    let created = send(&mut log, create);
    let Some(id) = created["data"]["id"].as_u64() else { panic!("create failed: {created}") };
    let mut revision: Option<u64> = None;
    let mut held: Option<Held> = None;
    let streaming = rng.chance(30);
    for _ in 0..steps {
        if streaming && rng.chance(70) {
            let lines: String = (0..1 + rng.below(3)).map(|i| format!("{}row {i} {}\r\n", sgr(&mut rng), text(&mut rng))).collect();
            send(&mut log, json!({"op":"feed","id":id,"text":lines}));
            if rng.chance(50) { held = match held.take() { Some(h) => check_partial(&mut log, id, h, true), None => full(&mut log, id) }; }
            continue;
        }
        if rng.chance(25) {
            let allow = rng.chance(70);
            held = match held.take() { Some(h) => check_partial(&mut log, id, h, allow), None => full(&mut log, id) };
            continue;
        }
        let request = match rng.below(30) {
            0..=12 => json!({"op":"feed","id":id,"text":chunk(&mut rng)}),
            13..=15 => {
                let lines: String = (0..1 + rng.below(4)).map(|i| format!("{}line {i} {}\r\n", sgr(&mut rng), text(&mut rng))).collect();
                json!({"op":"feed","id":id,"text":lines})
            }
            16 | 17 => {
                let (tc, tr) = (rng.chance(10), rng.chance(10));
                let c = 1 + rng.below(if tc { 3 } else { 250 });
                let r = 1 + rng.below(if tr { 3 } else { 80 });
                let reply = send(&mut log, json!({"op":"resize","id":id,"cols":c,"rows":r}));
                if reply["ok"] == true { cols = c; rows = r; }
                continue;
            }
            18 => json!({"op":"scroll","id":id,"lines":(rng.below(2001) as i32) - 1000}),
            19 => {
                let (big, r) = (rng.chance(15), rows.max(1));
                let span = |rng: &mut Rng, n: usize| if big { rng.below(400) } else { rng.below(n) };
                let (a, b, c, d) = (span(&mut rng, r), span(&mut rng, cols + 1), span(&mut rng, r), span(&mut rng, cols + 1));
                json!({"op":"select","id":id,"start_row":a,"start_col":b,"end_row":c,"end_col":d})
            }
            20 => json!({"op":"find","id":id,"text":rng.pick(&["x","中","e\u{301}","","a b","\u{1f600}","?"]),"direction":rng.pick(&["next","previous","bogus"]),"clear":rng.chance(20)}),
            21 => json!({"op":"find_matches","id":id,"text":rng.pick(&["x","中","é",";","\u{1f600}"]),"limit":if rng.chance(10) { rng.below(50) } else { 1 + rng.below(32) },"max_lines":if rng.chance(10) { rng.below(5000) } else { 1 + rng.below(512) }}),
            22 => json!({"op":"cell_size","id":id,"width":rng.below(40),"height":rng.below(60)}),
            23 => match rng.below(5) {
                0 => json!({"op":"recent_text","id":id}),
                1 => json!({"op":"command_history","id":id,"after":if rng.chance(50) { json!(rng.below(5)) } else { Value::Null }}),
                2 => json!({"op":"command_output","id":id,"command_id":rng.below(6)}),
                3 => {
                    let mut ansi = Vec::new();
                    let count = if rng.chance(10) { 17 } else { rng.below(17) };
                    for _ in 0..count { ansi.push(rng.next() as u32 & 0xffffff); }
                    let mut t = json!({"op":"theme","id":id,"ansi":ansi});
                    if rng.chance(50) { t["background"] = json!(rng.next() as u32 & 0xffffff); }
                    if rng.chance(50) { t["foreground"] = json!(rng.next() as u32 & 0xffffff); }
                    if rng.chance(30) { t["cursor"] = json!(rng.next() as u32 & 0xffffff); }
                    t
                }
                _ => {
                    // A reveal for a row the session probably has, or one it does not.
                    let mut q = json!({"op":"find_matches","id":id,"text":rng.pick(&["a","x","中"]),"limit":4,"max_lines":64});
                    let hits = send(&mut log, q.take());
                    let hit = hits["data"]["matches"].as_array().and_then(|m| m.first()).cloned();
                    match hit {
                        Some(h) if rng.chance(80) => json!({"op":"find_reveal","id":id,"text":"a","row_id":h["row_id"],"generation":h["generation"],"col":h["col"],"end_col":h["end_col"]}),
                        _ => json!({"op":"find_reveal","id":id,"text":"a","row_id":rng.below(500),"generation":rng.below(3),"col":rng.below(300),"end_col":rng.below(300)}),
                    }
                }
            },
            24 => json!({"op":"shell_state","id":id}),
            _ => {
                let mut s = json!({"op":"snapshot","id":id});
                if rng.chance(60) { s["compact"] = json!(true); }
                if rng.chance(30) { s["cells"] = json!("binary"); }
                held = None;
                if rng.chance(50) && let Some(r) = revision {
                    s["since"] = json!(r);
                    s["allow_shift"] = json!(rng.chance(50));
                }
                let response = send(&mut log, s);
                if response["ok"] == true {
                    revision = response["data"]["revision"].as_u64();
                    check_snapshot(&response["data"], &log);
                }
                continue;
            }
        };
        send(&mut log, request);
    }
    send(&mut log, json!({"op":"close","id":id}));
}

fn seeds(base: u64, count: u64, steps: usize) {
    for seed in base..base + count {
        let start = std::time::Instant::now();
        let outcome = std::panic::catch_unwind(|| run(seed.wrapping_mul(0x9e3779b97f4a7c15), steps));
        if outcome.is_err() { panic!("seed {seed} failed"); }
        if start.elapsed().as_secs() > 5 { eprintln!("SLOW seed {seed}: {:?}", start.elapsed()); }
    }
}

#[test]
fn random_input_keeps_partials_consistent_and_never_panics() {
    seeds(1, 3, 200);
}

#[test]
#[ignore]
fn fuzz() {
    let var = |name: &str, default: u64| std::env::var(name).ok().and_then(|s| s.parse().ok()).unwrap_or(default);
    let (base, count, steps) = (var("FUZZ_SEED", 1), var("FUZZ_RUNS", 200), var("FUZZ_STEPS", 300) as usize);
    seeds(base, count, steps);
    for (key, value) in STATS.lock().unwrap().iter() { eprintln!("STAT {value:7} {key}"); }
}
