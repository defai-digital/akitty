//! AkiTTY's versioned native terminal boundary and workspace host.
#![deny(unsafe_op_in_unsafe_fn)]
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
compile_error!("AkiTTY core supports macOS and Linux");

mod child;
mod chrome;
mod control;
mod graphics;
mod media;
mod model;
mod palette;
mod placeholder;
mod program_status;
mod session;
mod shell;
mod turns;
#[doc(hidden)]
pub mod workspace;

use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, OnceLock};

pub const ABI_VERSION: u32 = 1;
const MAX_REQUEST: usize = 1_048_576;
const MAX_RESPONSE: usize = 8 * 1_048_576;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ThroughputMode { Standard, Ultra }

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Version {},
    CommandPalette { query: String },
    /// Process-wide: how readers of heavily printing panes share the PTYs.
    Throughput { mode: ThroughputMode },
    Create {
        cols: usize,
        rows: usize,
        shell: Option<String>,
        cwd: Option<String>,
        headless: Option<bool>,
        scrollback: Option<usize>,
        shell_integration_dir: Option<String>,
        folder_history: Option<bool>,
        restored_text: Option<String>,
    },
    ControlAcquire { id: u64, actor: String },
    ControlRelease { id: u64, lease: u64 },
    ControlReclaim { id: u64 },
    CommandAuthorize { id: u64, lease: u64, command: String, expected_cwd: Option<String> },
    CommandExecute { id: u64, lease: u64, authorization: u64, command: String },
    CommandDeny { id: u64, lease: u64 },
    ControlAudit { id: u64, after: Option<u64> },
    CommandHistory { id: u64, after: Option<u64> },
    ShellState { id: u64 },
    RecentText { id: u64 },
    CommandOutput { id: u64, command_id: u64 },
    Close {
        id: u64,
    },
    Snapshot {
        id: u64,
        since: Option<u64>,
        compact: Option<bool>,
        allow_shift: Option<bool>,
        /// `binary` opts into the binary cell block; only honored together with `compact`.
        cells: Option<String>,
        /// Lets a partial snapshot carry only the link targets the client does not hold yet.
        links_delta: Option<bool>,
    },
    Input {
        id: u64,
        text: String,
        paste: Option<bool>,
    },
    InputBytes { id: u64, bytes: Vec<u8> },
    Feed {
        id: u64,
        text: String,
    },
    Resize {
        id: u64,
        cols: usize,
        rows: usize,
    },
    Scroll {
        id: u64,
        lines: i32,
    },
    /// Pixel size of one cell, used for graphics placement and size reports.
    CellSize {
        id: u64,
        width: u32,
        height: u32,
    },
    /// Either the four coordinates, or `clear` alone to drop the selection.
    Select {
        id: u64,
        start_row: Option<usize>,
        start_col: Option<usize>,
        end_row: Option<usize>,
        end_col: Option<usize>,
        #[serde(default)]
        clear: bool,
    },
    Find {
        id: u64,
        #[serde(default)]
        text: String,
        /// `latest` (default), `next`, or `previous`.
        #[serde(default)]
        direction: Option<String>,
        /// Drop the current highlight. `text` is ignored.
        #[serde(default)]
        clear: bool,
    },
    /// Newest literal hits in the open scrollback. Does not move the viewport or set a find mark.
    FindMatches {
        id: u64,
        #[serde(default)]
        text: String,
        #[serde(default)]
        limit: Option<usize>,
        /// Row already scanned. Pair with `before_generation`. Absent scans from the bottom.
        #[serde(default)]
        before_row_id: Option<u64>,
        #[serde(default)]
        before_generation: Option<u64>,
        /// Rows to read this call, 1..=512. Absent means 256.
        #[serde(default)]
        max_lines: Option<usize>,
    },
    /// Highlight one listed hit. A row that has left scrollback, or whose generation changed, is `expired` and is not scrolled to.
    FindReveal {
        id: u64,
        #[serde(default)]
        text: String,
        row_id: u64,
        generation: u64,
        col: usize,
        end_col: usize,
    },
    /// Replace the session chrome document. `clear` removes it. This entry
    /// applies even when program chrome is off.
    Chrome {
        id: u64,
        #[serde(default)]
        clear: bool,
        status: Option<chrome::StatusInput>,
        mark: Option<chrome::MarkInput>,
        progress: Option<chrome::ProgressInput>,
        sprite: Option<Box<chrome::SpriteInput>>,
    },
    /// When `enabled` is false, `OSC 771` no longer changes the document.
    ProgramChrome { id: u64, enabled: bool },
    /// Host colour theme (a profile's colours). Omitted fields use the built-in colours. Blank
    /// cells on the theme background are omitted from snapshots, so the host clears to it.
    Theme {
        id: u64,
        #[serde(default)]
        foreground: Option<u32>,
        #[serde(default)]
        background: Option<u32>,
        #[serde(default)]
        cursor: Option<u32>,
        #[serde(default)]
        ansi: Vec<u32>,
    },
    /// Read end of a pipe the core writes when the model revision advances. The core owns both
    /// ends and closes them on `close`; the host must stop reading before closing the session.
    NotifyFd { id: u64 },
}

#[derive(Default)]
struct Registry {
    next_id: u64,
    /// Sessions being spawned outside the lock; they count against the cap.
    creating: usize,
    sessions: HashMap<u64, Arc<session::Session>>,
}
static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();

/// Response data: a value, JSON a hot path (snapshots) already serialized, or that JSON
/// followed by a NUL and a raw binary cell block.
enum Reply {
    Value(Value),
    Json(String),
    JsonBinary { json: String, binary: Vec<u8> },
}

/// Runs one request, turning a panic into an error response.
fn guarded(bytes: &[u8], allow_binary: bool) -> Result<Reply, String> {
    catch_unwind(AssertUnwindSafe(|| dispatch(bytes, allow_binary)))
        .unwrap_or_else(|_| Err("internal panic; recreate affected session".into()))
}

fn envelope(result: Result<Value, String>) -> Value {
    match result {
        Ok(data) => json!({"version": ABI_VERSION, "ok": true, "data": data}),
        Err(error) => json!({"version": ABI_VERSION, "ok": false, "error": error}),
    }
}

/// The response envelope as a value. The C ABI uses [`respond`], which splices
/// pre-serialized data instead of parsing it back. A binary cell block cannot be
/// represented as a value, so negotiating one here fails closed.
pub fn request(bytes: &[u8]) -> Value {
    envelope(guarded(bytes, false).and_then(|reply| match reply {
        Reply::Value(value) => Ok(value),
        Reply::Json(json) => serde_json::from_str(&json).map_err(|e| e.to_string()),
        // Returning the head alone would advertise `cells_binary.bytes` for a block
        // this path silently dropped; refuse the negotiation instead.
        Reply::JsonBinary { .. } => Err("binary cells require the C ABI response path".into()),
    }))
}

/// The serialized response envelope for one request.
fn lock_registry() -> std::sync::MutexGuard<'static, Registry> {
    REGISTRY.get_or_init(Default::default).lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

struct CreatingSlot;

impl Drop for CreatingSlot {
    fn drop(&mut self) {
        lock_registry().creating -= 1;
    }
}

fn respond(bytes: &[u8]) -> Vec<u8> {
    response_bytes(guarded(bytes, true))
}

fn response_bytes(reply: Result<Reply, String>) -> Vec<u8> {
    let result = match reply {
        Ok(Reply::Json(json)) => return envelope_json(&json, None),
        // One response: the JSON head, a NUL (JSON never contains one), then the cell block.
        Ok(Reply::JsonBinary { json, binary }) => return envelope_json(&json, Some(&binary)),
        Ok(Reply::Value(value)) => Ok(value),
        Err(error) => Err(error),
    };
    serde_json::to_vec(&envelope(result)).unwrap_or_default()
}

fn envelope_json(json: &str, binary: Option<&[u8]>) -> Vec<u8> {
    let mut out = Vec::with_capacity(json.len() + 64 + binary.map_or(0, |block| block.len() + 1));
    out.extend_from_slice(format!(r#"{{"version":{ABI_VERSION},"ok":true,"data":"#).as_bytes());
    out.extend_from_slice(json.as_bytes());
    out.push(b'}');
    if let Some(block) = binary {
        out.push(0);
        out.extend_from_slice(block);
    }
    out
}

fn dispatch(bytes: &[u8], allow_binary: bool) -> Result<Reply, String> {
    if bytes.len() > MAX_REQUEST {
        return Err("request exceeds 1 MiB".into());
    }
    let request: Request = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
    let mut registry = lock_registry();
    let value = match request {
        Request::Version {} => Ok(
            json!({"abi": ABI_VERSION, "schema": 1, "platform": std::env::consts::OS, "engine": "akitty-vt"}),
        ),
        Request::CommandPalette { query } => palette::search(&query),
        Request::Throughput { mode } => {
            turns::shared().set_ultra(matches!(mode, ThroughputMode::Ultra));
            Ok(json!({}))
        }
        Request::Create {
            cols,
            rows,
            shell,
            cwd,
            headless,
            scrollback,
            shell_integration_dir,
            folder_history,
            restored_text,
        } => {
            model::Size::validate(cols, rows)?;
            if registry.sessions.len() + registry.creating >= 64 {
                return Err("session limit reached".into());
            }
            registry.next_id = registry
                .next_id
                .checked_add(1)
                .ok_or("session ID exhausted")?;
            let id = registry.next_id;
            registry.creating += 1;
            drop(registry);
            // Releases the reserved slot even if `Session::new` panics; `guarded` catches the
            // panic, and without this each one would leak a slot until Create always failed.
            let reservation = CreatingSlot;
            let created = session::Session::new_configured(cols, rows, headless.unwrap_or(false), scrollback.unwrap_or(5000), session::SessionConfig {
                shell, cwd, restored_text, workspace: false,
                integration: shell_integration_dir.map(|directory| session::ShellIntegration {
                    directory, folder_history: folder_history.unwrap_or(true),
                }),
            });
            let mut registry = lock_registry();
            std::mem::forget(reservation);
            registry.creating -= 1;
            let session = Arc::new(created?);
            registry.sessions.insert(id, session);
            Ok(json!({"id": id}))
        }
        Request::Close { id } => {
            let session = registry.sessions.remove(&id);
            drop(registry);
            if let Some(session) = session {
                session.close()?;
            }
            Ok(json!({}))
        }
        request => {
            let id = match &request {
                Request::Snapshot { id, .. }
                | Request::ControlAcquire { id, .. }
                | Request::ControlRelease { id, .. }
                | Request::ControlReclaim { id }
                | Request::CommandAuthorize { id, .. }
                | Request::CommandExecute { id, .. }
                | Request::CommandDeny { id, .. }
                | Request::ControlAudit { id, .. }
                | Request::CommandHistory { id, .. }
                | Request::ShellState { id }
                | Request::RecentText { id }
                | Request::CommandOutput { id, .. }
                | Request::Input { id, .. }
                | Request::InputBytes { id, .. }
                | Request::Feed { id, .. }
                | Request::Resize { id, .. }
                | Request::Scroll { id, .. }
                | Request::CellSize { id, .. }
                | Request::Select { id, .. }
                | Request::Find { id, .. }
                | Request::FindMatches { id, .. }
                | Request::FindReveal { id, .. }
                | Request::Chrome { id, .. }
                | Request::ProgramChrome { id, .. }
                | Request::Theme { id, .. }
                | Request::NotifyFd { id } => *id,
                Request::Version {} | Request::CommandPalette { .. } | Request::Throughput { .. } | Request::Create { .. } | Request::Close { .. } => unreachable!(),
            };
            let session = registry
                .sessions
                .get(&id)
                .cloned()
                .ok_or("unknown or closed session")?;
            drop(registry);
            return dispatch_session(request, &session, allow_binary);
        }
    };
    value.map(Reply::Value)
}

fn dispatch_session(request: Request, session: &session::Session, allow_binary: bool) -> Result<Reply, String> {
    // Reads must not wake the host: a snapshot that signalled would make its poller poll again forever.
    // Input and find reveal wake only when their own arms change host-visible state.
    let wakes_host = !matches!(request, Request::ShellState { .. } | Request::RecentText { .. } | Request::CommandHistory { .. }
        | Request::CommandOutput { .. } | Request::ControlAudit { .. } | Request::NotifyFd { .. } | Request::FindMatches { .. }
        | Request::Input { .. } | Request::InputBytes { .. } | Request::FindReveal { .. });
    let result = match request {
        Request::ControlAcquire { actor, .. } => session.control_acquire(actor),
        Request::ControlRelease { lease, .. } => session.control_release(Some(lease)),
        Request::ControlReclaim { .. } => session.control_release(None),
        Request::CommandAuthorize { lease, command, expected_cwd, .. } => session.command_authorize(lease, command, expected_cwd),
        Request::CommandDeny { lease, .. } => session.command_deny(lease),
        Request::CommandExecute { lease, authorization, command, .. } => session.command_execute(lease, authorization, command),
        Request::ControlAudit { after, .. } => session.control_audit(after.unwrap_or(0)),
        Request::CommandHistory { after, .. } => session.command_history(after.unwrap_or(0)),
        Request::ShellState { .. } => session.shell_state(),
        Request::RecentText { .. } => session.recent_text(),
        Request::CommandOutput { command_id, .. } => session.command_output(command_id),
        Request::Snapshot { since, compact, allow_shift, cells, links_delta, .. } => {
            let compact = compact.unwrap_or(false);
            // Binary is an opt-in negotiation and only replaces compact cells.
            let binary = compact && cells.as_deref() == Some("binary");
            // Reject unsupported delivery before a snapshot consumes pending events
            // or commits the row hashes used by the next diff.
            if binary && !allow_binary {
                return Err("binary cells require the C ABI response path".into());
            }
            let (json, block) = session.snapshot_with(since, compact, allow_shift.unwrap_or(false), binary, links_delta.unwrap_or(false))?;
            return Ok(match block {
                Some(binary) => Reply::JsonBinary { json, binary },
                None => Reply::Json(json),
            });
        }
        Request::Input { text, paste, .. } => {
            if session.input(text, paste.unwrap_or(false))? { session.notify_host(); }
            Ok(json!({}))
        }
        Request::InputBytes { bytes, .. } => {
            if session.input_bytes(bytes)? { session.notify_host(); }
            Ok(json!({}))
        }
        Request::Feed { text, .. } => {
            session.feed(text.as_bytes())?;
            Ok(json!({}))
        }
        Request::Resize { cols, rows, .. } => {
            session.resize(cols, rows)?;
            Ok(json!({}))
        }
        Request::Scroll { lines, .. } => {
            session.scroll(lines)?;
            Ok(json!({}))
        }
        Request::CellSize { width, height, .. } => {
            session.set_cell_size(width, height)?;
            Ok(json!({}))
        }
        Request::Select { start_row, start_col, end_row, end_col, clear, .. } => {
            match (clear, start_row, start_col, end_row, end_col) {
                (true, None, None, None, None) => session.deselect(),
                (false, Some(start_row), Some(start_col), Some(end_row), Some(end_col)) => {
                    session.select(start_row, start_col, end_row, end_col)
                }
                _ => Err("select takes four coordinates, or clear alone".into()),
            }
        }
        Request::Find { text, direction, clear, .. } => session.find(&text, direction.as_deref(), clear),
        Request::FindMatches { text, limit, before_row_id, before_generation, max_lines, .. } => {
            let before = match (before_row_id, before_generation) {
                (None, None) => None,
                (Some(row_id), Some(generation)) => Some((row_id, generation)),
                _ => return Err("find cursor needs a row id and a generation".into()),
            };
            session.find_matches(&text, limit.unwrap_or(32), before, max_lines.unwrap_or(256))
        }
        Request::FindReveal { text, row_id, generation, col, end_col, .. } => {
            let revealed = session.find_reveal(&text, row_id, generation, col, end_col)?;
            if revealed["found"] == true { session.notify_host(); }
            Ok(revealed)
        }
        Request::Chrome { clear, status, mark, progress, sprite, .. } => {
            session.set_chrome(chrome::ChromeInput { clear, status, mark, progress, sprite: sprite.map(|value| *value) })?;
            Ok(json!({}))
        }
        Request::ProgramChrome { enabled, .. } => {
            session.set_program_chrome(enabled)?;
            Ok(json!({}))
        }
        Request::Theme { foreground, background, cursor, ansi, .. } => {
            if ansi.len() > 16 {
                Err("a theme sets at most 16 ansi colours".into())
            } else if [foreground, background, cursor].into_iter().flatten().chain(ansi.iter().copied()).any(|rgb| rgb > 0xffffff) {
                Err("theme colours must be 0xRRGGBB".into())
            } else {
                session.set_theme(&model::Theme { foreground, background, cursor, ansi }).map(|()| json!({}))
            }
        }
        Request::NotifyFd { .. } => session.notify_fd(),
        Request::Version {} | Request::CommandPalette { .. } | Request::Throughput { .. } | Request::Create { .. } | Request::Close { .. } => unreachable!(),
    };
    if wakes_host { session.notify_host(); }
    result.map(Reply::Value)
}

#[repr(C)]
pub struct AkittyBuffer {
    pub data: *mut u8,
    pub len: usize,
}

#[unsafe(no_mangle)]
pub extern "C" fn akitty_abi_version() -> u32 {
    ABI_VERSION
}

/// # Safety
/// `data` must reference `len` readable bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn akitty_request_v1(data: *const u8, len: usize) -> AkittyBuffer {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let mut bytes = if len > MAX_REQUEST || data.is_null() {
            br#"{"version":1,"ok":false,"error":"invalid request buffer"}"#.to_vec()
        } else {
            // SAFETY: caller supplies a live byte slice; the bound is checked above.
            respond(unsafe { std::slice::from_raw_parts(data, len) })
        };
        if bytes.len() > MAX_RESPONSE {
            bytes = br#"{"version":1,"ok":false,"error":"snapshot exceeds 8 MiB"}"#.to_vec();
        }
        let bytes = bytes.into_boxed_slice();
        let len = bytes.len();
        AkittyBuffer {
            data: Box::into_raw(bytes).cast::<u8>(),
            len,
        }
    }));
    result.unwrap_or(AkittyBuffer {
        data: std::ptr::null_mut(),
        len: 0,
    })
}

/// Copies the RGBA pixels of a stored Kitty graphics image (width * height * 4
/// bytes, row-major, straight alpha) into `out`. Returns the byte count, or 0 when
/// the session or image is unknown, the image was replaced by a larger one, or
/// `capacity` is too small. This avoids pushing megabytes through the JSON limit.
///
/// # Safety
/// `out` must reference `capacity` writable bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn akitty_image_read_v1(session: u64, image: u32, out: *mut u8, capacity: usize) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || capacity == 0 {
            return 0;
        }
        let Some(registry) = REGISTRY.get() else { return 0 };
        let found = registry
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .sessions
            .get(&session)
            .cloned();
        let Some(found) = found else { return 0 };
        // SAFETY: the caller guarantees `out` is writable for `capacity` bytes.
        let target = unsafe { std::slice::from_raw_parts_mut(out, capacity) };
        found.read_image(image, target)
    }))
    .unwrap_or(0)
}

/// # Safety
/// Pass an unchanged buffer returned by `akitty_request_v1`, exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn akitty_buffer_free_v1(buffer: AkittyBuffer) {
    if !buffer.data.is_null() {
        // SAFETY: the documented ABI requires original pointer and length, once.
        unsafe {
            drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                buffer.data,
                buffer.len,
            )))
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Swift idle-poll shortcut compares the unchanged reply byte-for-byte, so the
    /// wire bytes are pinned here; a change on either side breaks this test first.
    #[test]
    fn unchanged_snapshot_envelope_is_exact() {
        let created: Value =
            serde_json::from_slice(&respond(br#"{"op":"create","cols":20,"rows":4,"headless":true}"#)).unwrap();
        let id = created["data"]["id"].as_u64().expect("session id");
        let full: Value =
            serde_json::from_slice(&respond(format!(r#"{{"op":"snapshot","id":{id}}}"#).as_bytes())).unwrap();
        assert_eq!(full["ok"], true, "first snapshot failed: {full}");
        let revision = full["data"]["revision"].as_u64().expect("revision");
        let unchanged =
            respond(format!(r#"{{"op":"snapshot","id":{id},"since":{revision},"compact":true,"allow_shift":true}}"#).as_bytes());
        assert_eq!(unchanged.as_slice(), br#"{"version":1,"ok":true,"data":{"changed":false}}"#.as_slice());
        let _ = respond(format!(r#"{{"op":"close","id":{id}}}"#).as_bytes());
    }

    #[test]
    fn negotiated_binary_cells_follow_a_nul_separator() {
        let created: Value =
            serde_json::from_slice(&respond(br#"{"op":"create","cols":20,"rows":4,"headless":true}"#)).unwrap();
        let id = created["data"]["id"].as_u64().expect("session id");
        let fed = respond(format!(
            r#"{{"op":"feed","id":{id},"text":"\u001b[31mhello\u001b[0m \u001b[4m\u001b[58;2;1;2;3mworld"}}"#
        ).as_bytes());
        assert_eq!(serde_json::from_slice::<Value>(&fed).unwrap()["ok"], true);
        let bytes = respond(format!(r#"{{"op":"snapshot","id":{id},"compact":true,"cells":"binary"}}"#).as_bytes());
        // A raw NUL is the separator; JSON output never contains one.
        let nul = bytes.iter().position(|byte| *byte == 0).expect("binary reply must carry a NUL separator");
        let head: Value = serde_json::from_slice(&bytes[..nul]).unwrap();
        assert_eq!(head["ok"], true, "{head}");
        assert_eq!(head["data"]["cells"], json!([]));
        let meta = &head["data"]["cells_binary"];
        assert_eq!(meta["version"], 1);
        assert!(meta["count"].as_u64().unwrap() > 0);
        assert_eq!(meta["bytes"].as_u64().unwrap() as usize, bytes.len() - nul - 1);
        // The head is valid JSON; the whole reply is not, because the block follows it.
        assert!(serde_json::from_slice::<Value>(&bytes).is_err());
        // Without compact the negotiation is ignored, and without the field nothing changes.
        for plain in [
            format!(r#"{{"op":"snapshot","id":{id},"cells":"binary"}}"#),
            format!(r#"{{"op":"snapshot","id":{id},"compact":true}}"#),
        ] {
            let reply = respond(plain.as_bytes());
            assert!(!reply.contains(&0), "JSON-cells replies must stay NUL-free");
            let value: Value = serde_json::from_slice(&reply).unwrap();
            assert!(!value["data"]["cells"].as_array().unwrap().is_empty(), "{value}");
        }
        let _ = respond(format!(r#"{{"op":"close","id":{id}}}"#).as_bytes());
        // A blank screen carries zero cells: the block is empty and only the NUL remains.
        let blank: Value =
            serde_json::from_slice(&respond(br#"{"op":"create","cols":20,"rows":4,"headless":true}"#)).unwrap();
        let blank_id = blank["data"]["id"].as_u64().expect("blank session id");
        let empty = respond(format!(r#"{{"op":"snapshot","id":{blank_id},"compact":true,"cells":"binary"}}"#).as_bytes());
        let nul = empty.iter().position(|byte| *byte == 0).expect("an empty block keeps the separator");
        let head: Value = serde_json::from_slice(&empty[..nul]).unwrap();
        assert_eq!(head["data"]["cells_binary"]["count"], 0);
        assert_eq!(head["data"]["cells_binary"]["bytes"], 0);
        assert_eq!(empty.len(), nul + 1, "no bytes may follow an empty block");
        let _ = respond(format!(r#"{{"op":"close","id":{blank_id}}}"#).as_bytes());
    }

    #[test]
    fn json_value_api_rejects_binary_cells_instead_of_dropping_them() {
        let created: Value =
            serde_json::from_slice(&respond(br#"{"op":"create","cols":20,"rows":4,"headless":true}"#)).unwrap();
        let id = created["data"]["id"].as_u64().expect("session id");
        let fed = respond(format!(r#"{{"op":"feed","id":{id},"text":"hello"}}"#).as_bytes());
        assert_eq!(serde_json::from_slice::<Value>(&fed).unwrap()["ok"], true);
        let reply = request(format!(r#"{{"op":"snapshot","id":{id},"compact":true,"cells":"binary"}}"#).as_bytes());
        assert_eq!(reply["ok"], false, "binary negotiation must fail closed on the JSON-value path: {reply}");
        assert!(reply["error"].as_str().expect("error string").contains("binary cells"));
        // The C ABI path still delivers the block after the same negotiation.
        let bytes = respond(format!(r#"{{"op":"snapshot","id":{id},"compact":true,"cells":"binary"}}"#).as_bytes());
        assert!(bytes.contains(&0), "C ABI reply must keep the NUL separator");
        let _ = respond(format!(r#"{{"op":"close","id":{id}}}"#).as_bytes());
    }

    #[test]
    fn rejected_json_binary_snapshot_preserves_pending_events() {
        let created = request(br#"{"op":"create","cols":20,"rows":4,"headless":true}"#);
        let id = created["data"]["id"].as_u64().expect("session id");
        let feed = json!({"op":"feed", "id":id, "text":"hello\u{7}\u{1b}]52;c;aGVsbG8=\u{7}"});
        assert_eq!(request(&serde_json::to_vec(&feed).unwrap())["ok"], true);
        let reply = request(format!(r#"{{"op":"snapshot","id":{id},"compact":true,"cells":"binary"}}"#).as_bytes());
        assert_eq!(reply["ok"], false);
        let delivered = request(format!(r#"{{"op":"snapshot","id":{id}}}"#).as_bytes());
        let _ = request(format!(r#"{{"op":"close","id":{id}}}"#).as_bytes());
        assert_eq!(delivered["data"]["bell"], true, "rejected snapshots must not consume bells");
        assert_eq!(delivered["data"]["clipboard"], json!(["hello"]));
    }
}
