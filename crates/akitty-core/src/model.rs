use crate::chrome::{self, Chrome, Filter as ChromeFilter, Segment as ChromeSegment};
use crate::graphics::{self, ApcFilter, Graphics, Segment};
use crate::placeholder;
use crate::program_status::{self, ProgramStatuses};
use akitty_vt::{Event, Terminal};
use akitty_vt::cell::{self, Color, Palette};
use akitty_vt::screen::Position;
use serde::Serialize;
use serde_json::{Value, json};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

#[derive(Clone, Copy)]
pub struct Size {
    pub cols: usize,
    pub rows: usize,
}
impl Size {
    pub fn validate(cols: usize, rows: usize) -> Result<Self, String> {
        if !(2..=512).contains(&cols) || !(1..=256).contains(&rows) || cols * rows > 32768 {
            Err("invalid terminal dimensions (2..512 columns, 1..256 rows, <=32768 cells)".into())
        } else {
            Ok(Self { cols, rows })
        }
    }
}
/// A snapshot owns its text after releasing the model lock. Keep a single scalar
/// inline and allocate only for multi-scalar glyphs. Both variants encode as JSON strings.
#[derive(Serialize)]
#[serde(untagged)]
enum CellText {
    Scalar(char),
    Text(Box<str>),
}

/// One schema-1 cell, serialized directly as a keyed object by default.
/// Opt-in compact cells use `[row, col, text, fg, bg, attrs]` with packed colours,
/// followed by `ucolor` and `link` when set, to reduce native decoding work.
struct CellOut {
    compact: bool,
    row: i32,
    col: usize,
    text: CellText,
    fg: [u8; 3],
    bg: [u8; 3],
    /// [`ATTR_BOLD`] and the other attribute bits, with the underline style in bits 8-10.
    attrs: u16,
    ucolor: Option<[u8; 3]>,
    link: Option<usize>,
}

const ATTR_BOLD: u16 = 1;
const ATTR_ITALIC: u16 = 2;
const ATTR_UNDERLINE: u16 = 4;
const ATTR_SELECTED: u16 = 8;
const ATTR_WIDE: u16 = 16;
const ATTR_STRIKE: u16 = 32;
/// Bits 6 and 7. Underline style occupies bits 8–10, so these stay clear of it.
const ATTR_SEARCH: u16 = 64;
const ATTR_ACTIVE_SEARCH: u16 = 128;
const ATTR_USTYLE_SHIFT: u16 = 8;

impl Serialize for CellOut {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::{SerializeMap, SerializeSeq};
        if !self.compact {
            // Schema 1 predates positional cells; the faster layout is explicitly negotiated.
            let mut map = serializer.serialize_map(None)?;
            map.serialize_entry("row", &self.row)?;
            map.serialize_entry("col", &self.col)?;
            map.serialize_entry("text", &self.text)?;
            map.serialize_entry("fg", &self.fg)?;
            map.serialize_entry("bg", &self.bg)?;
            for (key, flag) in [("bold", ATTR_BOLD), ("italic", ATTR_ITALIC), ("underline", ATTR_UNDERLINE),
                ("selected", ATTR_SELECTED), ("wide", ATTR_WIDE)] {
                map.serialize_entry(key, &(self.attrs & flag != 0))?;
            }
            let style = self.attrs >> ATTR_USTYLE_SHIFT;
            if style != 0 { map.serialize_entry("ustyle", &style)?; }
            if let Some(color) = self.ucolor { map.serialize_entry("ucolor", &color)?; }
            if let Some(link) = self.link { map.serialize_entry("link", &link)?; }
            for (key, flag) in [("strike", ATTR_STRIKE), ("search", ATTR_SEARCH), ("active_search", ATTR_ACTIVE_SEARCH)] {
                if self.attrs & flag != 0 { map.serialize_entry(key, &true)?; }
            }
            return map.end();
        }
        let len = if self.link.is_some() { 8 } else if self.ucolor.is_some() { 7 } else { 6 };
        let mut seq = serializer.serialize_seq(Some(len))?;
        seq.serialize_element(&self.row)?;
        seq.serialize_element(&self.col)?;
        seq.serialize_element(&self.text)?;
        seq.serialize_element(&pack(self.fg))?;
        seq.serialize_element(&pack(self.bg))?;
        seq.serialize_element(&self.attrs)?;
        if len > 6 {
            seq.serialize_element(&self.ucolor.map(pack))?;
        }
        if let Some(link) = self.link {
            seq.serialize_element(&link)?;
        }
        seq.end()
    }
}

#[derive(Serialize)]
struct CursorOut {
    row: i32,
    col: usize,
    visible: bool,
}

/// The typed snapshot payload; serializing it produces schema-1 JSON byte for byte.
#[derive(Serialize)]
pub(crate) struct SnapshotOut {
    changed: bool,
    revision: u64,
    cols: usize,
    rows: usize,
    title: String,
    cells: Vec<CellOut>,
    /// Set only when the client negotiated the binary cell block; `cells` is then empty.
    #[serde(skip_serializing_if = "Option::is_none")]
    cells_binary: Option<CellsBinaryOut>,
    lines: Vec<String>,
    /// Visible row positions whose content continues on the next row; omitted when empty.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    wrapped: Vec<usize>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    wrap_padding: Vec<usize>,
    links: Vec<String>,
    /// Set when `links` holds only the targets after this many the client already has.
    #[serde(skip_serializing_if = "Option::is_none")]
    links_base: Option<usize>,
    images: Vec<Value>,
    animating: bool,
    cursor: CursorOut,
    bracketed_paste: bool,
    app_cursor: bool,
    backarrow_key: bool,
    mouse_mode: bool,
    mouse_sgr: bool,
    mouse_drag: bool,
    mouse_motion: bool,
    focus_reporting: bool,
    alternate: bool,
    alternate_scroll: bool,
    kitty_flags: u8,
    offset: usize,
    history: usize,
    clipboard: Vec<String>,
    bell: bool,
    error: Option<String>,
    exited: bool,
    exit_code: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    chrome: Option<Value>,
    shell: Value,
    control: Value,
    program_status: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    partial: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    dirty: Option<Vec<usize>>,
    /// Rows the client moves up before replacing `dirty`; omitted unless the screen scrolled.
    #[serde(skip_serializing_if = "Option::is_none")]
    shift: Option<usize>,
}

/// `data.cells_binary` metadata for the negotiated block that follows a NUL byte.
#[derive(Serialize)]
struct CellsBinaryOut {
    version: u8,
    count: usize,
    bytes: usize,
}

impl SnapshotOut {
    /// The version-1 binary cell block, or `None` when a cell's text cannot fit the one-byte
    /// length field: the caller keeps the JSON cells for the whole snapshot instead.
    /// Layout per cell is the compact JSON fields in the same order, little-endian:
    /// row i32, col u16, fg[3], bg[3], attrs u16, presence u8 (bit0 ucolor, bit1 link),
    /// [ucolor[3]], [link u32], text_len u8, UTF-8 text.
    pub(crate) fn take_binary_cells(&mut self) -> Option<Vec<u8>> {
        let mut block = Vec::with_capacity(self.cells.len() * 24);
        for cell in &self.cells {
            // Anything longer would make the block ambiguous; fail the negotiation, not the snapshot.
            if !push_binary_cell(&mut block, cell) { return None; }
        }
        let count = self.cells.len();
        self.cells.clear();
        self.cells_binary = Some(CellsBinaryOut { version: 1, count, bytes: block.len() });
        Some(block)
    }
}

/// Appends one version-1 cell; `false` when its text cannot fit the one-byte length field.
fn push_binary_cell(block: &mut Vec<u8>, cell: &CellOut) -> bool {
    let mut utf8 = [0; 4];
    let text = match &cell.text {
        CellText::Scalar(ch) => ch.encode_utf8(&mut utf8).as_bytes(),
        CellText::Text(text) => text.as_bytes(),
    };
    let Ok(col) = u16::try_from(cell.col) else { return false };
    let link = match cell.link {
        Some(index) => match u32::try_from(index) { Ok(link) => Some(link), Err(_) => return false },
        None => None,
    };
    if text.len() > 255 { return false; }
    block.extend_from_slice(&cell.row.to_le_bytes());
    block.extend_from_slice(&col.to_le_bytes());
    block.extend_from_slice(&cell.fg);
    block.extend_from_slice(&cell.bg);
    block.extend_from_slice(&cell.attrs.to_le_bytes());
    let presence = u8::from(cell.ucolor.is_some()) | (u8::from(cell.link.is_some()) << 1);
    block.push(presence);
    if let Some(color) = cell.ucolor { block.extend_from_slice(&color); }
    if let Some(link) = link { block.extend_from_slice(&link.to_le_bytes()); }
    block.push(text.len() as u8);
    block.extend_from_slice(text);
    true
}

/// The row a viewport position held when its hash was sent: its stable identity and the
/// generation its cells were last written at. Row identity alone is not enough (a recycled
/// row can keep an id), and generation alone is not enough (rows move between positions).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct RowStamp {
    id: u64,
    generation: u64,
}

/// What the client holds after the last snapshot sent: lets the next one carry only changed rows.
struct SentRows {
    revision: u64,
    cols: usize,
    hashes: Vec<u64>,
    /// Per viewport position, the row identity that produced `hashes`.
    stamps: Vec<RowStamp>,
    /// Everything that repaints a row without moving its generation: palette, DECSCNM,
    /// selection and search marks. Rows are reused only while this is unchanged.
    appearance: u64,
    /// Per viewport position, whether the row carried placeholder cells. A row with placeholders
    /// is always rescanned, because decoding its fragments also reads the graphics state.
    placeholders: Vec<bool>,
    /// How many link targets the client holds. The table only grows between full snapshots, so
    /// these are the first entries of [`Model::links`].
    links: usize,
}

/// The unchanged answer to a `since` poll with nothing new.
pub(crate) const UNCHANGED_SNAPSHOT: &str = r#"{"changed":false}"#;

/// The model state a sent snapshot owns: reported flags, one-shot events and row hashes.
pub(crate) struct SnapshotCommit {
    resize_epoch: u64,
    transient: bool,
    reported_animating: bool,
    /// Clipboard entries the snapshot carried, counted from the front of the queue.
    clipboard: usize,
    /// Bells rung when the snapshot was built; a later commit leaves newer ones for the next poll.
    bells: u64,
    revision: u64,
    cols: usize,
    hashes: Vec<u64>,
    /// The certificate that lets the next snapshot reuse these hashes without rescanning cells.
    stamps: Vec<RowStamp>,
    appearance: u64,
    placeholders: Vec<bool>,
    crowded: bool,
    links: usize,
}
/// Snapshot fields plus the commit that grants them delivery; `None` is the unchanged answer.
pub(crate) type BuiltSnapshot = Option<(SnapshotOut, SnapshotCommit)>;
/// The window and tab name before a program sets one, and after it clears or resets the title.
pub const DEFAULT_TITLE: &str = "Akitty";

pub struct Model {
    sent: Option<SentRows>,
    /// Only the workspace daemon tracks output age. Polls and layout edits
    /// must not make an idle shell look active in the picker.
    pub(crate) workspace_activity: Option<Instant>,
    resize_epoch: u64,
    /// OSC 8 targets; stable across partial snapshots so unchanged rows keep valid indices.
    links: Vec<String>,
    pub graphics: Graphics,
    apc: ApcFilter,
    chrome: Chrome,
    chrome_filter: ChromeFilter,
    pub shell: crate::shell::Shell,
    pub control: crate::control::Control,
    pub program_status: ProgramStatuses,
    /// When false, a terminal `OSC 771` sequence does not change [`Self::chrome`].
    /// The C ABI chrome request still does.
    program_chrome: bool,
    /// Whether the last snapshot reported status text or progress, so an expiry
    /// can refresh a client that polls with `since` equal to the revision.
    reported_transient: bool,
    /// Counts snapshots that delivered a visible status or progress, so a worker that already
    /// announced one expiry can tell a later, separately delivered status from the same one.
    transient_reports: u64,
    /// Whether the last snapshot reported a running animation, so a finite
    /// animation parking on its loop count refreshes a `since`-equal poll.
    reported_animating: bool,
    /// Pixel size of one cell as reported by the host; (0, 0) until known.
    pub cell_px: (u32, u32),
    in_alt: bool,
    pub term: Terminal,
    pub size: Size,
    /// Latest grid a PTY resize successfully queued; the worker applies it to [`Self::size`]
    /// later, so a pixel-size push must repeat this instead of the still-stale applied grid.
    pub requested_size: Size,
    pub revision: u64,
    pub title: String,
    /// Reused parser event buffer. A feed chunks its input, and a fresh vector per chunk is one
    /// allocation per kilobyte of output; the buffer keeps its capacity between chunks instead.
    event_scratch: Vec<Event>,
    pub clipboard: Vec<String>,
    /// BEL count since the model was created; snapshot reports `rung != sent`, so a bell that rings while a
    /// snapshot serializes is delivered by the next poll instead of being cleared by this one.
    bells_rung: u64,
    /// BEL count the last delivered snapshot carried.
    bells_sent: u64,
    pub error: Option<String>,
    pub exited: bool,
    pub exit_code: Option<u32>,
    /// Literal find. Visible hits use `query`; `line` and the column span are the current hit.
    pub find: Option<FindMark>,
    /// Visible cells the last snapshot's hash pass read, so a test can assert that a row certified
    /// unchanged by its identity and generation was reused instead of rescanned.
    #[cfg(test)]
    pub(crate) scanned_cells: usize,
    /// Test-only: send every byte through the filters, the reference the prefix scan must match.
    #[cfg(test)]
    pub(crate) filters_only: bool,
    /// Test-only: bytes the filters took, to check a split escape costs one window, not a chunk.
    #[cfg(test)]
    pub(crate) filtered_bytes: usize,
    /// Test-only: filter windows taken, to check a long string body costs a few of them.
    #[cfg(test)]
    pub(crate) filter_windows: usize,
}

/// One literal hit. `end_col` is exclusive and stays on its row (a hit does not cross a row).
/// `line` is only a hint. The row id and generation decide which row is still that hit.
pub struct FindMark {
    pub query: String,
    pub line: i32,
    pub start_col: usize,
    pub end_col: usize,
    pub row_id: u64,
    pub generation: u64,
}

pub enum FindDirection {
    Latest,
    Next,
    Previous,
}
/// Bytes one engine feed takes in [`Model::advance`], and so the most events one feed buffers.
const ADVANCE_CHUNK: usize = 4096;
/// Event slots [`Model::advance`] keeps between feeds.
const EVENT_SCRATCH_RETAINED: usize = 1024;
/// First bytes a filter window covers after the unfiltered prefix stops; see [`Model::feed`].
const FILTER_WINDOW: usize = 64;

/// `len`, capped at `bytes.len()` and moved past an escape it would cut: a lone `ESC` or a prefix
/// of `ESC [ 1 6`, which the filters hold until the next byte. Ending a filter window there would
/// keep them out of ground, so ordinary bold (`ESC [ 1 m`) could cost a further window.
fn window_end(bytes: &[u8], len: usize) -> usize {
    let mut end = len.min(bytes.len());
    while end < bytes.len() {
        let held = |prefix: &[u8]| bytes[..end].ends_with(prefix);
        if !(held(b"\x1b") || held(b"\x1b[") || held(b"\x1b[1") || held(b"\x1b[16")) { break; }
        end += 1;
    }
    end
}

/// Length of the longest prefix of `bytes` that the chrome filter and then the graphics filter,
/// which reads the chrome filter's pass segments, would hand on unchanged, both starting and
/// ending between sequences. It is one scan for both filters: it ends at the first escape
/// followed by `]` (OSC), `_` (APC) or another escape, by nothing (a split escape), or by `[`
/// opening the cell-size query `CSI 16 t`, a prefix of it that the end of `bytes` cuts off, or
/// a prefix of it followed by an escape. Every other escape passes through both filters, which
/// return to ground once a byte other than an escape diverges from what they watch for.
fn unfiltered_prefix(bytes: &[u8]) -> usize {
    const ONES: u64 = 0x0101_0101_0101_0101;
    const LOW: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    #[inline(always)]
    fn plain_escape(bytes: &[u8], esc: usize) -> bool {
        match bytes.get(esc + 1) {
            None | Some(0x1b | b']' | b'_') => false,
            // Plain only once a byte other than ESC leaves the query. The graphics filter reads
            // what the chrome filter passes on, so an ESC inside a matching prefix may open an
            // OSC the chrome filter removes, joining the prefix to bytes after it.
            Some(b'[') => {
                let body = &bytes[esc + 2..];
                for (at, &expected) in b"16t".iter().enumerate() {
                    match body.get(at) {
                        Some(&byte) if byte == expected => {}
                        Some(&byte) => return byte != 0x1b,
                        None => return false,
                    }
                }
                false
            }
            Some(_) => true,
        }
    }
    // `contains` is std's vectorized byte search; most output has no escape at all.
    if !bytes.contains(&0x1b) { return bytes.len(); }
    let (words, tail) = bytes.as_chunks::<8>();
    for (index, word) in words.iter().enumerate() {
        let difference = u64::from_le_bytes(*word) ^ (ONES * 0x1b);
        // Exactly the bytes equal to ESC, with no borrow between lanes, so every escape in the
        // word is visited from this one mask. A follower is never an escape (that stops the scan),
        // so the next set bit is always the next escape to classify.
        let mut escapes = !(((difference & LOW) + LOW) | difference | LOW);
        while escapes != 0 {
            let esc = index * 8 + escapes.trailing_zeros() as usize / 8;
            if !plain_escape(bytes, esc) { return esc; }
            escapes &= escapes - 1;
        }
    }
    let base = words.len() * 8;
    for (offset, &byte) in tail.iter().enumerate() {
        if byte == 0x1b && !plain_escape(bytes, base + offset) { return base + offset; }
    }
    bytes.len()
}

impl Model {
    pub fn new(size: Size, scrollback: usize) -> Self {
        Self {
            sent: None,
            workspace_activity: None,
            resize_epoch: 0,
            links: Vec::new(),
            graphics: Graphics::default(),
            apc: ApcFilter::default(),
            chrome: Chrome::default(),
            chrome_filter: ChromeFilter::default(),
            shell: crate::shell::Shell::default(),
            control: crate::control::Control::default(),
            program_status: ProgramStatuses::default(),
            program_chrome: true,
            reported_transient: false,
            transient_reports: 0,
            reported_animating: false,
            cell_px: (0, 0),
            in_alt: false,
            term: Terminal::new(size.cols, size.rows, scrollback).expect("validated native dimensions"),
            size,
            requested_size: size,
            revision: 1,
            title: DEFAULT_TITLE.into(),
            event_scratch: Vec::new(),
            clipboard: Vec::new(),
            bells_rung: 0,
            bells_sent: 0,
            error: None,
            exited: false,
            exit_code: None,
            find: None,
            #[cfg(test)]
            scanned_cells: 0,
            #[cfg(test)]
            filters_only: false,
            #[cfg(test)]
            filtered_bytes: 0,
            #[cfg(test)]
            filter_windows: 0,
        }
    }
    /// Move to a literal hit and remember it for the next snapshot. `text` is 1..=256 bytes.
    /// A bounded plain-text tail, without consuming snapshot events or changing the viewport.
    pub fn recent_text(&self) -> String {
        fn flush(pieces: &mut Vec<String>, lines: &mut Vec<String>, bytes: &mut usize) -> bool {
            if pieces.is_empty() { return false; }
            let mut text = String::new();
            for piece in pieces.iter().rev() { text.push_str(piece); }
            pieces.clear();
            if lines.len() == 200 { return true; }
            let separator = usize::from(!lines.is_empty());
            let available = 16384usize.saturating_sub(*bytes + separator);
            if available == 0 { return true; }
            let mut start = text.len().saturating_sub(available);
            while !text.is_char_boundary(start) { start += 1; }
            let tail = text[start..].to_owned();
            *bytes += tail.len() + separator;
            lines.push(tail);
            start != 0
        }
        let screen = self.term.screen();
        let mut lines: Vec<String> = Vec::new();
        let mut bytes = 0;
        // Pieces of the logical line being read, bottom row first. Only its newest
        // `line_limit` bytes can survive, so older rows are not read once those are full.
        let mut pieces: Vec<String> = Vec::new();
        let mut pieces_bytes = 0usize;
        let mut line_limit = 16384usize;
        for row in screen.history.iter().chain(screen.rows.iter()).rev() {
            let mut text = row.text();
            if row.wrapped {
                if row.trailing_padding() { let _ = text.pop(); }
            } else {
                let end = text.trim_end_matches(' ').len();
                text.truncate(end);
            }
            if lines.is_empty() && pieces.is_empty() && text.is_empty() { continue; }
            if !pieces.is_empty() && !row.wrapped {
                if flush(&mut pieces, &mut lines, &mut bytes) { break; }
                line_limit = 16384usize.saturating_sub(bytes + usize::from(!lines.is_empty()));
                if lines.len() == 200 || line_limit == 0 { break; }
                pieces_bytes = 0;
            } else if pieces.is_empty() {
                line_limit = 16384usize.saturating_sub(bytes + usize::from(!lines.is_empty()));
                if lines.len() == 200 || line_limit == 0 { break; }
                pieces_bytes = 0;
            }
            pieces_bytes += text.len();
            pieces.push(text);
            if pieces_bytes >= line_limit { break; }
        }
        flush(&mut pieces, &mut lines, &mut bytes);
        lines.reverse();
        lines.join("\n")
    }
    pub fn restore_text(&mut self, text: &str) -> Result<(), String> {
        if text.len() > 16384 || text.split('\n').count() > 200 {
            return Err("restored text exceeds 200 lines or 16 KiB".into());
        }
        let plain: String = text.chars().filter(|c| *c == '\n' || !c.is_control()).collect();
        if !plain.is_empty() {
            self.feed(b"[Restored text - previous session]\r\n");
            self.feed(plain.replace('\n', "\r\n").as_bytes());
            self.feed(b"\r\n[End restored text - fresh session]\r\n");
        }
        Ok(())
    }
    pub fn search(&mut self, text: &str, direction: FindDirection) -> Value {
        let top = -(self.term.screen().history.len() as i32);
        let bottom = self.term.rows() as i32 - 1;
        // A query change, or a grid scroll that moved other text onto the stored line, starts over.
        let origin = self.find.as_ref().is_some_and(|mark| mark.query == text).then(|| self.current_mark()).flatten();
        let (hit, wrapped) = match direction {
            FindDirection::Latest => (last_match(&self.term, text, top, bottom), false),
            FindDirection::Next => match origin {
                Some((line, start_col, _)) => match next_match(&self.term, text, line, start_col, top, bottom) {
                    Some(hit) => (Some(hit), false),
                    None => (first_match(&self.term, text, top, bottom), true),
                },
                None => (last_match(&self.term, text, top, bottom), false),
            },
            FindDirection::Previous => match origin {
                Some((line, start_col, _)) => match previous_match(&self.term, text, line, start_col, top, bottom) {
                    Some(hit) => (Some(hit), false),
                    None => (last_match(&self.term, text, top, bottom), true),
                },
                None => (last_match(&self.term, text, top, bottom), false),
            },
        };
        let Some(hit) = hit else {
            if self.find.take().is_some() {
                self.revision = self.revision.saturating_add(1);
            }
            return json!({"found": false});
        };
        self.find = Some(self.find_mark(text, hit.0, hit.1, hit.2));
        self.term.screen_mut().scroll_to(hit.0);
        self.revision = self.revision.saturating_add(1);
        let row = hit.0 + self.term.screen().offset as i32;
        json!({"found": true, "line": hit.0, "row": row, "col": hit.1, "end_col": hit.2, "wrapped": wrapped})
    }
    /// Newest hits in one bounded slice of the active screen. `before` is the row already
    /// scanned, identified by id and generation, so a scroll between calls cannot repeat or
    /// skip it. Absent starts at the bottom row. At most `max_lines` rows are read, so the
    /// model lock stays short while a host walks the rest. The next cursor is that row, or
    /// null when this slice reached the top or saw a hit it did not return. `lost` means the
    /// cursor row is gone. `capped` means another hit was seen and not returned. No find
    /// mark, viewport or revision change.
    pub fn list_matches(&self, text: &str, limit: usize, before: Option<(u64, u64)>, max_lines: usize) -> Value {
        let top = -(self.term.screen().history.len() as i32);
        let bottom = self.term.rows() as i32 - 1;
        let mut cursor = match before {
            None => bottom.saturating_add(1),
            Some((row_id, generation)) => {
                let Some(line) = self.row_line(row_id, generation) else {
                    return json!({"matches": [], "capped": false, "next_row_id": null, "next_generation": null, "lost": true});
                };
                line
            }
        };
        let mut matches = Vec::new();
        let mut capped = false;
        let mut scanned = 0usize;
        while scanned < max_lines && cursor > top {
            let line = cursor - 1;
            scanned += 1;
            cursor = line;
            let Some(content) = line_text(&self.term, line) else { continue };
            for span in match_spans(&content, text).into_iter().rev() {
                if matches.len() == limit {
                    capped = true;
                    break;
                }
                matches.push(json!({
                    "line": line,
                    "col": span.col,
                    "end_col": span.end_col,
                    "row_id": content.row_id,
                    "generation": content.generation,
                    "snippet": display_snippet(&content.text, span.start_byte, span.end_byte),
                }));
            }
            if capped { break; }
        }
        let next = if capped || cursor <= top { None } else { self.term.screen().line(cursor).map(|row| (row.id, row.generation)) };
        json!({
            "matches": matches,
            "capped": capped,
            "next_row_id": next.map(|row| row.0),
            "next_generation": next.map(|row| row.1),
            "lost": false,
        })
    }
    /// Highlight `text` on the row that still has this id, generation and span. Scroll, reset
    /// and resize keep or drop that identity; a miss does not move the viewport or the find mark.
    pub fn reveal(&mut self, text: &str, row_id: u64, generation: u64, start_col: usize, end_col: usize) -> Value {
        let top = -(self.term.screen().history.len() as i32);
        let bottom = self.term.rows() as i32 - 1;
        let line = (top..=bottom).find(|&line| {
            self.term.screen().line(line).is_some_and(|row| row.id == row_id && row.generation == generation)
        });
        let Some(line) = line else { return json!({"found": false, "expired": true}) };
        let still = line_matches(&self.term, line, text).into_iter().any(|(start, end)| start == start_col && end == end_col);
        if !still { return json!({"found": false, "expired": true}) };
        self.find = Some(self.find_mark(text, line, start_col, end_col));
        self.term.screen_mut().scroll_to(line);
        self.revision = self.revision.saturating_add(1);
        let row = line + self.term.screen().offset as i32;
        json!({"found": true, "expired": false, "line": line, "row": row, "col": start_col, "end_col": end_col})
    }
    fn find_mark(&self, query: &str, line: i32, start_col: usize, end_col: usize) -> FindMark {
        let row = self.term.screen().line(line);
        FindMark {
            query: query.to_string(),
            line,
            start_col,
            end_col,
            row_id: row.map_or(0, |row| row.id),
            generation: row.map_or(0, |row| row.generation),
        }
    }
    fn row_line(&self, row_id: u64, generation: u64) -> Option<i32> {
        let top = -(self.term.screen().history.len() as i32);
        let bottom = self.term.rows() as i32 - 1;
        (top..=bottom).find(|&line| {
            self.term.screen().line(line).is_some_and(|row| row.id == row_id && row.generation == generation)
        })
    }
    /// Validate the stored hit against the row that still has its id and generation.
    /// A scrolled row keeps that identity, so the highlight does not move onto whatever
    /// text now occupies the old line number.
    fn current_mark(&self) -> Option<(i32, usize, usize)> {
        let (query, hint, start_col, end_col, row_id, generation) = {
            let mark = self.find.as_ref()?;
            (mark.query.clone(), mark.line, mark.start_col, mark.end_col, mark.row_id, mark.generation)
        };
        let top = -(self.term.screen().history.len() as i32);
        let bottom = self.term.rows() as i32 - 1;
        let hinted = (top..=bottom).contains(&hint)
            && self.term.screen().line(hint).is_some_and(|row| row.id == row_id && row.generation == generation);
        let line = if hinted { Some(hint) } else { self.row_line(row_id, generation) }?;
        line_matches(&self.term, line, &query)
            .into_iter()
            .find(|(start, end)| *start == start_col && *end == end_col)
            .map(|(start, end)| (line, start, end))
    }
    /// Match spans for each visible row, in viewport order. Empty when no find is active.
    fn visible_search_ranges(&self) -> Vec<Vec<(usize, usize)>> {
        let Some(find) = &self.find else { return Vec::new() };
        let offset = self.term.screen().offset as i32;
        (0..self.size.rows)
            .map(|row| line_matches(&self.term, row as i32 - offset, &find.query))
            .collect()
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<u8> {
        if self.workspace_activity.is_some() && !bytes.is_empty() {
            self.workspace_activity = Some(Instant::now());
        }
        let mut replies = Vec::new();
        let mut overflowed = false;
        let mut rest = bytes;
        while !rest.is_empty() {
            if self.chrome_filter.is_ground() && self.apc.is_ground() {
                // Neither filter could act on this prefix, so it reaches the shell and the parser
                // without being copied into a pass segment first.
                let plain = unfiltered_prefix(rest);
                #[cfg(test)]
                let plain = if self.filters_only { 0 } else { plain };
                if plain > 0 {
                    let (head, tail) = rest.split_at(plain);
                    self.shell.output(head);
                    self.advance(head, &mut replies, &mut overflowed);
                    rest = tail;
                    continue;
                }
            }
            // An escape a filter may act on, or one a chunk boundary cut off: the filters take
            // bytes until both are between sequences again. Windows double, so a long OSC or
            // graphics body costs a few calls, and a split escape returns to the prefix scan
            // after its first window, which never ends inside an escape the filters still hold.
            let mut window = FILTER_WINDOW;
            loop {
                let (head, tail) = rest.split_at(window_end(rest, window));
                self.feed_filtered(head, &mut replies, &mut overflowed);
                #[cfg(test)]
                { self.filtered_bytes += head.len(); self.filter_windows += 1; }
                rest = tail;
                if rest.is_empty() || (self.chrome_filter.is_ground() && self.apc.is_ground()) { break; }
                window = window.saturating_mul(2);
            }
        }
        self.revision = self.revision.saturating_add(1);
        if overflowed {
            replies.clear();
        }
        replies
    }
    /// Run `bytes` through the chrome filter, then each pass segment through the graphics filter.
    fn feed_filtered(&mut self, bytes: &[u8], replies: &mut Vec<u8>, overflowed: &mut bool) {
        for segment in self.chrome_filter.feed(bytes) {
            match segment {
                ChromeSegment::Pass(data) => {
                    self.shell.output(&data);
                    self.feed_terminal(&data, replies, overflowed);
                },
                ChromeSegment::Shell(body) => {
                    // Only accepted notifications drive control state. An oversized body is
                    // truncated by the filter and rejected by the shell, yet its prefix can
                    // still look like a prompt or completion; it must not be attributed.
                    if self.shell.observe(&body) {
                        if body == b"133;A" { self.control.dirty = false; self.program_status.finish_work(); }
                        if body.starts_with(b"133;D") { self.control.observed_completion(); }
                    }
                },
                // A program sequence is consumed either way, so it never lands in the grid.
                // With program chrome off it does not replace the document.
                ChromeSegment::Document(payload) => {
                    if self.program_chrome {
                        let _ = self.chrome.apply_bytes(&payload);
                    }
                }
                ChromeSegment::ProgramStatus(payload) => {
                    if payload == b"?" {
                        if self.program_chrome && !*overflowed { replies.extend_from_slice(program_status::REPLY); }
                    } else if self.program_chrome { self.program_status.apply(&payload); }
                    if replies.len() > 65536 { replies.clear(); *overflowed = true; self.error = Some("terminal reply limit exceeded".into()); }
                }
            }
        }
    }
    /// The parser records a deadline; the host must expire it even when output stops.
    /// Return replies to the PTY owner rather than discarding buffered queries.
    pub fn expire_sync(&mut self) -> Vec<u8> {
        let mut events = std::mem::take(&mut self.event_scratch);
        let expired = self.term.expire_sync(clock_ms(), |event| events.push(event));
        let mut replies = Vec::new();
        if expired {
            self.handle_events(&mut events, &mut replies);
            self.revision = self.revision.saturating_add(1);
        }
        events.clear();
        self.event_scratch = events;
        replies
    }
    pub fn sync_deadline(&self) -> Option<Instant> {
        self.term.sync_deadline().map(|ms| clock_origin() + Duration::from_millis(ms))
    }
    pub fn resize_grid(&mut self, size: Size) {
        // Resizing can truncate and refill cells without changing row stamps. If a later resize
        // returns to the delivered geometry, those old certificates would omit the lost cells.
        if (size.cols, size.rows) != (self.size.cols, self.size.rows) {
            self.resize_epoch = self.resize_epoch.wrapping_add(1);
            self.forget_sent();
        }
        let mut events = std::mem::take(&mut self.event_scratch);
        self.term.resize(size.cols, size.rows, |event| events.push(event)).expect("validated native dimensions");
        self.handle_events(&mut events, &mut Vec::new());
        events.clear();
        self.event_scratch = events;
    }
    pub fn set_chrome(&mut self, input: chrome::ChromeInput) -> Result<(), String> {
        self.chrome.apply(input)?;
        self.revision = self.revision.saturating_add(1);
        Ok(())
    }
    /// Unix-millisecond expiry of the chrome status or progress a snapshot still reports.
    pub(crate) fn chrome_expiry(&self, now_ms: u64) -> Option<u64> {
        self.chrome.expiry(now_ms)
    }
    /// The host last received a status or progress that is no longer visible, so its next poll
    /// would change only because of the clock. This is the same test `build_snapshot` uses to
    /// answer a `since` poll that would otherwise be unchanged.
    pub(crate) fn chrome_stale(&self, now_ms: u64) -> bool {
        self.reported_transient && !self.chrome.transient_visible(now_ms)
    }
    /// Identifies the latest snapshot that delivered a visible status or progress.
    pub(crate) fn transient_report(&self) -> u64 {
        self.transient_reports
    }
    /// Replace the host colour theme. `None` fields keep the built-in colour; OSC overrides a
    /// program set stay in force over the new baseline, as they would over any host theme.
    pub fn set_theme(&mut self, theme: &Theme) {
        let palette = &mut self.term.palette;
        palette.clear_configured();
        for (index, rgb) in theme.ansi.iter().enumerate().take(16) { palette.configure(index, rgb & 0xffffff); }
        if let Some(rgb) = theme.foreground { palette.configure(256, rgb & 0xffffff); }
        if let Some(rgb) = theme.background { palette.configure(257, rgb & 0xffffff); }
        if let Some(rgb) = theme.cursor { palette.configure(258, rgb & 0xffffff); }
        self.term.revision = self.term.revision.wrapping_add(1);
        self.revision = self.revision.saturating_add(1);
    }
    pub fn set_program_chrome(&mut self, enabled: bool) {
        self.program_chrome = enabled;
        self.revision = self.revision.saturating_add(1);
    }
    fn feed_terminal(&mut self, bytes: &[u8], replies: &mut Vec<u8>, overflowed: &mut bool) {
        if self.apc.passes_through(bytes) {
            // Without an escape neither an APC string nor the cell-size query can start, so the
            // run goes to the parser as it arrived.
            self.advance(bytes, replies, overflowed);
            return;
        }
        for segment in self.apc.feed(bytes) {
            match segment {
                Segment::Pass(data) => self.advance(&data, replies, overflowed),
                Segment::Apc(payload) => self.graphics_command(&payload, replies, overflowed),
                // CSI 16 t: cell size in pixels, height first, like kitty's reply.
                Segment::CellSizeQuery => {
                    if !*overflowed {
                        let (width, height) = self.cell_px;
                        let (width, height) =
                            (if width > 0 { width } else { 8 }, if height > 0 { height } else { 16 });
                        replies.extend_from_slice(format!("\x1b[6;{height};{width}t").as_bytes());
                        if replies.len() > 65536 {
                            replies.clear();
                            self.error = Some("terminal reply limit exceeded".into());
                            *overflowed = true;
                        }
                    }
                }
            }
        }
    }
    fn advance(&mut self, data: &[u8], replies: &mut Vec<u8>, overflowed: &mut bool) {
        self.term.cell_pixels = (self.cell_px.0.max(1), self.cell_px.1.max(1));
        if self.cell_px.0 == 0 { self.term.cell_pixels = (8, 16); }
        // Bound temporary events (at most one per byte) while always applying content
        // movement, even after reply overflow. The engine has no cross-thread event queue,
        // so the state machine cannot dispatch while it holds the terminal: events are
        // buffered here and reused across chunks. A chunk boundary inside a synchronized
        // frame hides the frame's end from the engine, which then queues the frame instead
        // of writing it directly, so chunks are as large as the event bound allows.
        // Time is read once per feed: the chunks bound the event batch, not the clock.
        let now = clock_ms();
        let mut events = std::mem::take(&mut self.event_scratch);
        let mut discarded = Vec::new();
        for slice in data.chunks(ADVANCE_CHUNK) {
            events.clear();
            self.term.feed(slice, now, |event| events.push(event));
            let destination = if *overflowed { &mut discarded } else { &mut *replies };
            *overflowed |= self.handle_events(&mut events, destination);
        }
        events.clear();
        // Ordinary output raises a few events per chunk. A run of bare line feeds raises one
        // per byte; its storage is released instead of staying with an idle session.
        if events.capacity() > EVENT_SCRATCH_RETAINED { events.shrink_to(EVENT_SCRATCH_RETAINED); }
        self.event_scratch = events;
    }
    fn graphics_command(&mut self, payload: &[u8], replies: &mut Vec<u8>, overflowed: &mut bool) {
        let point = self.term.cursor();
        let (width, height) = self.cell_px;
        let context = graphics::Context {
            line: point.row as i32,
            col: point.col,
            alt: self.in_alt,
            rows: self.size.rows,
            cell_width: if width > 0 { width } else { 8 },
            cell_height: if height > 0 { height } else { 16 },
        };
        let outcome = self.graphics.handle(payload, &context);
        self.revision = self.revision.saturating_add(1);
        if !*overflowed {
            replies.extend_from_slice(&outcome.reply);
            if replies.len() > 65536 {
                replies.clear();
                self.error = Some("terminal reply limit exceeded".into());
                *overflowed = true;
            }
        }
        if let Some((rows, cols)) = outcome.advance {
            // Kitty moves the cursor past the image: down by its rows, right by its columns.
            let rows = rows.min(self.size.rows as u32);
            let cols = cols.min(self.size.cols as u32);
            let movement = format!("{}\x1b[{cols}C", "\n".repeat(rows.saturating_sub(1) as usize));
            self.advance(movement.as_bytes(), replies, overflowed);
        }
    }
    /// Applies parsed terminal events; returns true when the reply limit was exceeded. The buffer
    /// is drained in place so its allocation survives for the next parse chunk.
    fn handle_events(&mut self, events: &mut Vec<Event>, replies: &mut Vec<u8>) -> bool {
        let mut overflowed = false;
        for event in events.drain(..) {
            match event {
                Event::Title(title) => self.title = if title.trim().is_empty() { DEFAULT_TITLE.into() } else { title },
                Event::Bell => self.bells_rung = self.bells_rung.saturating_add(1),
                Event::Clipboard(text) => { if self.clipboard.len() < 4 && text.len() <= 65536 { self.clipboard.push(text); } },
                Event::Reply(bytes) if !overflowed => replies.extend_from_slice(&bytes),
                Event::Scroll { alternate, top, bottom, lines, history, to_history } =>
                    self.graphics.scroll(alternate, top as i32, bottom as i32, lines, to_history, history),
                Event::Resize { old_history, history, row_map, alternate_delta, rows, .. } => {
                    self.graphics.remap_main(&row_map, old_history, history);
                    self.graphics.delete_below_row(rows);
                    self.graphics.resize_alternate(alternate_delta, rows);
                },
                Event::ClearVisible { alternate, rows } => self.graphics.delete_visible(alternate, rows),
                Event::ClearHistory if !self.in_alt => self.graphics.delete_scrollback(),
                Event::Alternate(enabled) => {
                    self.graphics.cancel_pending();
                    if self.in_alt && !enabled { self.graphics.leave_alternate_screen(); }
                    self.in_alt = enabled;
                },
                Event::Reset => { self.graphics.reset(); self.program_status.clear(); self.in_alt = false; },
                _ => {},
            }
            if replies.len() > 65536 {
                replies.clear(); self.error = Some("terminal reply limit exceeded".into()); overflowed = true;
            }
        }
        overflowed
    }
    /// The snapshot as a parsed value with cells expanded to keyed objects (see
    /// [`expand_cell`]); the wire path builds and serializes around the model lock instead.
    #[cfg(test)]
    pub fn snapshot(&mut self, since: Option<u64>) -> Value {
        let mut snapshot: Value =
            serde_json::from_str(&self.snapshot_json(since, true).expect("snapshot serializes")).expect("snapshot is valid JSON");
        if let Some(cells) = snapshot.get_mut("cells").and_then(Value::as_array_mut) {
            for cell in cells {
                *cell = expand_cell(cell);
            }
        }
        snapshot
    }
    /// The snapshot JSON, serialized once from typed rows, under one lock. Test-only: the wire path in
    /// `Session::snapshot` splits build, serialization and commit so the PTY worker is not stalled by a
    /// multi-millisecond `serde_json::to_string`.
    #[cfg(test)]
    pub fn snapshot_json(&mut self, since: Option<u64>, compact: bool) -> Result<String, String> {
        self.snapshot_json_within(since, compact, MAX_SNAPSHOT_BYTES)
    }

    /// Advances the reported flags, clears the one-shot events this snapshot carried and records the row hashes
    /// it delivered. A build that was never sent consumes nothing, and a commit applied after newer input
    /// arrived only takes what its own build carried: clipboard entries beyond the sent count and bells rung
    /// after the build stay queued for the next snapshot.
    pub(crate) fn commit_snapshot(&mut self, commit: SnapshotCommit) {
        self.reported_transient = commit.transient;
        if commit.transient { self.transient_reports = self.transient_reports.wrapping_add(1); }
        self.reported_animating = commit.reported_animating;
        self.clipboard.drain(..commit.clipboard.min(self.clipboard.len()));
        self.bells_sent = commit.bells;
        // The hashes describe the rows the client actually received and carry the revision it now polls with, so
        // they stay a valid diff base even when the screen moved on while this snapshot serialized: the next
        // `since` poll compares against these hashes, not against the current revision.
        // A pre-resize build can still deliver its own events, but cannot certify cells that resize rewrote.
        self.sent = (!commit.crowded && commit.resize_epoch == self.resize_epoch).then_some(SentRows {
            revision: commit.revision,
            cols: commit.cols,
            hashes: commit.hashes,
            stamps: commit.stamps,
            appearance: commit.appearance,
            placeholders: commit.placeholders,
            links: commit.links,
        });
    }

    /// Drops the row hashes a client could diff against, so the next snapshot is a full one.
    pub(crate) fn forget_sent(&mut self) {
        self.sent = None;
    }

    pub(crate) fn discard_terminal_notifications(&mut self) {
        self.clipboard.clear();
        self.bells_sent = self.bells_rung;
    }

    /// Bells rung so far and bells the last delivered snapshot carried; equal means nothing is pending.
    #[cfg(test)]
    pub(crate) fn bell_counts(&self) -> (u64, u64) {
        (self.bells_rung, self.bells_sent)
    }

    #[cfg(test)]
    fn snapshot_json_within(&mut self, since: Option<u64>, compact: bool, max_bytes: usize) -> Result<String, String> {
        let Some((value, commit)) = self.build_snapshot(since, compact, true)? else {
            return Ok(UNCHANGED_SNAPSHOT.into());
        };
        let json = serde_json::to_string(&value).expect("snapshot fields serialize");
        if json.len() > max_bytes {
            // Fail before committing anything the client would never receive. `sent` is
            // dropped so the next poll sends a full snapshot rather than a diff against it.
            self.forget_sent();
            return Err("snapshot exceeds 8 MiB".into());
        }
        self.commit_snapshot(commit);
        Ok(json)
    }

    #[cfg(test)]
    pub(crate) fn build_snapshot(&mut self, since: Option<u64>, compact: bool, allow_shift: bool) -> Result<BuiltSnapshot, String> {
        self.build_snapshot_with(since, compact, allow_shift, false)
    }

    /// With `links_delta`, a partial snapshot carries only the link targets added since the
    /// snapshot it extends, and `links_base` says how many the client keeps in front of them.
    pub(crate) fn build_snapshot_with(
        &mut self,
        since: Option<u64>,
        compact: bool,
        allow_shift: bool,
        links_delta: bool,
    ) -> Result<BuiltSnapshot, String> {
        if self.exited { self.program_status.finish_work(); }
        // Animations and chrome expiry can change without any new terminal input.
        if self.graphics.tick(std::time::Instant::now()) {
            self.revision = self.revision.saturating_add(1);
        }
        let now = chrome::now_ms();
        let transient = self.chrome.transient_visible(now);
        // A finite animation parks without a new displayed frame, so `tick` reports
        // no change and the revision stays put; the transition still has to reach a
        // client polling with `since` equal to the revision it already holds.
        let animating = self.graphics.animating();
        if since == Some(self.revision)
            && self.clipboard.is_empty()
            && self.bells_rung == self.bells_sent
            && transient == self.reported_transient
            && animating == self.reported_animating
        {
            return Ok(None);
        }
        // The tracker sync above may drop a placement, so record the value this snapshot
        // actually carries. Commit it, along with `reported_transient`, only after the
        // snapshot builds: a failed build must not consume a transition the client never
        // received, or a later `since`-equal poll would answer `changed:false`.
        let reported_animating = self.graphics.animating();
        let search_ranges = self.visible_search_ranges();
        let search_cover = search_cover(&search_ranges);
        let active_mark = self.current_mark();
        let rows = self.size.rows;
        // Resolved once: the per-cell lookup and the appearance stamp must not rescan history per anchor.
        let screen = self.term.screen();
        let selection = screen.selection_range();
        // A row can repaint with its cells untouched: a palette change (OSC 4/10/11/12/104/110-112 or a
        // host theme), DECSCNM, a selection drag or a search mark move no cell generation. Everything
        // that can do that folds into one stamp, and rows are reused only while it is unchanged.
        let appearance = self.appearance_stamp(selection, &search_ranges, active_mark);
        let partial = self.sent.as_ref().is_some_and(|sent| {
            Some(sent.revision) == since && sent.cols == self.size.cols && sent.hashes.len() == rows
        });
        let stamps: Vec<RowStamp> = (0..rows)
            .map(|position| {
                screen.viewport_line(position).map_or(
                    RowStamp {
                        id: 0,
                        generation: 0,
                    },
                    |row| RowStamp {
                        id: row.id,
                        generation: row.generation,
                    },
                )
            })
            .collect();
        // Pass 1 hashes every row that is not certified unchanged, without allocating, to learn which
        // rows differ from the client's copy (the snapshot it was last sent, identified by `since`).
        // DECSCNM swaps every cell's colours, so it is part of every row's identity.
        let mut hashes = vec![mix(0xcbf2_9ce4_8422_2325_u64, u64::from(self.term.modes.reverse_video)); rows];
        // A row whose identity and generation still match the certified build, under the same appearance,
        // holds the same cells: its hash is reused and its cells are never read. A row that carried a
        // placeholder is always rescanned, because decoding its fragments also reads the graphics state.
        let mut rescan = vec![true; rows];
        if let Some(sent) = self.sent.as_ref().filter(|sent| {
            partial && sent.appearance == appearance && sent.stamps.len() == rows && sent.placeholders.len() == rows
        }) {
            // Selection and search marks depend on where a row is drawn. Only plain rows
            // can take a hash from another position, even when the appearance stamp matches.
            let delta = if selection.is_none() && self.find.is_none() {
                row_displacement(&stamps, &sent.stamps)
            } else {
                0
            };
            for (position, stamp) in stamps.iter().enumerate() {
                if stamp.id == 0 {
                    continue;
                }
                let source = if sent.stamps[position] == *stamp {
                    position
                } else if delta != 0
                    && let Some(source) = position.checked_add_signed(delta)
                    && sent.stamps.get(source) == Some(stamp)
                {
                    source
                } else {
                    continue;
                };
                if !sent.placeholders[source] {
                    hashes[position] = sent.hashes[source];
                    rescan[position] = false;
                }
            }
        }
        // Placeholder cells collected per visible row while hashing, so virtual
        // placements can be decoded into fragments after the pass.
        let mut placeholders: Vec<Vec<placeholder::Cell>> = vec![Vec::new(); rows];
        {
            let content = &self.term;
            let offset = screen.offset as i32;
            for position in 0..rows {
                if !rescan[position] {
                    continue;
                }
                let Some(row) = screen.viewport_line(position) else { continue };
                let line = position as i32 - offset;
                for (col, cell) in row.cells.iter().enumerate() {
                    let selected = screen.selected_in(selection, line, col);
                    let (searched, active) = search_marks(&search_cover, active_mark, position as i32, col, line);
                    // One presentation read per cell: the packed form unpacks its colours on
                    // every call, and the hash, the glyph checks and the row text all need it.
                    let style = cell.style();
                    let mut hash = mix(hashes[position], u64::from(cell.ch) | (u64::from(style.attrs) | u64::from(style.underline) << 8 | u64::from(cell.width()) << 16) << 32);
                    hash = mix(hash, pack(resolve(style.fg, &content.palette)) << 32 | pack(resolve(style.bg, &content.palette)));
                    hash = mix(hash, u64::from(selected) | u64::from(searched) << 1 | u64::from(active) << 2);
                    if !cell.combining().is_empty() {
                        for ch in cell.combining() {
                            hash = mix(hash, u64::from(*ch));
                        }
                    }
                    if let Some(link) = cell.link_uri() {
                        for byte in link.bytes() {
                            hash = mix(hash, u64::from(byte));
                        }
                    }
                    if let Some(color) = style.underline_color {
                        hash = mix(hash, pack(resolve(color, &content.palette)) | 1 << 40);
                    }
                    if cell.ch == placeholder::PLACEHOLDER && placeholder::color_id(style.fg) != 0 {
                        placeholders[position].push(placeholder::Cell {
                            col,
                            low: placeholder::color_id(style.fg),
                            placement: style.underline_color.map_or(0, placeholder::color_id),
                            marks: placeholder::marks(cell.combining()),
                        });
                    }
                    hashes[position] = hash;
                }
            }
        }
        let mut dirty: Vec<bool> = match (&self.sent, partial) {
            (Some(sent), true) => (0..rows).map(|r| sent.hashes[r] != hashes[r]).collect(),
            _ => vec![true; rows],
        };
        // Streaming output scrolls the screen, which changes every row's hash and would send the whole
        // screen as a full snapshot every frame. When most rows changed, try the baseline shifted up by
        // the distance the screen actually moved: the rows that merely moved keep their content, so only
        // the new bottom rows (and any genuinely changed row) are dirty.
        let mut changed = dirty.iter().filter(|changed| **changed).count();
        let mut shift = None;
        // Shifts change the meaning of dirty rows; older schema-1 clients must explicitly opt in.
        if allow_shift && partial && changed > rows / 2
            && let Some(sent) = self.sent.as_ref()
            && let Some(k) = scroll_shift(&hashes, &sent.hashes)
        {
            let shifted: Vec<bool> = (0..rows).map(|r| r + k >= rows || hashes[r] != sent.hashes[r + k]).collect();
            let rows_dirty = shifted.iter().filter(|changed| **changed).count();
            // Only when the shifted comparison is clearly cheaper than the direct one.
            if rows_dirty < changed {
                dirty = shifted;
                changed = rows_dirty;
                shift = Some(k);
            }
        }
        // When every row changed a partial buys nothing, and a full snapshot also rebuilds the link table.
        let mut partial = partial && changed < rows;
        if !partial {
            dirty.fill(true);
            shift = None;
        }
        let content = &self.term;
        // Blank cells that match the host's clear colour carry nothing beyond `lines`.
        let base_background = { let rgb = content.palette.base_background(); [(rgb >> 16) as u8, (rgb >> 8) as u8, rgb as u8] };
        let mut cells = Vec::new();
        // A partial snapshot extends the retained table so unchanged rows keep valid indices. When the
        // dirty rows alone would push it past MAX_LINKS no partial table can index the screen, so rebuild
        // the whole snapshot instead: every row is dirty and the table is rebuilt from scratch.
        // Each dirty cell can add at most one target. Skip the preflight if they all fit.
        let capacity = MAX_LINKS - self.links.len();
        if partial && changed * self.size.cols > capacity {
            let mut fresh: Vec<&str> = Vec::new();
            let mut overflow = false;
            // A run of cells under one target shares one allocation: check it once per run.
            let mut last = None;
            'rows: for (position, changed) in dirty.iter().enumerate().take(rows) {
                if !*changed { continue; }
                let Some(row) = screen.viewport_line(position) else { continue };
                for cell in &row.cells {
                    let Some(link) = cell.link_uri() else { continue };
                    if last.replace(link_key(link)) == Some(link_key(link))
                        || !link_target_usable(link)
                        || self.links.iter().any(|known| known.as_str() == link)
                        || fresh.contains(&link)
                    {
                        continue;
                    }
                    if fresh.len() >= capacity {
                        overflow = true;
                        break 'rows;
                    }
                    fresh.push(link);
                }
            }
            if overflow {
                dirty.fill(true);
                shift = None;
                partial = false;
            }
        }
        // OSC 8 targets are deduplicated into a bounded table; cells reference them by index.
        // A full snapshot rebuilds it; a partial one extends it so unchanged rows stay valid.
        let mut links: Vec<String> = if partial { std::mem::take(&mut self.links) } else { Vec::new() };
        // A partial extends the snapshot `sent` describes, so the client holds exactly that many.
        let links_base = if links_delta && partial { self.sent.as_ref().map(|sent| sent.links.min(links.len())) } else { None };
        let mut link_memo = LinkMemo::default();
        let dirty_rows: Vec<usize> = (0..rows).filter(|r| dirty[*r]).collect();
        // Every partial snapshot describes the whole visible screen, independent of dirty rows or shift.
        let wrapped: Vec<usize> = (0..rows)
            .filter(|&position| screen.viewport_line(position).is_some_and(|row| row.wrapped))
            .collect();
        let wrap_padding = wrapped.iter().copied()
            .filter(|&position| screen.viewport_line(position).is_some_and(|row| row.trailing_padding()))
            .collect();
        let mut lines = Vec::with_capacity(dirty_rows.len());
        // Only dirty rows reach the emitter: a partial snapshot with one changed row reads one row,
        // not the whole grid. A reused row keeps its glyphs, hyperlinks and line on the client.
        let offset = screen.offset as i32;
        for &position in &dirty_rows {
            let mut text = String::with_capacity(self.size.cols);
            let Some(visible) = screen.viewport_line(position) else {
                lines.push(text);
                continue;
            };
            let line = position as i32 - offset;
            let row = position as i32;
            for (col, cell) in visible.cells.iter().enumerate() {
                let style = cell.style();
                let width = cell.width();
                let spacer = width == 0;
                let hidden = style.attrs & cell::INVISIBLE != 0;
                // A placeholder cell is an image slot; its glyph and marks stay blank
                // so only the decoded fragment is drawn.
                let slot = cell.ch == placeholder::PLACEHOLDER
                    && placeholder::color_id(style.fg) != 0
                    && placeholders[position]
                        .binary_search_by_key(&col, |entry| entry.col)
                        .is_ok();
                let mut fg = resolve(style.fg, &content.palette);
                let mut bg = resolve(style.bg, &content.palette);
                if (style.attrs & cell::INVERSE != 0) != content.modes.reverse_video {
                    std::mem::swap(&mut fg, &mut bg);
                }
                if style.attrs & cell::FAINT != 0 {
                    fg = fg.map(|v| (v as f32 * 0.65) as u8);
                }
                let selected = screen.selected_in(selection, line, col);
                let (searched, active) = search_marks(&search_cover, active_mark, row, col, line);
                // Spacers and image slots draw no glyph of their own. Hidden cells occupy
                // a space in the line, without any of the original combining marks.
                let glyph = if spacer || slot {
                    CellText::Text(Box::default())
                } else {
                    let ch = if hidden { ' ' } else { cell.ch };
                    let start = text.len();
                    text.push(ch);
                    if hidden || cell.combining().is_empty() {
                        CellText::Scalar(ch)
                    } else {
                        text.extend(cell.combining());
                        CellText::Text(text[start..].into())
                    }
                };
                // Blank cells that draw as the clear colour carry no information beyond `lines`;
                // skipping them shrinks a quiet screen's snapshot by more than 90%.
                if style.attrs == 0 && style.underline == 0 && width == 1
                    && cell.ch == ' '
                    && cell.combining().is_empty()
                    && !selected
                    && !searched
                    && !active
                    && bg == base_background
                    && cell.link_uri().is_none()
                    && style.underline_color.is_none()
                {
                    continue;
                }
                let ustyle = (style.underline != 0).then_some(style.underline);
                let flag = |set: bool, bit: u16| if set { bit } else { 0 };
                let attrs = flag(style.attrs & cell::BOLD != 0, ATTR_BOLD)
                    | flag(style.attrs & cell::ITALIC != 0, ATTR_ITALIC)
                    | flag(style.underline != 0, ATTR_UNDERLINE)
                    | flag(selected, ATTR_SELECTED)
                    | flag(searched, ATTR_SEARCH)
                    | flag(active, ATTR_ACTIVE_SEARCH)
                    | flag(width == 2, ATTR_WIDE)
                    | flag(style.attrs & cell::STRIKE != 0, ATTR_STRIKE)
                    | u16::from(ustyle.unwrap_or(0)) << ATTR_USTYLE_SHIFT;
                cells.push(CellOut {
                    compact,
                    row,
                    col,
                    text: glyph,
                    fg,
                    bg,
                    attrs,
                    ucolor: ustyle.and(style.underline_color).map(|color| resolve(color, &content.palette)),
                    link: cell.link_uri().and_then(|link| link_memo.index(&mut links, link)),
                });
            }
            lines.push(text);
        }
        let alternate = content.modes.alternate;
        // Drawn placements are bounded by the graphics limits, not cut here.
        let mut images: Vec<Value> = self
            .graphics
            .drawn(alternate)
            .iter()
            .filter_map(|p| {
                let image = self.graphics.images.get(&p.image)?;
                let row = p.line + content.screen().offset as i32;
                if row + p.rows as i32 <= 0 || row >= self.size.rows as i32 {
                    return None;
                }
                Some(json!({"id": p.image, "gen": image.generation, "w": image.width, "h": image.height,
                    "row": row, "col": p.col, "cols": p.cols, "rows": p.rows, "z": p.z,
                    "sx": p.src_x, "sy": p.src_y, "sw": p.src_w, "sh": p.src_h,
                    "ox": p.off_x, "oy": p.off_y}))
            })
            .collect();
        // Placeholder rows of virtual placements decode into fragment entries;
        // the bound keeps a hostile screen from bloating the snapshot. Going over
        // it is an error, never a silent omission of visible images.
        let cell_px = if self.cell_px.0 > 0 { self.cell_px } else { (8, 16) };
        let mut fragments = 0usize;
        let mut over_cap = false;
        for (row, cells) in placeholders.iter().enumerate() {
            if cells.is_empty() { continue; }
            let mut resolve = |image: u32, placement: u32| -> Option<placeholder::Grid> {
                let placed = self.graphics.virtual_placement(image, placement, alternate)?;
                let data = self.graphics.images.get(&image)?;
                Some(placeholder::Grid {
                    cols: placed.cols,
                    rows: placed.rows,
                    image_w: data.width,
                    image_h: data.height,
                })
            };
            for (fragment, placement) in placeholder::decode_row(row, cells, cell_px, &mut resolve) {
                if fragments >= MAX_FRAGMENTS { over_cap = true; break; }
                let (Some(placed), Some(data)) =
                    (self.graphics.virtual_placement(fragment.image, placement, alternate), self.graphics.images.get(&fragment.image))
                else {
                    // decode_row just resolved this fragment with the same lookups, so
                    // failing here is an internal inconsistency, not a benign omission:
                    // fail closed rather than silently dropping a visible image.
                    if partial { self.links = links; }
                    return Err("placeholder fragment no longer resolves".into());
                };
                images.push(json!({"id": fragment.image, "gen": data.generation, "w": data.width, "h": data.height,
                    "row": fragment.row, "col": fragment.col, "cols": fragment.cols, "rows": 1, "z": placed.z,
                    "sx": fragment.sx, "sy": fragment.sy, "sw": fragment.sw, "sh": fragment.sh,
                    "ox": fragment.ox, "oy": fragment.oy, "dw": fragment.dw, "dh": fragment.dh}));
                fragments += 1;
            }
            if over_cap { break; }
        }
        if over_cap {
            // Restore the partially borrowed link table so a retry (or a smaller
            // screen) still serializes unchanged rows correctly.
            if partial { self.links = links; }
            return Err(format!("placeholder fragments exceed the {MAX_FRAGMENTS} per-snapshot limit"));
        }
        let cursor_row = content.cursor().row as i32 + content.screen().offset as i32;
        let cursor_visible =
            content.modes.cursor_visible && content.screen().offset == 0;
        // A crowded link table is rebuilt by the next full snapshot instead of growing without
        // bound. The table is cloned, not borrowed, so the caller can serialize after the lock.
        let crowded = partial && links.len() > MAX_LINKS / 2;
        let value = SnapshotOut {
            changed: true,
            revision: self.revision,
            cols: self.size.cols,
            rows: self.size.rows,
            title: self.title.clone(),
            cells,
            cells_binary: None,
            lines,
            wrapped,
            wrap_padding,
            links: links[links_base.unwrap_or(0)..].to_vec(),
            links_base,
            images,
            animating: reported_animating,
            cursor: CursorOut { row: cursor_row, col: content.cursor().col, visible: cursor_visible },
            bracketed_paste: content.modes.bracketed_paste,
            app_cursor: content.modes.app_cursor,
            backarrow_key: content.modes.backarrow_key,
            mouse_mode: content.modes.mouse_click || content.modes.mouse_drag || content.modes.mouse_motion,
            mouse_sgr: content.modes.mouse_sgr,
            mouse_drag: content.modes.mouse_drag || content.modes.mouse_motion,
            mouse_motion: content.modes.mouse_motion,
            focus_reporting: content.modes.focus_reporting,
            alternate: content.modes.alternate,
            alternate_scroll: content.modes.alternate_scroll,
            kitty_flags: content.keyboard_flags(),
            offset: content.screen().offset,
            history: self.term.screen().history.len(),
            // Copied, not taken: an oversized snapshot below is discarded, and these one-shot
            // events must survive for the next poll instead of vanishing with it. The commit
            // records the same counts, so a later commit drains only what this snapshot carried.
            clipboard: self.clipboard.clone(),
            bell: self.bells_rung != self.bells_sent,
            error: self.error.clone(),
            exited: self.exited,
            exit_code: self.exit_code,
            chrome: self.chrome.to_json(now),
            shell: self.shell.summary(),
            control: self.control.summary(),
            program_status: self.program_status.to_json(),
            partial: partial.then_some(true),
            dirty: partial.then_some(dirty_rows),
            shift,
        };
        self.links = links;
        let placeholder_rows: Vec<bool> = placeholders.iter().map(|cells| !cells.is_empty()).collect();
        // Test-only: visible cells this snapshot's hash pass actually read. A row certified unchanged
        // contributes none, which is what makes the fast path observable instead of assumed.
        #[cfg(test)]
        let scanned = (0..rows)
            .filter(|position| rescan[*position])
            .filter_map(|position| content.screen().viewport_line(position).map(|row| row.cells.len()))
            .sum::<usize>();
        // Test-only: no production build pays for the tally, and the placeholder binding keeps
        // clippy's `let_unit_value` quiet on the assignment it replaces.
        #[cfg(test)]
        let _previous_tally = std::mem::replace(&mut self.scanned_cells, scanned);
        Ok(Some((
            value,
            SnapshotCommit {
                resize_epoch: self.resize_epoch,
                transient,
                reported_animating,
                clipboard: self.clipboard.len(),
                bells: self.bells_rung,
                revision: self.revision,
                cols: self.size.cols,
                hashes,
                stamps,
                appearance,
                placeholders: placeholder_rows,
                crowded,
                links: self.links.len(),
            },
        )))
    }
    /// The state that repaints a row without moving its content generation. Rows are reused only
    /// while this is unchanged, so anything uncertain here costs a rescan, never a stale frame.
    fn appearance_stamp(&self, selection: Option<(Position, Position)>, search_ranges: &[Vec<(usize, usize)>], active: Option<(i32, usize, usize)>) -> u64 {
        // DECSCNM swaps every cell's colours and the geometry decides which row a position holds.
        let mut stamp = mix(0x9e37_79b9_7f4a_7c15, u64::from(self.term.modes.reverse_video));
        stamp = mix(stamp, (self.term.cols() as u64) << 32 | self.term.rows() as u64);
        stamp = mix(stamp, palette_stamp(&self.term.palette));
        // A selection drag or a search step repaints rows whose generation never moves.
        match selection {
            Some((start, end)) => {
                stamp = mix(stamp, 1);
                // Selection anchors are history indices. The same range can cover a
                // different stationary row when a scroll region adds history above it.
                let screen = self.term.screen();
                stamp = mix(stamp, (screen.history.len() - screen.offset) as u64);
                stamp = mix(stamp, start.row as u64);
                stamp = mix(stamp, start.col as u64);
                stamp = mix(stamp, end.row as u64);
                stamp = mix(stamp, end.col as u64);
            }
            None => stamp = mix(stamp, 0),
        }
        match active {
            Some((line, start, end)) => {
                stamp = mix(stamp, 1);
                // The active line is relative to the live screen, not the viewport.
                stamp = mix(stamp, self.term.screen().offset as u64);
                stamp = mix(stamp, line as u64);
                stamp = mix(stamp, start as u64);
                stamp = mix(stamp, end as u64);
            }
            None => stamp = mix(stamp, 0),
        }
        stamp = mix(stamp, search_ranges.len() as u64);
        for spans in search_ranges {
            stamp = mix(stamp, spans.len() as u64);
            for (start, end) in spans {
                stamp = mix(stamp, *start as u64);
                stamp = mix(stamp, *end as u64);
            }
        }
        // Placeholder fragments are decoded per cell pixel.
        stamp = mix(stamp, u64::from(self.cell_px.0) << 32 | u64::from(self.cell_px.1));
        stamp
    }
}

/// Every colour a cell can resolve through, so an OSC 4/10/11/12/104/110-112 or host theme change
/// invalidates the row certificate even though no row generation moved. The palette is small
/// (259 slots), and this runs once per snapshot rather than once per cell.
fn palette_stamp(palette: &Palette) -> u64 {
    let mut stamp = mix(0xcbf2_9ce4_8422_2325, u64::from(palette.resolve(Color::Foreground)));
    stamp = mix(stamp, u64::from(palette.resolve(Color::Background)));
    stamp = mix(stamp, u64::from(palette.base_background()));
    stamp = mix(stamp, palette.cursor().map_or(u64::MAX, u64::from));
    for index in 0..=u8::MAX {
        stamp = mix(stamp, u64::from(palette.resolve(Color::Indexed(index))));
    }
    stamp
}

/// Each visible row's searched columns, so the per-cell lookup is an index: scanning the row's spans for
/// every cell made a screen dense with hits quadratic in its width, twice per snapshot.
fn search_cover(ranges: &[Vec<(usize, usize)>]) -> Vec<Vec<bool>> {
    ranges
        .iter()
        .map(|spans| {
            let width = spans.iter().map(|(_, end)| *end).max().unwrap_or(0);
            let mut cover = vec![false; width];
            for (start, end) in spans {
                cover[*start..*end].fill(true);
            }
            cover
        })
        .collect()
}
fn search_marks(cover: &[Vec<bool>], active: Option<(i32, usize, usize)>, row: i32, col: usize, line: i32) -> (bool, bool) {
    let Some(columns) = usize::try_from(row).ok().and_then(|row| cover.get(row)) else { return (false, false) };
    let searched = columns.get(col).copied().unwrap_or(false);
    let active = active.is_some_and(|(mark_line, start, end)| line == mark_line && col >= start && col < end);
    (searched, active)
}
struct LineText {
    row_id: u64,
    generation: u64,
    text: String,
    /// Byte offset of each glyph, its column, and how many columns it occupies.
    glyphs: Vec<(usize, usize, usize)>,
}
struct MatchSpan {
    start_byte: usize,
    end_byte: usize,
    col: usize,
    end_col: usize,
}
/// The cell characters a person sees on one grid line (primary plus zero-width).
fn line_text(term: &Terminal, line: i32) -> Option<LineText> {
    let row = term.screen().line(line)?;
    let mut text = String::new();
    let mut glyphs = Vec::new();
    push_row_text(row, term.cols(), &mut text, Some(&mut glyphs));
    Some(LineText { row_id: row.id, generation: row.generation, text, glyphs })
}
/// Appends `row`'s visible text to `text` and, when given, each glyph's byte offset, column and width.
#[inline(always)]
fn push_row_text(row: &akitty_vt::screen::Row, cols: usize, text: &mut String, mut glyphs: Option<&mut Vec<(usize, usize, usize)>>) {
    let limit = row.used().min(cols);
    for (col, cell) in row.cells[..limit].iter().enumerate() {
        let cell_width = cell.width();
        if cell_width == 0 {
            continue;
        }
        if let Some(glyphs) = glyphs.as_deref_mut() {
            glyphs.push((text.len(), col, if cell_width == 2 { 2 } else { 1 }));
        }
        text.push(cell.ch);
        text.extend(cell.combining());
    }
}
/// Whether `line`'s text (as `line_text` builds it) contains `query`. A whole-history find
/// mostly misses, so this builds only the text, into one reused buffer.
fn line_contains(term: &Terminal, line: i32, query: &str) -> bool {
    thread_local! {
        static TEXT: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
    }
    let Some(row) = term.screen().line(line) else { return false };
    TEXT.with_borrow_mut(|text| {
        text.clear();
        push_row_text(row, term.cols(), text, None);
        let found = text.contains(query);
        // Keep one wide row's worth, not the largest ever seen.
        if text.capacity() > 16 * 1024 {
            *text = String::new();
        }
        found
    })
}
fn match_spans(line: &LineText, query: &str) -> Vec<MatchSpan> {
    if query.is_empty() { return Vec::new(); }
    let mut found = Vec::new();
    let mut from = 0usize;
    while from < line.text.len() {
        let Some(pos) = line.text[from..].find(query) else { break };
        let start = from + pos;
        let end = start + query.len();
        // Glyph offsets strictly increase, so the glyph holding a byte is found by bisection: a line full
        // of one-character hits would otherwise scan back from the line end once per hit.
        let start_glyph = line.glyphs[..line.glyphs.partition_point(|glyph| glyph.0 <= start)].last();
        let end_glyph = line.glyphs[..line.glyphs.partition_point(|glyph| glyph.0 < end)].last();
        if let (Some((_, col, _)), Some((_, end_col, width))) = (start_glyph, end_glyph) {
            found.push(MatchSpan { start_byte: start, end_byte: end, col: *col, end_col: end_col + width });
        }
        if end <= from { break; }
        from = end;
    }
    found
}
/// At most 160 characters, keeping the hit on screen. An ellipsis replaces a cut end.
fn display_snippet(text: &str, start: usize, end: usize) -> String {
    let end = end.min(text.len());
    let start = start.min(end);
    let visible_len = text.trim_end().len().max(end);
    let text = &text[..visible_len];
    let chars: Vec<usize> = text.char_indices().map(|(index, _)| index).collect();
    const MAX: usize = 160;
    if chars.len() <= MAX { return text.to_string(); }
    let at = chars.iter().position(|index| *index >= start).unwrap_or(0);
    let mut lo = at.saturating_sub(40);
    let mut hi = (lo + MAX).min(chars.len());
    if hi - lo < MAX { lo = hi.saturating_sub(MAX); }
    let lead = lo > 0;
    let trail = hi < chars.len();
    let budget = MAX - usize::from(lead) - usize::from(trail);
    if hi - lo > budget {
        if at - lo > budget { lo = at.saturating_sub(budget / 2); }
        hi = (lo + budget).min(chars.len());
        lo = hi.saturating_sub(budget);
    }
    let byte_lo = chars[lo];
    let byte_hi = if hi >= chars.len() { text.len() } else { chars[hi] };
    let mut snippet = String::new();
    if lo > 0 { snippet.push('…'); }
    snippet.push_str(&text[byte_lo..byte_hi]);
    if hi < chars.len() { snippet.push('…'); }
    snippet
}
/// Literal hits on one grid line: `(start_col, end_col)` with `end_col` exclusive.
fn line_matches(term: &Terminal, line: i32, query: &str) -> Vec<(usize, usize)> {
    if !line_contains(term, line, query) {
        return Vec::new();
    }
    line_text(term, line)
        .map(|line| match_spans(&line, query).into_iter().map(|span| (span.col, span.end_col)).collect())
        .unwrap_or_default()
}
fn first_match(term: &Terminal, query: &str, top: i32, bottom: i32) -> Option<(i32, usize, usize)> {
    if top > bottom { return None; }
    (top..=bottom).find_map(|line| line_matches(term, line, query).into_iter().next().map(|(start, end)| (line, start, end)))
}
fn last_match(term: &Terminal, query: &str, top: i32, bottom: i32) -> Option<(i32, usize, usize)> {
    if top > bottom { return None; }
    (top..=bottom).rev().find_map(|line| line_matches(term, line, query).into_iter().next_back().map(|(start, end)| (line, start, end)))
}
fn next_match(term: &Terminal, query: &str, line: i32, col: usize, top: i32, bottom: i32) -> Option<(i32, usize, usize)> {
    if (top..=bottom).contains(&line)
        && let Some((start, end)) = line_matches(term, line, query).into_iter().find(|(start, _)| *start > col)
    {
        return Some((line, start, end));
    }
    first_match(term, query, line.saturating_add(1).max(top), bottom)
}
fn previous_match(term: &Terminal, query: &str, line: i32, col: usize, top: i32, bottom: i32) -> Option<(i32, usize, usize)> {
    if (top..=bottom).contains(&line)
        && let Some((start, end)) = line_matches(term, line, query).into_iter().rev().find(|(start, _)| *start < col)
    {
        return Some((line, start, end));
    }
    last_match(term, query, top, line.saturating_sub(1).min(bottom))
}

/// Cheap order-dependent 64-bit mixing for row signatures; a collision only delays one row's repaint.
#[inline]
fn mix(hash: u64, value: u64) -> u64 {
    (hash ^ value).wrapping_mul(0x0000_0100_0000_01b3).rotate_left(23)
}
#[inline]
fn pack(rgb: [u8; 3]) -> u64 {
    u64::from(rgb[0]) << 16 | u64::from(rgb[1]) << 8 | u64::from(rgb[2])
}
/// A positional wire cell as a keyed object, the way the Swift client decodes it:
/// colours as RGB arrays, every flag present, optional fields only when set.
#[cfg(test)]
fn expand_cell(cell: &Value) -> Value {
    let rgb = |v: &Value| v.as_u64().map(|c| json!([c >> 16 & 255, c >> 8 & 255, c & 255]));
    let attrs = cell[5].as_u64().unwrap() as u16;
    let mut out = json!({"row": cell[0], "col": cell[1], "text": cell[2], "fg": rgb(&cell[3]), "bg": rgb(&cell[4]),
        "bold": attrs & ATTR_BOLD != 0, "italic": attrs & ATTR_ITALIC != 0, "underline": attrs & ATTR_UNDERLINE != 0,
        "selected": attrs & ATTR_SELECTED != 0, "wide": attrs & ATTR_WIDE != 0});
    let fields = out.as_object_mut().unwrap();
    if attrs >> ATTR_USTYLE_SHIFT != 0 {
        fields.insert("ustyle".into(), json!(attrs >> ATTR_USTYLE_SHIFT));
    }
    if let Some(color) = cell.get(6).and_then(rgb) {
        fields.insert("ucolor".into(), color);
    }
    if attrs & ATTR_STRIKE != 0 {
        fields.insert("strike".into(), json!(true));
    }
    if attrs & ATTR_SEARCH != 0 {
        fields.insert("search".into(), json!(true));
    }
    if attrs & ATTR_ACTIVE_SEARCH != 0 {
        fields.insert("active_search".into(), json!(true));
    }
    if let Some(link) = cell.get(7) {
        fields.insert("link".into(), link.clone());
    }
    out
}
/// A host colour theme. Values are 0xRRGGBB; `ansi` sets the first 16 indexed colours in order.
#[derive(Clone, Debug, Default)]
pub struct Theme {
    pub foreground: Option<u32>,
    pub background: Option<u32>,
    pub cursor: Option<u32>,
    pub ansi: Vec<u32>,
}
const MAX_LINKS: usize = 256;
/// Shift candidates scored per snapshot when detecting a scrolled screen. Candidates come from where the
/// first few rows' hashes appear in the baseline, so a screen of repeated identical rows can offer many;
/// bounding them keeps detection at a few row scans instead of a quadratic search.
const MAX_SHIFT_CANDIDATES: usize = 8;
/// Anchor rows used to seed shift candidates. More than one so a redrawn top row (a clock in a status
/// line, a tmux/screen bar, a prompt) does not hide the scroll the rows below it still show.
const SHIFT_ANCHOR_ROWS: usize = 4;
/// Guess where a moved row came from, probing a bounded number of anchors in either
/// direction. Each reuse still checks the exact source stamp. A miss costs a rescan.
/// The wire shift is decided separately, by comparing the resulting content hashes.
fn row_displacement(current: &[RowStamp], sent: &[RowStamp]) -> isize {
    let moved = current
        .iter()
        .zip(sent)
        .enumerate()
        .filter(|(_, (now, old))| now.id != old.id);
    for (position, (now, old)) in moved.take(SHIFT_ANCHOR_ROWS) {
        if let Some(source) = sent.iter().position(|stamp| stamp == now) {
            return source as isize - position as isize;
        }
        if let Some(destination) = current.iter().position(|stamp| stamp == old) {
            return position as isize - destination as isize;
        }
    }
    0
}
/// The row distance `k` the screen most likely scrolled up by: the candidate whose rows of `hashes` best
/// match `sent` shifted by `k`. Rows with no baseline counterpart (the bottom `k`) are not matches. A shift
/// must reuse at least half the screen, so a partial built from it is always worth sending.
fn scroll_shift(hashes: &[u64], sent: &[u64]) -> Option<usize> {
    let rows = hashes.len();
    if rows < 3 || sent.len() != rows { return None; }
    let floor = rows.div_ceil(2);
    let mut candidates: Vec<usize> = Vec::new();
    // Row `a` of the new screen holds baseline row `a + k`; anchor on the first few rows so the top one
    // changing does not leave the scroll undetected.
    for a in 0..rows.min(SHIFT_ANCHOR_ROWS) {
        for k in 1..rows - a {
            if sent[a + k] != hashes[a] || candidates.contains(&k) { continue; }
            if candidates.len() == MAX_SHIFT_CANDIDATES { break; }
            candidates.push(k);
        }
        if candidates.len() == MAX_SHIFT_CANDIDATES { break; }
    }
    let mut best: Option<(usize, usize)> = None;
    for k in candidates {
        let matches = (0..rows - k).filter(|r| hashes[*r] == sent[r + k]).count();
        if matches >= floor && best.is_none_or(|(best, _)| matches > best) { best = Some((matches, k)); }
    }
    best.map(|(_, k)| k)
}
/// Largest serialized snapshot; leaves room for the response envelope inside the 8 MiB ABI limit.
pub(crate) const MAX_SNAPSHOT_BYTES: usize = 8 * 1_048_576 - 256;
const MAX_LINK_BYTES: usize = 2048;
/// Placeholder fragments per snapshot; rows already cap cells at 32,768.
const MAX_FRAGMENTS: usize = 4096;
/// Whether a hyperlink target is eligible for the table (it may still hit the MAX_LINKS cap).
fn link_target_usable(uri: &str) -> bool {
    !uri.is_empty() && uri.len() <= MAX_LINK_BYTES && !uri.chars().any(char::is_control)
}
/// A target's identity within one snapshot build: the cells of one OSC 8 run share an `Arc`, and the
/// borrowed screen keeps every target alive, so equal keys always name equal strings.
fn link_key(uri: &str) -> (usize, usize) {
    (uri.as_ptr() as usize, uri.len())
}
/// Remembers the last target interned. A hyperlinked listing puts dozens of consecutive cells under one
/// target, and each would otherwise rescan the table and recheck the target's bytes.
#[derive(Default)]
struct LinkMemo {
    last: Option<((usize, usize), Option<usize>)>,
}
impl LinkMemo {
    fn index(&mut self, links: &mut Vec<String>, uri: &str) -> Option<usize> {
        let key = link_key(uri);
        if let Some((seen, index)) = self.last && seen == key {
            return index;
        }
        let index = link_index(links, uri);
        self.last = Some((key, index));
        index
    }
}
/// Interns a hyperlink target; oversized, control-bearing or excess targets are dropped.
fn link_index(links: &mut Vec<String>, uri: &str) -> Option<usize> {
    if !link_target_usable(uri) {
        return None;
    }
    if let Some(index) = links.iter().position(|known| known == uri) {
        return Some(index);
    }
    if links.len() >= MAX_LINKS {
        return None;
    }
    links.push(uri.to_owned());
    Some(links.len() - 1)
}
fn resolve(color: Color, colors: &Palette) -> [u8; 3] {
    let rgb = colors.resolve(color);
    [(rgb >> 16) as u8, (rgb >> 8) as u8, rgb as u8]
}
fn clock_origin() -> Instant { *CLOCK.get_or_init(Instant::now) }
static CLOCK: OnceLock<Instant> = OnceLock::new();
fn clock_ms() -> u64 { clock_origin().elapsed().as_millis().min(u128::from(u64::MAX)) as u64 }

#[cfg(test)]
mod tests {

    #[test]
    fn synchronized_expiry_returns_buffered_query_replies_once() {
        let mut model = super::Model::new(super::Size::validate(20, 4).unwrap(), 100);
        assert!(model.feed(b"\x1b[?2026h\x1b[6n").is_empty());
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert_eq!(model.expire_sync(), b"\x1b[1;1R");
        assert!(model.expire_sync().is_empty());
    }
    use super::*;
    #[test]
    fn the_unfiltered_prefix_is_what_both_filters_pass_unchanged() {
        use crate::graphics::{ApcFilter, Segment};
        const ALPHABET: &[u8] = b"a\x1b]_[16t\x07\\\x18";
        // What the model does with a run: the chrome filter first, then the graphics filter over
        // each chrome pass segment, in order. Segments are comparable values (parser bytes,
        // shell, document, program status, graphics, cell-size query), adjacent parser bytes merged.
        fn pipeline(chrome: &mut ChromeFilter, apc: &mut ApcFilter, bytes: &[u8], out: &mut Vec<(u8, Vec<u8>)>) {
            for segment in chrome.feed(bytes) {
                match segment {
                    ChromeSegment::Pass(data) => {
                        for segment in apc.feed(&data) {
                            match segment {
                                Segment::Pass(data) => push_segment(out, 0, data),
                                Segment::Apc(data) => push_segment(out, 4, data),
                                Segment::CellSizeQuery => push_segment(out, 5, Vec::new()),
                            }
                        }
                    }
                    ChromeSegment::Shell(data) => push_segment(out, 1, data),
                    ChromeSegment::Document(data) => push_segment(out, 2, data),
                    ChromeSegment::ProgramStatus(data) => push_segment(out, 3, data),
                }
            }
        }
        fn push_segment(out: &mut Vec<(u8, Vec<u8>)>, tag: u8, data: Vec<u8>) {
            match out.last_mut() {
                Some((0, last)) if tag == 0 => last.extend_from_slice(&data),
                _ if tag == 0 && data.is_empty() => {}
                _ => out.push((tag, data)),
            }
        }
        // Handing the prefix to the parser and starting both filters between sequences at the
        // rest must be indistinguishable from filtering the whole run: the same segments in the
        // same order, and the same filter states afterwards.
        fn check(bytes: &[u8], whole: &mut usize) {
            let plain = unfiltered_prefix(bytes);
            assert!(plain == bytes.len() || bytes[plain] == 0x1b, "the prefix stops only at an escape: {bytes:?}");
            let (head, rest) = bytes.split_at(plain);
            let (mut chrome, mut apc) = (ChromeFilter::default(), ApcFilter::default());
            let mut filtered = Vec::new();
            pipeline(&mut chrome, &mut apc, bytes, &mut filtered);
            let (mut fresh_chrome, mut fresh_apc) = (ChromeFilter::default(), ApcFilter::default());
            let mut split = Vec::new();
            push_segment(&mut split, 0, head.to_vec());
            pipeline(&mut fresh_chrome, &mut fresh_apc, rest, &mut split);
            assert_eq!(split, filtered, "{bytes:?}");
            assert_eq!((fresh_chrome.is_ground(), fresh_apc.is_ground()), (chrome.is_ground(), apc.is_ground()), "{bytes:?}");
            // The scan never accepts a whole run either filter's own check would refuse.
            if plain == bytes.len() {
                assert!(ChromeFilter::default().passes_through(bytes) && ApcFilter::default().passes_through(bytes), "{bytes:?}");
                *whole += 1;
            }
        }
        fn walk(current: &mut Vec<u8>, depth: usize, whole: &mut usize) {
            check(current, whole);
            if depth == 0 { return; }
            for &byte in ALPHABET {
                current.push(byte);
                walk(current, depth - 1, whole);
                current.pop();
            }
        }
        let mut whole = 0;
        walk(&mut Vec::new(), 5, &mut whole);
        assert!(whole > 1000, "escape-bearing runs must be accepted whole, got {whole}");
        // A cell-size query prefix interrupted by a sequence the chrome filter removes, keeps or
        // holds, then the rest of the query: the graphics filter sees the prefix joined to it.
        for text in [&b""[..], b"x"] {
            for prefix in [&b""[..], b"\x1b[", b"\x1b[1", b"\x1b[16"] {
                for interrupt in [&b"\x1b]133;A\x07"[..], b"\x1b]7;x\x1b\\", b"\x1b]2;t\x07", b"\x1b]133;\x18", b"\x1b\x1b",
                                  b"\x1b\x1b]133;A\x07", b"\x1b[m", b"\x1b_Gi=1;\x1b\\", b"\x1b", b""] {
                    for tail in [&b""[..], b"t", b"6t", b"16t", b"x"] {
                        check(&[text, prefix, interrupt, tail, text].concat(), &mut whole);
                    }
                }
            }
        }
        // Escapes in every lane of a word and across word edges, as the mask visits them.
        for len in 0..40 {
            for at in 0..len {
                for follower in [b'm', b'[', b']', b'_', 0x1b] {
                    let mut bytes = vec![b'x'; len];
                    bytes[at] = 0x1b;
                    if at + 1 < len { bytes[at + 1] = follower; }
                    check(&bytes, &mut whole);
                    let mut sgr = b"\x1b[0m".repeat(len);
                    sgr.extend_from_slice(&bytes);
                    check(&sgr, &mut whole);
                }
            }
        }
    }

    /// A small deterministic generator, so a failing stream can be replayed from its seed.
    fn next_random(state: &mut u64) -> u64 {
        *state ^= *state << 13;
        *state ^= *state >> 7;
        *state ^= *state << 17;
        *state
    }

    #[test]
    fn chunked_output_matches_the_filters_alone() {
        const TOKENS: &[&[u8]] = &[
            b"hello ", "中文".as_bytes(), "e\u{301}".as_bytes(), b"\r\n", b"\x1b[38;2;10;20;30m", b"\x1b[0m",
            b"\x1b[2K", b"\x1b[5;3H", b"\x1b[?2026h", b"\x1b[?2026l", b"\x1b[6n", b"\x1b[16t", b"\x1b[1", b"6t",
            b"\x1b[161t", b"\x1b\x1b[31m", b"\x1b]2;title\x07", b"\x1b]133;A\x07", b"\x1b]133;C\x07",
            b"\x1b]133;D;0\x07", b"\x1b]771;{\"v\":1}\x1b\\", b"\x1b_Ga=T,f=24,s=1,v=1,i=7;AAAA\x1b\\",
            b"\x1b_Gi=7,a=q;\x1b\\", b"\x1b", b"]", b"_", b"\x07", b"\x1b\\", b"\x18", b"\x1b7\x1b8",
            b"\x1b[", b"\x1b[16", b"t", b"16t",
        ];
        for seed in 1..=400u64 {
            let mut random = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
            let mut stream = Vec::new();
            for _ in 0..120 {
                stream.extend_from_slice(TOKENS[next_random(&mut random) as usize % TOKENS.len()]);
            }
            let mut fast = Model::new(Size::validate(30, 6).unwrap(), 50);
            let mut reference = Model::new(Size::validate(30, 6).unwrap(), 50);
            reference.filters_only = true;
            let mut at = 0;
            while at < stream.len() {
                let size = match seed % 4 {
                    0 => 1,
                    1 => 64,
                    _ => 1 + next_random(&mut random) as usize % 200,
                };
                let chunk = &stream[at..(at + size).min(stream.len())];
                // Replies are compared per feed: a query held or deferred differently would
                // answer in a later feed, or never.
                assert_eq!(fast.feed(chunk), reference.feed(chunk), "seed {seed} at {at}");
                at += chunk.len();
            }
            let (fast, reference) = (fast.snapshot(None), reference.snapshot(None));
            for key in ["lines", "cells", "cursor", "title", "images", "chrome", "shell"] {
                assert_eq!(fast[key], reference[key], "seed {seed}: {key}");
            }
        }
    }

    #[test]
    fn a_query_prefix_joined_across_a_removed_osc_is_still_answered() {
        // The chrome filter removes the OSC, so the graphics filter sees `ESC [ 1` + `6t`: the
        // cell-size query, which it answers itself instead of handing to the parser.
        for sync in [&b""[..], b"\x1b[?2026h"] {
            let stream = [sync, b"\x1b[1\x1b]133;A\x076t"].concat();
            for split in 0..=stream.len() {
                let mut fast = Model::new(Size::validate(20, 4).unwrap(), 10);
                let mut reference = Model::new(Size::validate(20, 4).unwrap(), 10);
                reference.filters_only = true;
                for part in [&stream[..split], &stream[split..]] {
                    assert_eq!(fast.feed(part), reference.feed(part), "sync={} split={split}", !sync.is_empty());
                }
                assert_eq!(fast.snapshot(None)["lines"], reference.snapshot(None)["lines"]);
            }
            let mut model = Model::new(Size::validate(20, 4).unwrap(), 10);
            assert_eq!(model.feed(&stream), b"\x1b[6;16;8t", "sync={}", !sync.is_empty());
        }
    }

    #[test]
    fn oversized_strings_match_the_filters_alone_at_any_chunking() {
        // A forwarded OSC past its cap (the parser gets CAN, the tail is dropped), an oversized
        // shell OSC and an oversized graphics body, each followed by output that must reach the grid.
        let mut stream = b"a\x1b]52;c;".to_vec();
        stream.extend(b"QUFB".repeat(40_000));
        stream.extend_from_slice(b"\x07b\x1b]133;");
        stream.extend(b"x".repeat(70_000));
        stream.extend_from_slice(b"\x1b\\c\x1b_Ga=t,i=3;");
        stream.extend(b"A".repeat(5_000_000));
        stream.extend_from_slice(b"\x1b\\\x1b[31md\x1b[16t");
        for size in [8192, 4093, 65_536] {
            let mut fast = Model::new(Size::validate(20, 4).unwrap(), 10);
            let mut reference = Model::new(Size::validate(20, 4).unwrap(), 10);
            reference.filters_only = true;
            for chunk in stream.chunks(size) {
                assert_eq!(fast.feed(chunk), reference.feed(chunk), "size {size}");
            }
            let (fast, reference) = (fast.snapshot(None), reference.snapshot(None));
            for key in ["lines", "cells", "cursor", "title", "images", "chrome", "shell"] {
                assert_eq!(fast[key], reference[key], "size {size}: {key}");
            }
            assert!(fast["lines"][0].as_str().unwrap().starts_with("abcd"), "{}", fast["lines"][0]);
        }
    }

    #[test]
    fn a_split_escape_costs_one_filter_window() {
        let mut stream = Vec::new();
        for i in 0..4000 {
            stream.extend_from_slice(format!("\x1b[38;2;{};{};9m{i}\x1b[0m ok\r\n", i % 256, i * 7 % 256).as_bytes());
        }
        for size in [8192, 8191, 1000, 333] {
            let mut model = Model::new(Size::validate(98, 25).unwrap(), 100);
            let chunks = stream.chunks(size).count();
            for chunk in stream.chunks(size) { model.feed(chunk); }
            // A window may run on past the four bytes of a held `ESC [ 1 6`.
            assert!(model.filtered_bytes <= chunks * (FILTER_WINDOW + 4),
                "{} filtered bytes for {chunks} chunks of {size}", model.filtered_bytes);
        }
        // An OSC in the middle of a run leaves the prefix scan only around itself.
        let mut model = Model::new(Size::validate(98, 25).unwrap(), 100);
        let mut run = b"x".repeat(10_000);
        run.extend_from_slice(b"\x1b]2;title\x07");
        run.extend_from_slice(&b"y\x1b[1m".repeat(2_000));
        model.feed(&run);
        assert!(model.filtered_bytes <= FILTER_WINDOW + 4, "{} filtered bytes", model.filtered_bytes);
        assert_eq!(model.title, "title");
        // A long graphics body takes doubling windows, not a fixed number of bytes per call.
        let mut model = Model::new(Size::validate(98, 25).unwrap(), 100);
        let mut image = b"\x1b_Ga=t,f=32,s=64,v=64,i=9;".to_vec();
        image.extend(b"A".repeat(64 * 64 * 4 * 4 / 3));
        image.extend_from_slice(b"\x1b\\after");
        model.feed(&image);
        assert!(model.filter_windows <= 16, "{} windows for {} bytes", model.filter_windows, image.len());
        assert!(model.snapshot(None)["lines"][0].as_str().unwrap().starts_with("after"));
    }

    #[test]
    fn a_plain_run_passes_through_without_disturbing_a_split_osc() {
        let stream: &[u8] = b"pre\x1b]771;{\"v\":1}\x1b\\post";
        let mut whole = Model::new(Size::validate(24, 4).unwrap(), 100);
        whole.feed(stream);
        let expected = whole.snapshot(None);
        // The middle run has no escape, so it takes the pass-through path even though an OSC is
        // still open: it must extend the document body instead of printing to the grid.
        let mut split = Model::new(Size::validate(24, 4).unwrap(), 100);
        split.feed(b"pre\x1b]771;");
        split.feed(b"{\"v\":1}");
        split.feed(b"\x1b\\post");
        let split = split.snapshot(None);
        // Three feeds advance the revision three times, so compare the screen, not the counter.
        assert_eq!(split["lines"], expected["lines"]);
        assert_eq!(split["cells"], expected["cells"]);
        assert_eq!(split["cursor"], expected["cursor"]);
        assert_eq!(split["lines"][0], "prepost                 ", "the body must not reach the grid");
        // And a plain run between two complete sequences leaves no escape in the grid.
        let mut model = Model::new(Size::validate(24, 4).unwrap(), 100);
        model.feed(b"a\x1b[31m");
        model.feed(b"red");
        model.feed(b"\x1b[0mz");
        assert_eq!(model.snapshot(None)["lines"][0].as_str().unwrap().trim_end(), "aredz");
    }

    #[test]
    fn the_parser_event_buffer_is_reused_between_feeds() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        assert_eq!(model.event_scratch.capacity(), 0, "the buffer starts empty");
        model.feed(b"ding\x07");
        let capacity = model.event_scratch.capacity();
        assert!(capacity > 0, "a bell is buffered through the reusable event vector");
        for _ in 0..8 {
            model.feed(b"ding\x07");
        }
        assert_eq!(model.event_scratch.capacity(), capacity, "later feeds reuse the buffer");
        assert_eq!(model.bell_counts(), (9, 0));
    }

    #[test]
    fn a_line_feed_flood_does_not_pin_its_event_storage() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        // One scroll event per byte: the largest batch a feed can raise.
        model.feed(&vec![b'\n'; 4 * ADVANCE_CHUNK]);
        assert!(model.event_scratch.capacity() <= EVENT_SCRATCH_RETAINED, "{}", model.event_scratch.capacity());
        model.feed(b"after\x07");
        assert_eq!(model.bell_counts(), (1, 0));
        assert_eq!(model.snapshot(None)["lines"][2].as_str().unwrap().trim_end(), "after");
    }

    #[test]
    fn split_every_byte_boundary_matches_whole_stream() {
        let stream = "abc\x1b[2;4H中e\u{301}😀\x1b[31mRED\x1b[0m".as_bytes();
        let mut whole = Model::new(Size::validate(30, 5).unwrap(), 5000);
        whole.feed(stream);
        let expected = whole.snapshot(None);
        for split in 0..=stream.len() {
            let mut model = Model::new(Size::validate(30, 5).unwrap(), 5000);
            model.feed(&stream[..split]);
            model.feed(&stream[split..]);
            let got = model.snapshot(None);
            assert_eq!(got["cells"], expected["cells"], "split={split}");
            assert_eq!(got["cursor"], expected["cursor"]);
        }
    }
    #[test]
    fn styled_underlines_strikethrough_and_hyperlinks_are_reported() {
        let mut model = Model::new(Size::validate(40, 3).unwrap(), 100);
        model.feed(b"\x1b[4:3;58;2;1;2;3mC\x1b[0m\x1b[9mS\x1b[0m\x1b]8;;https://a.test/x\x07L\x1b]8;;\x07N");
        let snapshot = model.snapshot(None);
        let cells = &snapshot["cells"];
        assert_eq!(cells[0]["ustyle"], 3);
        assert_eq!(cells[0]["ucolor"], json!([1, 2, 3]));
        assert_eq!(cells[1]["strike"], true);
        assert_eq!(cells[2]["link"], 0);
        assert_eq!(snapshot["links"], json!(["https://a.test/x"]));
        assert!(cells[3].get("link").is_none() && cells[3].get("strike").is_none());
    }
    #[test]
    fn hyperlink_table_is_bounded_and_rejects_control_bytes() {
        let mut links = Vec::new();
        assert_eq!(link_index(&mut links, "https://a"), Some(0));
        assert_eq!(link_index(&mut links, "https://a"), Some(0));
        assert_eq!(link_index(&mut links, "https://a\u{1b}b"), None);
        assert_eq!(link_index(&mut links, &"x".repeat(MAX_LINK_BYTES + 1)), None);
        for i in 1..MAX_LINKS {
            assert_eq!(link_index(&mut links, &format!("https://h/{i}")), Some(i));
        }
        assert_eq!(link_index(&mut links, "https://overflow"), None);
    }
    #[test]
    fn partial_snapshot_rebuilds_a_link_table_that_would_overflow() {
        let mut model = Model::new(Size::validate(24, 24).unwrap(), 200);
        let mut since = None;
        for index in 0..MAX_LINKS / 2 {
            model.feed(format!("\x1b]8;;https://old.test/{index}\x07x\x1b]8;;\x07\r\n").as_bytes());
            let snapshot = model.snapshot(since);
            since = Some(snapshot["revision"].as_u64().unwrap());
        }
        assert_eq!(model.links.len(), MAX_LINKS / 2);
        let mut burst = String::new();
        for row in 1..24 {
            for col in 0..6 {
                burst.push_str(&format!("\x1b[{};{}H\x1b]8;;https://new.test/{row}/{col}\x07x\x1b]8;;\x07", row + 1, col + 1));
            }
        }
        model.feed(burst.as_bytes());
        let snapshot = model.snapshot(since);
        let cells = snapshot["cells"].as_array().unwrap();
        assert!(cells.iter().all(|cell| cell["row"].as_u64().unwrap() == 0 || cell["text"] != "x" || cell.get("link").is_some()));
        assert_eq!(snapshot["links"].as_array().unwrap().len(), 1 + 23 * 6);
    }
    /// With `links_delta` a partial carries only the targets added since the snapshot it extends.
    /// A client that keeps `links_base` of its own entries in front of them rebuilds the same
    /// table a client without the flag is sent whole, and an undelivered partial is sent again.
    #[test]
    fn a_partial_snapshot_can_carry_only_the_new_link_targets() {
        fn build(model: &mut Model, since: Option<u64>, delta: bool, commit: bool) -> Value {
            let (value, receipt) = model.build_snapshot_with(since, true, true, delta).unwrap().unwrap();
            let value = serde_json::to_value(&value).unwrap();
            if commit { model.commit_snapshot(receipt); }
            value
        }
        fn link(row: usize, name: &str) -> Vec<u8> {
            format!("\x1b[{row};1H\x1b]8;;https://t.test/{name}\x07{name}\x1b]8;;\x07").into_bytes()
        }
        let size = Size::validate(20, 6).unwrap();
        let (mut delta, mut whole) = (Model::new(size, 100), Model::new(size, 100));
        let mut held: Vec<Value> = Vec::new();
        let mut since = None;
        let steps: [(Vec<u8>, bool); 6] = [
            (link(1, "a"), true),
            (link(2, "b"), true),
            // Text alone: nothing to add, and no table to send again.
            (b"\x1b[3;1Hplain".to_vec(), true),
            // Built and never delivered: its target must be in the next one.
            (link(4, "c"), false),
            (link(5, "d"), true),
            // A known target used again adds nothing.
            (link(6, "a"), true),
        ];
        for (index, (bytes, commit)) in steps.iter().enumerate() {
            delta.feed(bytes);
            whole.feed(bytes);
            let sent = build(&mut delta, since, true, *commit);
            if !commit { continue; }
            let expected = build(&mut whole, since, false, true);
            let fresh = sent["links"].as_array().unwrap();
            match sent.get("links_base").and_then(Value::as_u64) {
                Some(base) => {
                    assert_eq!(sent["partial"], true, "step {index}");
                    assert!(base as usize <= held.len(), "step {index}: the client holds {} of {base}", held.len());
                    held.truncate(base as usize);
                    held.extend(fresh.iter().cloned());
                }
                None => held = fresh.clone(),
            }
            assert_eq!(Value::Array(held.clone()), expected["links"], "step {index}");
            assert_eq!(sent["cells"], expected["cells"], "step {index}: indices name the same table");
            since = sent["revision"].as_u64();
            match index {
                0 => assert!(sent.get("links_base").is_none(), "a full snapshot carries the whole table"),
                1 => assert_eq!((sent["links_base"].clone(), fresh.len()), (json!(1), 1)),
                2 => assert_eq!((sent["links_base"].clone(), fresh.len()), (json!(2), 0)),
                4 => assert_eq!((sent["links_base"].clone(), fresh.len()), (json!(2), 2)),
                5 => assert_eq!((sent["links_base"].clone(), fresh.len()), (json!(4), 0)),
                _ => {}
            }
        }
        // Without the flag the reply is what it always was.
        whole.feed(&link(1, "e"));
        let plain = build(&mut whole, since, false, true);
        assert!(plain.get("links_base").is_none());
        assert_eq!(plain["links"].as_array().unwrap().len(), 5);
    }
    #[test]
    fn cell_size_queries_obey_the_terminal_reply_limit() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        let replies = model.feed(&b"\x1b[16t".repeat(20_000));
        assert!(replies.is_empty());
        assert_eq!(model.error.as_deref(), Some("terminal reply limit exceeded"));
    }
    #[test]
    fn clearing_the_title_restores_the_default_instead_of_a_blank_tab() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        model.feed(b"\x1b]2;vim\x07");
        assert_eq!(model.snapshot(None)["title"], "vim");
        model.feed(b"\x1b]2;\x07");
        assert_eq!(model.snapshot(None)["title"], DEFAULT_TITLE);
        model.feed(b"\x1b]0;ax-code\x07\x1b]0;\t \x07");
        assert_eq!(model.snapshot(None)["title"], DEFAULT_TITLE);
    }
    #[test]
    fn graphics_query_reply_reaches_the_pty_even_when_split() {
        let query = b"\x1b_Gi=31337,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c";
        for split in 0..query.len() {
            let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
            let mut replies = model.feed(&query[..split]);
            replies.extend(model.feed(&query[split..]));
            let text = String::from_utf8(replies).unwrap();
            assert!(text.starts_with("\x1b_Gi=31337;OK\x1b\\"), "split {split}: {text:?}");
            assert!(text.contains("\x1b[?"), "device attributes still answered: {text:?}");
        }
    }
    #[test]
    fn alternate_screen_images_disappear_when_it_is_left() {
        let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
        model.feed(b"\x1b[?1049h\x1b_Ga=T,f=24,s=1,v=1,i=3,q=2;AAAA\x1b\\");
        assert_eq!(model.snapshot(None)["images"].as_array().unwrap().len(), 1);
        model.feed(b"\x1b[?1049l");
        assert_eq!(model.snapshot(None)["images"].as_array().unwrap().len(), 0);
        assert!(model.graphics.images.is_empty());
    }
    #[test]
    fn kitty_keyboard_flags_follow_the_protocol_stack_per_screen() {
        let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
        assert_eq!(model.snapshot(None)["kitty_flags"], 0);
        assert_eq!(model.feed(b"\x1b[?u"), b"\x1b[?0u");
        model.feed(b"\x1b[>5u");
        assert_eq!(model.snapshot(None)["kitty_flags"], 5);
        assert_eq!(model.feed(b"\x1b[?u"), b"\x1b[?5u");
        model.feed(b"\x1b[>8u");
        assert_eq!(model.snapshot(None)["kitty_flags"], 8);
        model.feed(b"\x1b[<u");
        assert_eq!(model.snapshot(None)["kitty_flags"], 5);
        // The alternate screen has its own stack, so a full-screen app cannot leak flags to the shell.
        model.feed(b"\x1b[?1049h");
        assert_eq!(model.snapshot(None)["kitty_flags"], 0);
        model.feed(b"\x1b[=31;1u");
        assert_eq!(model.snapshot(None)["kitty_flags"], 31);
        model.feed(b"\x1b[?1049l");
        assert_eq!(model.snapshot(None)["kitty_flags"], 5);
    }
    #[test]
    fn blank_default_cells_are_omitted_but_meaningful_blanks_are_kept() {
        let mut model = Model::new(Size::validate(10, 3).unwrap(), 100);
        model.feed(b"hi\x1b[2;1H\x1b[44m \x1b[0m\x1b[3;1H\x1b[4m \x1b[0m");
        let snapshot = model.snapshot(None);
        let cells = snapshot["cells"].as_array().unwrap();
        let at = |row: i64, col: i64| cells.iter().find(|c| c["row"] == row && c["col"] == col);
        assert_eq!(cells.len(), 4, "h, i, a blue-background space and an underlined space");
        assert!(at(1, 0).is_some() && at(2, 0).is_some());
        assert!(at(0, 5).is_none());
        assert_eq!(snapshot["lines"][0], "hi        ", "lines still hold every column");
        model.term.screen_mut().select(Position { row: 0, col: 4 }, Position { row: 0, col: 4 });
        let selected = model.snapshot(None);
        assert!(selected["cells"].as_array().unwrap().iter().any(|c| c["row"] == 0 && c["col"] == 4 && c["selected"] == true));
    }
    /// What a client does with a snapshot: shift the held rows up by `shift`, then replace dirty rows of
    /// its copy and keep the rest.
    fn apply(base: &mut (Vec<Value>, Vec<String>), snapshot: &Value, cols: usize) {
        let incoming: Vec<Value> = snapshot["cells"].as_array().unwrap().clone();
        if snapshot.get("partial") == Some(&json!(true)) {
            let dirty: Vec<usize> = snapshot["dirty"].as_array().unwrap().iter().map(|r| r.as_u64().unwrap() as usize).collect();
            let shift = snapshot.get("shift").map_or(0, |k| k.as_u64().unwrap() as usize);
            if shift > 0 {
                // Rows without a source are blank (`cols` spaces) until a dirty row covers them, as on the wire.
                base.1.drain(..shift);
                base.1.resize(base.1.len() + shift, " ".repeat(cols));
                base.0.retain_mut(|cell| {
                    let row = cell["row"].as_u64().unwrap() as usize;
                    if row < shift { return false; }
                    cell["row"] = json!(row - shift);
                    true
                });
            }
            base.0.retain(|c| !dirty.contains(&(c["row"].as_u64().unwrap() as usize)));
            base.0.extend(incoming);
            for (slot, line) in dirty.iter().zip(snapshot["lines"].as_array().unwrap()) {
                base.1[*slot] = line.as_str().unwrap().to_string();
            }
        } else {
            base.0 = incoming;
            base.1 = snapshot["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()).collect();
        }
        base.0.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
    }
    #[test]
    fn partial_snapshots_reconstruct_exactly_what_a_full_snapshot_holds() {
        let steps: [&[u8]; 18] = [
            b"hello world\r\nsecond line", b"\x1b[2;3Hxx", b"\x1b[31;44mcolor\x1b[0m", b"\x1b[4:3;58;2;1;2;3mcurly\x1b[0m",
            b"\x1b]8;;https://a.test/\x07link\x1b]8;;\x07", b"\x1b]8;;https://b.test/\x07other\x1b]8;;\x07", b"\x1b[1;1H\x1b[2K",
            b"\r\n\r\n\r\n\r\n\r\nscrolling now", "\x1b[2;1H中文e\u{301}".as_bytes(), b"\x1b[?1049h\x1b[Halt screen", b"\x1b[3;1H\x1b[7minverse\x1b[0m",
            b"\x1b[?1049l", b"\x1b[2J\x1b[H", b"\x1b[9mstrike\x1b[0m", b"line\r\nline\r\nline\r\nline\r\nline\r\nline\r\n",
            b"\x1b]8;;https://c.test/\x07linked\x1b]8;;\x07", b"\x1b[5;1Hbottom", b"tail",
        ];
        let mut model = Model::new(Size::validate(24, 5).unwrap(), 100);
        let mut client: (Vec<Value>, Vec<String>) = (Vec::new(), Vec::new());
        let mut since = None;
        let mut partials = 0;
        for (index, step) in steps.iter().enumerate() {
            model.feed(step);
            // Every other step also changes the selection, which affects rows without new output.
            if index % 4 == 1 {
                model.term.screen_mut().select(Position { row: 0, col: 1 }, Position { row: 0, col: 1 });
                model.revision += 1;
            }
            let snapshot = model.snapshot(since);
            partials += usize::from(snapshot.get("partial") == Some(&json!(true)));
            apply(&mut client, &snapshot, 24);
            since = snapshot["revision"].as_u64();
            let mut fresh = Model::new(Size::validate(24, 5).unwrap(), 100);
            // A second model that saw the same history, asked for a full snapshot, is the reference.
            for earlier in &steps[..=index] {
                fresh.feed(earlier);
                if index % 4 == 1 && std::ptr::eq(earlier, step) {
                    fresh.term.screen_mut().selection = model.term.screen().selection;
                }
            }
            fresh.term.screen_mut().selection = model.term.screen().selection;
            let full = fresh.snapshot(None);
            let mut expected: Vec<Value> = full["cells"].as_array().unwrap().clone();
            expected.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
            // Link indices may differ (a partial keeps its table stable); the targets they name may not.
            let resolve_links = |cells: &[Value], table: &Value| -> Vec<Value> {
                cells.iter().map(|c| {
                    let mut cell = c.clone();
                    let target = c.get("link").and_then(|i| table.get(i.as_u64().unwrap() as usize)).cloned();
                    let object = cell.as_object_mut().unwrap();
                    object.remove("link");
                    if let Some(target) = target {
                        object.insert("target".into(), target);
                    }
                    cell
                }).collect()
            };
            assert_eq!(resolve_links(&client.0, &snapshot["links"]), resolve_links(&expected, &full["links"]), "cells diverged after step {index}");
            let expected_lines: Vec<String> = full["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()).collect();
            assert_eq!(client.1, expected_lines, "lines diverged after step {index}");
        }
        assert!(partials >= 8, "most steps should have been partial, got {partials}");
    }
    /// Feeds `steps` in order, merging each partial into a client copy and comparing it with a second
    /// model that saw the same bytes and answers with a full snapshot. Returns every snapshot sent.
    fn merged_steps(steps: &[&[u8]], cols: usize, rows: usize) -> Vec<Value> {
        let size = Size::validate(cols, rows).unwrap();
        let mut model = Model::new(size, 100);
        let mut client: (Vec<Value>, Vec<String>) = (Vec::new(), Vec::new());
        let mut since = None;
        let mut sent = Vec::new();
        for (index, step) in steps.iter().enumerate() {
            model.feed(step);
            let snapshot = model.snapshot(since);
            apply(&mut client, &snapshot, cols);
            since = snapshot["revision"].as_u64();
            let mut fresh = Model::new(size, 100);
            for earlier in &steps[..=index] { fresh.feed(earlier); }
            let full = fresh.snapshot(None);
            let mut expected: Vec<Value> = full["cells"].as_array().unwrap().clone();
            expected.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
            assert_eq!(client.0, expected, "cells diverged after step {index}");
            let lines: Vec<String> = full["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()).collect();
            assert_eq!(client.1, lines, "lines diverged after step {index}");
            sent.push(snapshot);
        }
        sent
    }
    #[test]
    fn scrolled_output_sends_only_the_new_bottom_rows() {
        // One line per row, then one newline per step: the screen scrolls once, then three times.
        let sent = merged_steps(
            &[b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix", b"\r\nseven", b"\r\neight\r\nnine\r\nten"],
            16,
            6,
        );
        assert_eq!(sent[1]["partial"], true);
        assert_eq!(sent[1]["shift"], 1);
        assert_eq!(sent[1]["dirty"], json!([5]));
        assert_eq!(sent[1]["lines"], json!(["seven           "]));
        assert_eq!(sent[2]["partial"], true);
        assert_eq!(sent[2]["shift"], 3);
        assert_eq!(sent[2]["dirty"], json!([3, 4, 5]));
    }
    #[test]
    fn a_scrolling_body_under_a_redrawn_status_row_still_shifts() {
        // The status row changes every step, so the baseline's row 0 is gone; the body rows in the scroll
        // region below it still show the scroll, and only the status row and the new bottom row are sent.
        let sent = merged_steps(
            &[
                b"\x1b[2;6r\x1b[2;1Hone\r\ntwo\r\nthree\r\nfour\r\nfive\x1b[1;1Hstatus 12:00",
                b"\x1b[1;1Hstatus 12:01\x1b[6;1H\nsix",
            ],
            16,
            6,
        );
        assert_eq!(sent[1]["partial"], true);
        assert_eq!(sent[1]["shift"], 1);
        assert_eq!(sent[1]["dirty"], json!([0, 5]));
        assert_eq!(sent[1]["lines"], json!([format!("{:<16}", "status 12:01"), format!("{:<16}", "six")]));
    }
    #[test]
    fn a_scrolled_back_viewport_shifts_the_same_way() {
        // Display offset only changes which rows are visible; the rows themselves still scroll.
        let mut model = Model::new(Size::validate(12, 4).unwrap(), 100);
        model.feed(b"a\r\nb\r\nc\r\nd\r\ne\r\nf");
        model.term.screen_mut().scroll_display(2);
        let first = model.snapshot(None);
        assert_eq!(first["offset"], 2);
        model.term.screen_mut().scroll_display(-1);
        model.revision += 1;
        let partial = model.snapshot(first["revision"].as_u64());
        assert_eq!(partial["partial"], true);
        assert_eq!(partial["shift"], 1);
        assert_eq!(partial["dirty"], json!([3]));
        assert_eq!(model.scanned_cells, 12);
        // The hash shortcut also works in reverse, even though the wire shift is up only.
        model.term.screen_mut().scroll_display(1);
        model.revision += 1;
        let restored = model.snapshot(partial["revision"].as_u64());
        assert_eq!(model.scanned_cells, 12);
        assert_eq!(restored["lines"], first["lines"]);
        assert_eq!(restored["cells"], first["cells"]);
    }
    #[test]
    fn unrelated_content_gets_no_shift() {
        let mut model = Model::new(Size::validate(16, 6).unwrap(), 100);
        model.feed(b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
        let first = model.snapshot(None);
        // A cleared screen shares no rows with the baseline, so the shift never applies.
        model.feed(b"\x1b[2J\x1b[Hzzz");
        let snapshot = model.snapshot(first["revision"].as_u64());
        assert!(snapshot.get("shift").is_none(), "{snapshot}");
        assert!(snapshot.get("partial").is_none(), "every row changed: full snapshot");
    }
    #[test]
    fn partials_that_do_not_scroll_omit_the_shift_key() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 100);
        model.feed(b"alpha\r\nbeta\r\ngamma\r\ndelta\r\nepsilon");
        let first = model.snapshot(None);
        model.feed(b"\x1b[1;1HZ");
        // Byte identity: no key, no null, for every partial that is not a scroll.
        let json = model.snapshot_json(Some(first["revision"].as_u64().unwrap()), true).unwrap();
        assert!(json.contains(r#""partial":true"#), "{json}");
        assert!(!json.contains("shift"), "{json}");
    }
    #[test]
    fn reverse_video_repaints_every_row_in_a_partial_snapshot() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        model.feed(b"hello");
        let first = model.snapshot(None);
        model.feed(b"\x1b[?5h");
        let partial = model.snapshot(first["revision"].as_u64());
        // Every row changed, so the client must receive the swapped colours.
        let cells = partial["cells"].as_array().unwrap();
        assert_eq!(cells.len(), 60);
        assert_eq!(cells[0]["bg"], first["cells"][0]["fg"]);
    }

    #[test]
    fn a_stale_since_resize_or_missing_baseline_gets_a_full_snapshot() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        model.feed(b"abc");
        let first = model.snapshot(None);
        assert!(first.get("partial").is_none());
        let revision = first["revision"].as_u64().unwrap();
        model.feed(b"d");
        // The client names a revision the server never sent: full.
        assert!(model.snapshot(Some(revision - 1)).get("partial").is_none());
        let second = model.snapshot(None);
        model.feed(b"e");
        let partial = model.snapshot(second["revision"].as_u64());
        assert_eq!(partial["partial"], true);
        assert_eq!(partial["dirty"], json!([0]));
        // Resize changes the row count, so the next one is full again.
        let sent = partial["revision"].as_u64();
        model.resize_grid(Size::validate(20, 6).unwrap());
        model.size = Size::validate(20, 6).unwrap();
        model.revision += 1;
        assert!(model.snapshot(sent).get("partial").is_none());
    }
    #[test]
    fn host_theme_recolours_defaults_and_keeps_blank_cells_omitted() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed(b"hi\x1b[31mr");
        model.set_theme(&Theme { foreground: Some(0x112233), background: Some(0xfafafa), cursor: None, ansi: vec![0, 0xaa0000] });
        let snapshot: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        let cells = snapshot["cells"].as_array().unwrap();
        assert_eq!(cells[0], json!([0, 0, "h", 0x112233, 0xfafafa, 0]));
        assert_eq!(cells[2], json!([0, 2, "r", 0xaa0000, 0xfafafa, 0]));
        assert_eq!(cells.len(), 3, "blank cells on the theme background stay omitted");
        // A program's OSC 11 still overrides the theme, and those cells are sent explicitly.
        model.feed(b"\x1b]11;rgb:00/00/00\x07");
        let snapshot: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        assert!(snapshot["cells"].as_array().unwrap().len() > 3);
        // Clearing the theme restores the built-in baseline.
        model.feed(b"\x1b]111\x07");
        model.set_theme(&Theme::default());
        let snapshot: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        assert_eq!(snapshot["cells"][0], json!([0, 0, "h", 0xdae2ef, 0x080a0d, 0]));
    }
    #[test]
    fn plain_snapshots_omit_optional_fields() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed(b"hi");
        let snapshot: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        assert_eq!(snapshot["links"], json!([]));
        // Positional cells: [row, col, text, fg, bg, attrs] with nothing trailing when unset.
        assert_eq!(snapshot["cells"][0], json!([0, 0, "h", 0xdae2ef, 0x080a0d, 0]));
    }
    #[test]
    fn wire_cells_pack_attributes_and_trail_ucolor_then_link() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed("\x1b[1;3;9;4:3;58;2;1;2;3mA\x1b[0m\x1b]8;;https://a.test\x07B\x1b]8;;\x07界".as_bytes());
        let snapshot: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        let cells = &snapshot["cells"];
        let attrs = ATTR_BOLD | ATTR_ITALIC | ATTR_UNDERLINE | ATTR_STRIKE | 3 << ATTR_USTYLE_SHIFT;
        assert_eq!(cells[0], json!([0, 0, "A", 0xdae2ef, 0x080a0d, attrs, 0x010203]));
        // A link without an underline colour keeps the colour slot as null.
        assert_eq!(cells[1], json!([0, 1, "B", 0xdae2ef, 0x080a0d, 0, null, 0]));
        assert_eq!(cells[2], json!([0, 2, "界", 0xdae2ef, 0x080a0d, ATTR_WIDE]));
    }
    #[test]
    fn cursor_report_and_device_status_reply() {
        let mut model = Model::new(Size::validate(30, 5).unwrap(), 5000);
        assert_eq!(model.feed(b"\x1b[2;4H\x1b[6n"), b"\x1b[2;4R");
        assert_eq!(model.feed(b"\x1b[5n"), b"\x1b[0n");
    }
    #[test]
    fn primary_device_attributes_report_vt220_with_colour() {
        // kitten icat ends its graphics probe at the DA1 reply and treats a bare `CSI ? 6 c` as no reply.
        let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
        assert_eq!(model.feed(b"\x1b[c"), b"\x1b[?62;22c");
        assert_eq!(model.feed(b"\x1b[0c"), b"\x1b[?62;22c");
    }
    #[test]
    fn unicode_placeholders_become_image_fragments_with_blank_text() {
        let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
        model.cell_px = (8, 16);
        // A 2x2 image in a virtual 2x1 cell placement; the placeholder cells carry image id 5 in a 24-bit foreground.
        model.feed(format!("\x1b_Ga=t,f=24,s=2,v=2,i=5,q=2;{PIXEL}\x1b\\\x1b_Ga=p,U=1,i=5,c=2,r=1,q=2\x1b\\").as_bytes());
        model.feed("\x1b[38;2;0;0;5m\u{10EEEE}\u{305}\u{305}\u{10EEEE}\x1b[0m!".as_bytes());
        let snapshot = model.snapshot(None);
        let images = snapshot["images"].as_array().unwrap();
        assert_eq!(images.len(), 1, "{snapshot}");
        let fragment = &images[0];
        // The second cell inherits row 0 and the next column from its left neighbour.
        assert_eq!((fragment["row"].as_u64(), fragment["col"].as_u64(), fragment["cols"].as_u64()), (Some(0), Some(0), Some(2)));
        assert_eq!((fragment["dw"].as_u64(), fragment["dh"].as_u64(), fragment["sw"].as_u64()), (Some(16), Some(16), Some(2)));
        assert_eq!(snapshot["lines"][0].as_str().unwrap().trim_end(), "!");
        // The virtual placement itself is never drawn, and without placeholders nothing shows.
        model.feed(b"\x1b[2J");
        assert!(model.snapshot(None)["images"].as_array().unwrap().is_empty());
    }

    #[test]
    fn unicode_placeholders_resolve_duplicate_ids_on_the_current_screen() {
        for explicit in [false, true] {
            let mut model = Model::new(Size::validate(30, 5).unwrap(), 100);
            model.feed(format!("\x1b_Ga=t,f=24,s=2,v=2,i=5,q=2;{PIXEL}\x1b\\\x1b_Ga=p,U=1,i=5,p=7,c=2,r=1,z=3,q=2\x1b\\").as_bytes());
            let color = if explicit { "\x1b[58;2;0;0;7m" } else { "" };
            let placeholder = format!("\x1b[38;2;0;0;5m{color}\u{10EEEE}\u{305}\u{305}\x1b[0m");
            model.feed(placeholder.as_bytes());
            assert_eq!(model.snapshot(None)["images"][0]["z"], 3);
            model.feed(b"\x1b[?1049h\x1b_Ga=p,U=1,i=5,p=7,c=1,r=1,z=9,q=2\x1b\\");
            model.feed(placeholder.as_bytes());
            assert_eq!(model.snapshot(None)["images"][0]["z"], 9);
            model.feed(b"\x1b[?1049l");
            assert_eq!(model.snapshot(None)["images"][0]["z"], 3);
        }
    }

    #[test]
    fn finite_animation_reports_parking_through_snapshot_polling() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        model.cell_px = (8, 16);
        // Two frames with 100 ms gaps playing one loop (`v=2`), placed on screen.
        model.feed(format!("\x1b_Ga=T,f=24,s=2,v=2,i=5,q=2,C=1;{PIXEL}\x1b\\").as_bytes());
        model.feed(b"\x1b_Ga=f,i=5,f=24,s=1,v=1,z=100;AP8A\x1b\\");
        model.feed(b"\x1b_Ga=a,i=5,r=1,z=100\x1b\\");
        model.feed(b"\x1b_Ga=a,i=5,s=3,v=2\x1b\\");
        let first = model.snapshot(None);
        assert_eq!(first["animating"], true, "{first}");
        let since = first["revision"].as_u64();
        // Run the animation to its loop count without a snapshot in between, as a
        // client polling slower than the display rate would.
        let mut at = std::time::Instant::now();
        for _ in 0..8 {
            if !model.graphics.animating() { break; }
            at += std::time::Duration::from_millis(250);
            model.graphics.tick(at);
        }
        assert!(!model.graphics.animating(), "the finite animation should park");
        // Polling with the revision the client holds must report the transition,
        // otherwise the client keeps believing the image is still animating.
        let parked = model.snapshot(since);
        assert_eq!(parked["changed"], true, "{parked}");
        assert_eq!(parked["animating"], false, "{parked}");
        // The transition is reported once; the quiet state early-returns again.
        assert_eq!(model.snapshot(parked["revision"].as_u64())["changed"], false);
    }

    #[test]
    fn failed_snapshot_does_not_consume_the_animation_transition() {
        let mut model = Model::new(Size::validate(512, 17).unwrap(), 100);
        model.cell_px = (8, 16);
        // A finite one-loop animation, plus a 1x1 image used by virtual placeholders.
        model.feed(format!("\x1b_Ga=T,f=24,s=2,v=2,i=7,q=2,C=1;{PIXEL}\x1b\\").as_bytes());
        model.feed(b"\x1b_Ga=f,i=7,f=24,s=1,v=1,z=100;AP8A\x1b\\");
        model.feed(b"\x1b_Ga=a,i=7,r=1,z=100\x1b\\");
        model.feed(b"\x1b_Ga=a,i=7,s=3,v=2\x1b\\");
        model.feed(b"\x1b_Ga=t,f=24,s=1,v=1,i=5,q=2;AAAA\x1b\\");
        model.feed(b"\x1b_Ga=p,U=1,i=5,c=1,r=1,q=2\x1b\\");
        // Isolated placeholder cells (a space between) decode to one fragment each:
        // 256 per row, so 16 rows sit exactly at the 4096-fragment cap.
        let placeholders = format!("\x1b[38;2;0;0;5m{}", "\u{10EEEE} ".repeat(256));
        for row in 1..=16 {
            model.feed(format!("\x1b[{row};1H{placeholders}").as_bytes());
        }
        let first = model.snapshot(None);
        assert_eq!(first["animating"], true, "{first}");
        // Park the animation without a snapshot in between; the revision holds.
        let mut at = std::time::Instant::now();
        for _ in 0..8 {
            if !model.graphics.animating() { break; }
            at += std::time::Duration::from_millis(250);
            model.graphics.tick(at);
        }
        assert!(!model.graphics.animating(), "the finite animation should park");
        // One more placeholder row overflows the cap at a fresh revision.
        model.feed(format!("\x1b[17;1H{placeholders}").as_bytes());
        let revision = model.revision;
        assert!(model.snapshot_json(Some(revision), true).is_err(), "the over-cap build must fail closed");
        // The failure must not consume the parked transition. Shrink the grid back under
        // the cap (no revision change) and poll again: the client must see the parked
        // animation, not `changed:false`.
        let fits = Size::validate(512, 16).unwrap();
        model.resize_grid(fits);
        model.size = fits;
        let parked: Value = serde_json::from_str(&model.snapshot_json(Some(revision), true).unwrap()).unwrap();
        assert_eq!(parked["changed"], true, "{parked}");
        assert_eq!(parked["animating"], false, "{parked}");
    }

    #[test]
    fn oversized_snapshot_keeps_one_shot_events_for_the_next_poll() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        model.feed(b"hello\x07\x1b]52;c;aGk=\x07");
        assert!(model.snapshot_json_within(None, true, 16).is_err(), "a tiny limit must reject the build");
        let next: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        assert_eq!(next["bell"], true, "{next}");
        assert_eq!(next["clipboard"], json!(["hi"]), "{next}");
        let after: Value = serde_json::from_str(&model.snapshot_json(None, true).unwrap()).unwrap();
        assert_eq!(after["bell"], false, "delivered events are cleared: {after}");
        assert_eq!(after["clipboard"], json!([]), "{after}");
    }

    #[test]
    fn row_text_keeps_wide_combining_and_blank_columns() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed(b"ab\xe4\xb8\xad e\xcc\x81");
        let snapshot = model.snapshot(None);
        // Glyph columns: wide 中 occupies two, the blank columns still pad `lines`.
        assert_eq!(snapshot["lines"][0], "ab\u{4e2d} e\u{301}    ");
        assert_eq!(snapshot["lines"][1], "          ");
        let cells = snapshot["cells"].as_array().unwrap();
        let at = |col: i64| cells.iter().find(|cell| cell["col"] == col).unwrap();
        assert_eq!(at(2)["text"], "\u{4e2d}");
        assert_eq!(at(2)["wide"], true);
        assert_eq!(at(5)["text"], "e\u{301}", "combining marks stay on their cell");
        assert_eq!(at(3)["text"], "", "the wide spacer carries no glyph");
        assert!(cells.iter().all(|cell| cell["col"] != 4), "a blank cell stays omitted");
    }

    #[test]
    fn combining_marks_per_cell_are_capped() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        let flood = format!("a{}b", "\u{301}".repeat(10_000));
        model.feed(flood.as_bytes());
        let first = model.term.screen().rows[0].cells[0].combining().len();
        assert_eq!(first, cell::MAX_COMBINING);
        // Output after the flood still lands normally in the next cell.
        assert_eq!(model.term.screen().rows[0].cells[1].ch, 'b');
        // A wide character takes its marks on the leading cell, under the same cap.
        model.feed(format!("\r\n\u{4e2d}{}", "\u{301}".repeat(100)).as_bytes());
        let wide = model.term.screen().rows[1].cells[0].combining().len();
        assert_eq!(wide, cell::MAX_COMBINING);
    }

    /// A 2x2 RGB frame, base64 of 12 zero bytes; small enough to inline.
    const PIXEL: &str = "AAAAAAAAAAAAAAAA";
    fn place(id: u32) -> String {
        format!("\x1b_Ga=T,f=24,s=2,v=2,i={id},q=2,C=1;{PIXEL}\x1b\\")
    }

    #[test]
    fn size_reports_answer_window_pixels_cells_and_cell_pixels() {
        let mut model = Model::new(Size::validate(40, 10).unwrap(), 100);
        model.cell_px = (8, 16);
        assert_eq!(model.feed(b"\x1b[14t"), b"\x1b[4;160;320t");
        assert_eq!(model.feed(b"\x1b[18t"), b"\x1b[8;10;40t");
        assert_eq!(model.feed(b"\x1b[16t"), b"\x1b[6;16;8t");
        // Without a reported cell size the documented 8x16 fallback answers.
        let mut fresh = Model::new(Size::validate(40, 10).unwrap(), 100);
        assert_eq!(fresh.feed(b"\x1b[14t"), b"\x1b[4;160;320t");
        assert_eq!(fresh.feed(b"\x1b[16t"), b"\x1b[6;16;8t");
    }

    #[test]
    fn window_pixel_reports_do_not_overflow_at_valid_grid_and_cell_limits() {
        for (cols, rows, expected) in [(512, 64, b"\x1b[4;32768;131072t".as_slice()), (128, 256, b"\x1b[4;131072;32768t".as_slice())] {
            let mut model = Model::new(Size::validate(cols, rows).unwrap(), 0);
            model.cell_px = (256, 512);
            assert_eq!(model.feed(b"\x1b[14t"), expected);
            model.feed(b"still responsive");
        }
    }

    #[test]
    fn placements_keep_following_scrolls_after_scrollback_is_full() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 100);
        model.cell_px = (8, 16);
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements.len(), 1);
        // The cursor needs four linefeeds to reach the bottom of five rows,
        // after which every linefeed scrolls the image one line further up.
        model.feed("\r\n".repeat(50).as_bytes());
        assert_eq!(model.graphics.placements[0].line, -46);
        model.feed("\r\n".repeat(20000).as_bytes());
        assert!(model.graphics.placements.is_empty(), "placement must leave with the text");
        assert_eq!(model.term.screen().history.len(), 100);
        assert!(model.graphics.images.contains_key(&1), "named image data survives");
        assert!(
            model.snapshot(None)["lines"][4].as_str().unwrap().trim().is_empty(),
            "text kept scrolling after scrollback was full"
        );
    }

    #[test]
    fn wrapping_text_scrolls_the_screen_and_moves_placements() {
        let mut model = Model::new(Size::validate(10, 3).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\r\n\r\n");
        model.feed(place(1).as_bytes());
        model.feed(b"0123456789");
        assert_eq!(model.graphics.placements[0].line, 2);
        // The eleventh character wraps at the bottom of the screen, which
        // scrolls the region up instead of moving the cursor further down.
        model.feed(b"x");
        assert_eq!(model.graphics.placements[0].line, 1);
    }

    #[test]
    fn reverse_scroll_does_not_pull_scrollback_images_into_the_viewport() {
        for (reverse, rows) in [("\x1bM", 1), ("\x1b[1T", 1), ("\x1bM", 2), ("\x1b[1T", 2)] {
            let mut model = Model::new(Size::validate(10, 3).unwrap(), 50);
            model.cell_px = (8, 16);
            model.feed(place(1).replace("q=2", &format!("q=2,r={rows},c=1")).as_bytes());
            model.feed(b"\r\n\r\n\r\n");
            assert_eq!(model.graphics.placements[0].line, -1);
            model.feed(b"\x1b[1;1H");
            model.feed(place(2).as_bytes());
            model.feed(reverse.as_bytes());
            assert_eq!(model.graphics.placements[0].line, -1, "history stays in history for {reverse:?}");
            assert_eq!(model.graphics.placements[1].line, 1, "visible content scrolls down");
        }
    }

    #[test]
    fn oversized_scroll_moves_images_by_the_same_clamped_distance_as_text() {
        let mut model = Model::new(Size::validate(10, 3).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(place(1).as_bytes());
        model.feed(b"x\x1b[999S");
        assert_eq!(model.graphics.placements.len(), 1, "the image stays with the retained text");
        assert_eq!(model.graphics.placements[0].line, -3);
        assert_eq!(model.term.screen().history.len(), 3);
    }

    #[test]
    fn decstbm_scrolls_move_only_placements_inside_the_region() {
        let mut model = Model::new(Size::validate(20, 10).unwrap(), 50);
        model.cell_px = (8, 16);
        let line = |model: &Model, id: u32| {
            model
                .graphics
                .placements
                .iter()
                .find(|p| p.image == id)
                .unwrap()
                .line
        };
        // Region 0-based lines [1, 5); an image inside it (not on the border,
        // since content scrolled out of the region is discarded) and one outside.
        model.feed(b"\x1b[2;5r\x1b[3;1H");
        model.feed(place(1).as_bytes());
        model.feed(b"\x1b[9;1H");
        model.feed(place(2).as_bytes());
        assert_eq!((line(&model, 1), line(&model, 2)), (2, 8));
        // A linefeed on the region's bottom line scrolls only the region.
        model.feed(b"\x1b[5;1H\n");
        assert_eq!((line(&model, 1), line(&model, 2)), (1, 8), "outside the region nothing moves");
        // Reverse index on the region's top line scrolls the region back down.
        model.feed(b"\x1b[2;1H\x1bM");
        assert_eq!((line(&model, 1), line(&model, 2)), (2, 8));
        // A linefeed outside the region, even at the screen bottom, scrolls nothing.
        model.feed(b"\x1b[10;1H\n");
        assert_eq!((line(&model, 1), line(&model, 2)), (2, 8));
    }

    #[test]
    fn insert_and_delete_lines_shift_the_placements_below_the_cursor() {
        let mut model = Model::new(Size::validate(20, 10).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\x1b[3;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 2);
        model.feed(b"\x1b[3;1H\x1b[1L");
        assert_eq!(model.graphics.placements[0].line, 3, "IL pushes content down");
        // DL above the placement pulls it back up; DL on its own line would
        // delete it, because that line's content is removed.
        model.feed(b"\x1b[3;1H\x1b[1M");
        assert_eq!(model.graphics.placements[0].line, 2, "DL pulls it back up");
        // IL with the cursor outside the scroll region is ignored entirely.
        model.feed(b"\x1b[2;5r\x1b[9;1H\x1b[1L");
        assert_eq!(model.graphics.placements[0].line, 2);
    }

    #[test]
    fn erase_display_deletes_visible_or_scrollback_placements() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        let line = |model: &Model, id: u32| {
            model
                .graphics
                .placements
                .iter()
                .find(|p| p.image == id)
                .unwrap()
                .line
        };
        model.feed(b"\x1b[1;1H");
        model.feed(place(1).as_bytes());
        model.feed("\r\n".repeat(8).as_bytes());
        model.feed(b"\x1b[1;1Hx");
        model.feed(place(2).as_bytes());
        assert_eq!((line(&model, 1), line(&model, 2)), (-4, 0));
        // ED 2 keeps scrollback images but moves them up by the viewport
        // used rows preserved in history: one occupied row here.
        model.feed(b"\x1b[2J");
        assert_eq!(line(&model, 1), -5, "scrollback placement follows the cleared text");
        assert!(!model.graphics.placements.iter().any(|p| p.image == 2));
        // ED 3 removes the placements that live in scrollback.
        model.feed(b"\x1b[3J");
        assert!(model.graphics.placements.is_empty());
        assert!(
            model.graphics.images.contains_key(&1) && model.graphics.images.contains_key(&2),
            "named image data is not freed by ED"
        );
        // ED 2 on the alternate screen deletes its visible placements.
        model.feed(b"\x1b[?1049h\x1b[1;1H");
        model.feed(place(3).as_bytes());
        model.feed(b"\x1b[2J");
        assert!(model.graphics.placements.is_empty());
    }

    #[test]
    fn alternate_erase_history_preserves_main_scrollback_placements() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(place(1).as_bytes());
        model.feed("\r\n".repeat(5).as_bytes());
        let line = model.graphics.placements[0].line;
        let history = model.term.screen().history.len();
        assert!(line < 0 && history > 0);

        model.feed(b"\x1b[?1049h\x1b[3J");
        assert_eq!(model.graphics.placements.len(), 1);
        assert_eq!(model.graphics.placements[0].line, line);

        model.feed(b"\x1b[?1049l");
        assert_eq!(model.term.screen().history.len(), history);
        model.feed(b"\x1b[3J");
        assert!(model.term.screen().history.is_empty());
        assert!(model.graphics.placements.is_empty());
    }

    #[test]
    fn resize_reflow_shifts_main_placements_by_the_history_delta() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\x1b[1;1H");
        model.feed(place(1).as_bytes());
        model.feed(b"\x1b[5;1H");
        model.feed(place(2).as_bytes());
        assert_eq!((model.graphics.placements[0].line, model.graphics.placements[1].line), (0, 4));
        // Shrinking by two rows reflows those lines into history: every
        // placement moves up by two; the top one lands in scrollback.
        let size = Size::validate(20, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        let snapshot = model.snapshot(None);
        assert_eq!(model.graphics.placements[0].line, -2);
        assert_eq!(model.graphics.placements[1].line, 2);
        assert_eq!(snapshot["images"].as_array().unwrap().len(), 1, "only the viewport image shows");
        // Growing back restores the scrollback placement to the viewport.
        let size = Size::validate(20, 5).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        model.snapshot(None);
        assert_eq!(model.graphics.placements[0].line, 0);
    }
    #[test]
    fn column_resize_reflow_keeps_placement_on_its_anchor_row() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"abcdefghijklmnopqrst\r\nabcdefghijklmnopqrst\x1b[3;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 2);
        let size = Size::validate(10, 5).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        let snapshot = model.snapshot(None);
        assert_eq!(model.graphics.placements[0].line, 4, "the two full rows each split in two");
        assert_eq!(snapshot["images"][0]["row"], 4);
    }
    #[test]
    fn column_reflow_tracks_a_placement_on_a_wrapped_continuation() {
        let mut model = Model::new(Size::validate(20, 6).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"abcdefghijklmnopqrstabcdefghijklmnopqrst\x1b[2;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 1);
        for (cols, expected) in [(10, 2), (20, 1)] {
            let size = Size::validate(cols, 6).unwrap();
            model.resize_grid(size);
            model.size = size;
            model.revision += 1;
            assert_eq!(model.graphics.placements[0].line, expected, "resize to {cols} columns");
        }
    }
    #[test]
    fn row_resize_with_history_eviction_keeps_the_placement_index() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 2);
        model.cell_px = (8, 16);
        model.feed("\r\n".repeat(8).as_bytes());
        model.feed(place(1).as_bytes());
        assert_eq!(model.term.screen().history.len(), 2);
        assert_eq!(model.graphics.placements[0].line, 4);
        let size = Size::validate(20, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        assert_eq!(model.graphics.placements[0].line, 2);
    }
    #[test]
    fn resize_preserves_a_placement_straddling_the_oldest_history_row() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 2);
        model.cell_px = (8, 16);
        model.feed(place(1).as_bytes());
        model.graphics.placements[0].rows = 5;
        model.feed("\r\n".repeat(6).as_bytes());
        assert_eq!(model.graphics.placements[0].line, -4);
        assert_eq!(model.term.screen().history.len(), 2);
        let size = Size::validate(10, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        assert_eq!(model.graphics.placements.len(), 1, "the image still spans into retained history");
        assert_eq!(model.graphics.placements[0].line, -4);
    }
    #[test]
    fn resize_drops_placements_on_discarded_viewport_rows() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\x1b[5;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 4);
        // Cursor at the top: shrinking discards the bottom viewport rows
        // instead of reflowing them into history. The placement anchored on
        // the discarded row must be deleted, not hidden until the next grow.
        model.feed(b"\x1b[1;1H");
        let size = Size::validate(20, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        model.snapshot(None);
        assert!(model.graphics.placements.is_empty(), "placement on a discarded row must not survive");
        // Growing back must not resurrect it.
        let size = Size::validate(20, 5).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        let snapshot = model.snapshot(None);
        assert!(model.graphics.placements.is_empty());
        assert_eq!(snapshot["images"].as_array().unwrap().len(), 0);
    }
    #[test]
    fn resize_drops_alternate_placements_on_discarded_viewport_rows() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\x1b[?1049h\x1b[5;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 4);
        assert!(model.graphics.placements[0].alt);
        // Cursor at the top: shrinking discards the bottom viewport rows
        // instead of reflowing them into history. The placement anchored on
        // the discarded row must be deleted, not hidden until the next grow.
        model.feed(b"\x1b[1;1H");
        let size = Size::validate(20, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        model.snapshot(None);
        assert!(model.graphics.placements.is_empty(), "placement on a discarded row must not survive");
        // Growing back must not resurrect it.
        let size = Size::validate(20, 5).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        let snapshot = model.snapshot(None);
        assert!(model.graphics.placements.is_empty());
        assert_eq!(snapshot["images"].as_array().unwrap().len(), 0);
    }
    #[test]
    fn resize_moves_retained_alternate_placements_with_their_rows() {
        let mut model = Model::new(Size::validate(20, 5).unwrap(), 50);
        model.cell_px = (8, 16);
        model.feed(b"\x1b[?1049h\x1b[5;1H");
        model.feed(place(1).as_bytes());
        assert_eq!(model.graphics.placements[0].line, 4);
        assert!(model.graphics.placements[0].alt);
        // Keep the cursor at the bottom: shrinking drops the top two rows,
        // so the image must move with its retained row rather than disappear.
        let size = Size::validate(20, 3).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        let snapshot = model.snapshot(None);
        assert_eq!(model.graphics.placements[0].line, 2);
        assert_eq!(snapshot["images"].as_array().unwrap().len(), 1);
        // The alternate screen has no history to restore when growing.
        let size = Size::validate(20, 5).unwrap();
        model.resize_grid(size);
        model.size = size;
        model.revision += 1;
        model.snapshot(None);
        assert_eq!(model.graphics.placements[0].line, 2);
    }
    /// (text, wide) of the cell at `row`, `col` in a full snapshot.
    fn cell_at(snapshot: &Value, row: usize, col: usize) -> (String, bool) {
        let cell = snapshot["cells"].as_array().unwrap().iter().find(|c| c["row"] == row && c["col"] == col).unwrap();
        (cell["text"].as_str().unwrap().to_string(), cell["wide"] == true)
    }
    #[test]
    fn cjk_and_fullwidth_characters_take_two_columns_and_keep_neighbours_aligned() {
        let mut model = Model::new(Size::validate(20, 12).unwrap(), 100);
        let rows = ["a中b", "ひらがな", "한글a", "「，。」", "ＡＢx", "\u{1112}\u{1161}x", "ｱｲｳ"];
        for (row, text) in rows.iter().enumerate() { model.feed(format!("\x1b[{};1H{text}", row + 1).as_bytes()); }
        let snap = model.snapshot(None);
        assert_eq!(cell_at(&snap, 0, 0), ("a".into(), false));
        assert_eq!(cell_at(&snap, 0, 1), ("中".into(), true));
        assert_eq!(cell_at(&snap, 0, 3), ("b".into(), false));
        for (col, ch) in [(0, "ひ"), (2, "ら"), (4, "が"), (6, "な")] { assert_eq!(cell_at(&snap, 1, col), (ch.into(), true)); }
        assert_eq!(cell_at(&snap, 2, 0), ("한".into(), true));
        assert_eq!(cell_at(&snap, 2, 2), ("글".into(), true));
        assert_eq!(cell_at(&snap, 2, 4), ("a".into(), false));
        for (col, ch) in [(0, "「"), (2, "，"), (4, "。"), (6, "」")] { assert_eq!(cell_at(&snap, 3, col), (ch.into(), true)); }
        assert_eq!(cell_at(&snap, 4, 0), ("Ａ".into(), true));
        assert_eq!(cell_at(&snap, 4, 2), ("Ｂ".into(), true));
        assert_eq!(cell_at(&snap, 4, 4), ("x".into(), false));
        // Conjoining jamo share one two-column cell, kept as typed (the renderer composes them when drawing).
        assert_eq!(cell_at(&snap, 5, 0), ("\u{1112}\u{1161}".into(), true));
        assert_eq!(cell_at(&snap, 5, 2), ("x".into(), false));
        // Halfwidth katakana stay single-column.
        for (col, ch) in [(0, "ｱ"), (1, "ｲ"), (2, "ｳ")] { assert_eq!(cell_at(&snap, 6, col), (ch.into(), false)); }
    }
    #[test]
    fn combining_marks_and_ambiguous_width_symbols_stay_single_column() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        model.feed("\x1b[1;1He\u{301}x\x1b[2;1H→●○│x".as_bytes());
        let snap = model.snapshot(None);
        assert_eq!(cell_at(&snap, 0, 0), ("e\u{301}".into(), false));
        assert_eq!(cell_at(&snap, 0, 1), ("x".into(), false));
        for (col, ch) in [(0, "→"), (1, "●"), (2, "○"), (3, "│"), (4, "x")] { assert_eq!(cell_at(&snap, 1, col), (ch.into(), false)); }
    }
    #[test]
    fn emoji_sequences_follow_the_wcwidth_model_that_grapheme_mode_off_implies() {
        let mut model = Model::new(Size::validate(20, 4).unwrap(), 100);
        // Apps only get grapheme-cluster widths after DECRQM reports mode 2027; it is unsupported, so each wide
        // scalar takes its own two columns and VS16 does not widen a narrow base. Cursor maths in apps then agrees.
        assert_eq!(model.feed(b"\x1b[?2027$p"), b"\x1b[?2027;0$y");
        model.feed("\x1b[1;1H😀x\x1b[2;1H❤\u{fe0f}x\x1b[3;1H👨\u{200d}👩x".as_bytes());
        let snap = model.snapshot(None);
        assert_eq!(cell_at(&snap, 0, 0), ("😀".into(), true));
        assert_eq!(cell_at(&snap, 0, 2), ("x".into(), false));
        assert_eq!(cell_at(&snap, 1, 0), ("❤\u{fe0f}".into(), false));
        assert_eq!(cell_at(&snap, 1, 1), ("x".into(), false));
        assert_eq!(cell_at(&snap, 2, 0), ("👨\u{200d}".into(), true));
        assert_eq!(cell_at(&snap, 2, 2), ("👩".into(), true));
        assert_eq!(cell_at(&snap, 2, 4), ("x".into(), false));
    }
    #[test]
    fn snapshot_text_matches_in_keyed_compact_and_binary_cells() {
        let mut model = Model::new(Size::validate(16, 1).unwrap(), 100);
        model.feed("\"\\é界🍀e\u{301}\x1b[8mx\u{301}\x1b[0m".as_bytes());
        let expected = ["\"", "\\", "é", "界", "", "🍀", "", "e\u{301}", " "];
        for compact in [false, true] {
            let (snapshot, _) = model.build_snapshot(None, compact, true).unwrap().unwrap();
            assert_eq!(snapshot.cells.len(), expected.len());
            assert_eq!(
                snapshot.lines[0],
                format!("{}{}", expected.concat(), " ".repeat(7))
            );
            for (cell, text) in snapshot.cells.iter().zip(expected) {
                assert_eq!(
                    matches!(cell.text, CellText::Scalar(_)),
                    text.chars().count() == 1
                );
                let encoded = serde_json::to_value(cell).unwrap();
                assert_eq!(
                    if compact {
                        &encoded[2]
                    } else {
                        &encoded["text"]
                    },
                    text
                );
                let mut block = Vec::new();
                assert!(push_binary_cell(&mut block, cell));
                assert_eq!(usize::from(block[15]), text.len());
                assert_eq!(&block[16..], text.as_bytes());
            }
        }
    }
    #[test]
    fn binary_cell_encoding_is_exact_and_rejects_oversized_text() {
        let cell = CellOut { compact: true, row: -1, col: 7, text: CellText::Text("e\u{301}".into()), fg: [1, 2, 3],
            bg: [4, 5, 6], attrs: 0x0104, ucolor: Some([7, 8, 9]), link: Some(3) };
        let mut block = Vec::new();
        assert!(push_binary_cell(&mut block, &cell));
        assert_eq!(block, [
            0xff, 0xff, 0xff, 0xff, // row -1, little-endian
            7, 0,                   // col
            1, 2, 3, 4, 5, 6,       // fg, bg
            0x04, 0x01,             // attrs
            3,                      // presence: ucolor + link
            7, 8, 9,                // ucolor
            3, 0, 0, 0,             // link index
            3, b'e', 0xcc, 0x81,    // text_len + UTF-8
        ]);
        // A cell over 255 text bytes cannot be represented; the caller keeps JSON cells instead.
        let long = CellOut { text: CellText::Text("a".repeat(256).into()), ..cell };
        let mut block = Vec::new();
        assert!(!push_binary_cell(&mut block, &long));
        assert!(block.is_empty(), "a rejected cell must not leave a partial block");
    }
    /// Feeds `steps` the way a polling client does, merging each snapshot into a client copy and checking it
    /// against a second model that saw the same bytes and answers with a full snapshot. Returns each snapshot
    /// with the number of visible cells its hash pass actually read.
    fn certified_steps(steps: &[&[u8]], cols: usize, rows: usize) -> Vec<(Value, usize)> {
        let size = Size::validate(cols, rows).unwrap();
        let mut model = Model::new(size, 100);
        let mut client: (Vec<Value>, Vec<String>) = (Vec::new(), Vec::new());
        let mut since = None;
        let mut sent = Vec::new();
        for (index, step) in steps.iter().enumerate() {
            model.feed(step);
            let snapshot = model.snapshot(since);
            apply(&mut client, &snapshot, cols);
            since = snapshot["revision"].as_u64();
            let mut fresh = Model::new(size, 100);
            for earlier in &steps[..=index] {
                fresh.feed(earlier);
            }
            let full = fresh.snapshot(None);
            let mut expected: Vec<Value> = full["cells"].as_array().unwrap().clone();
            expected.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
            assert_eq!(client.0, expected, "cells diverged after step {index}");
            let lines: Vec<String> = full["lines"]
                .as_array()
                .unwrap()
                .iter()
                .map(|l| l.as_str().unwrap().to_string())
                .collect();
            assert_eq!(client.1, lines, "lines diverged after step {index}");
            sent.push((snapshot, model.scanned_cells));
        }
        sent
    }
    #[test]
    fn an_unchanged_screen_reuses_its_row_hashes_without_reading_cells() {
        let mut model = Model::new(Size::validate(12, 3).unwrap(), 100);
        model.feed(b"one\r\ntwo\r\nthree");
        let first = model.snapshot(None);
        assert_eq!(
            model.scanned_cells, 36,
            "a full snapshot reads every visible cell"
        );
        // A pen reset writes no cell, so every row keeps its identity and generation.
        model.feed(b"\x1b[0m");
        let snapshot = model.snapshot(first["revision"].as_u64());
        assert_eq!(snapshot["partial"], true);
        assert_eq!(snapshot["dirty"], json!([]));
        assert_eq!(
            snapshot["lines"],
            json!([]),
            "an unchanged partial carries no row text"
        );
        assert!(snapshot.get("shift").is_none());
        assert_eq!(model.scanned_cells, 0, "certified rows are never rescanned");
    }
    #[test]
    fn a_styled_row_survives_while_another_row_changes() {
        let steps: [&[u8]; 2] = [
                b"\x1b[1;4:3;58;5;9mA\x1b]8;;https://a.test/x\x07L\x1b]8;;\x07\x1b[0m\x1b[38;2;10;20;30mT\r\nplain",
                b"\x1b[3;1Hdirty",
            ];
        let sent = certified_steps(&steps, 20, 3);
        assert_eq!(sent[1].0["partial"], true);
        assert_eq!(
            sent[1].0["dirty"],
            json!([2]),
            "only the changed row is sent"
        );
        assert_eq!(sent[1].1, 20, "one rescanned row, not the grid");
        // The reused rows keep valid hyperlink indices into the retained table.
        assert_eq!(sent[1].0["links"], sent[0].0["links"]);
    }
    #[test]
    fn an_osc4_palette_change_repaints_certified_rows() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed(b"\x1b[31mred");
        let first = model.snapshot(None);
        let before = first["cells"][0]["fg"].clone();
        assert_ne!(before, json!([255, 0, 0]));
        // OSC 4 rewrites palette slot 1 without writing a single cell, so no generation moves.
        model.feed(b"\x1b]4;1;rgb:ff/00/00\x07");
        let snapshot = model.snapshot(first["revision"].as_u64());
        assert_eq!(
            snapshot["cells"][0]["fg"],
            json!([255, 0, 0]),
            "a reused hash would have kept the old red"
        );
        assert_eq!(model.scanned_cells, 20, "a palette change rescans the grid");
    }
    #[test]
    fn an_osc11_override_and_its_reset_repaint_certified_rows() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 100);
        model.feed(b"text");
        let first = model.snapshot(None);
        let plain_cells = first["cells"].as_array().unwrap().len();
        let mut since = first["revision"].as_u64();
        // The program's default background stops matching the host's clear colour, so blank cells are
        // sent explicitly instead of being omitted behind `lines`.
        model.feed(b"\x1b]11;rgb:00/00/ff\x07");
        let overridden = model.snapshot(since);
        assert!(
            overridden["cells"].as_array().unwrap().len() > plain_cells,
            "blank cells now carry a colour"
        );
        assert_eq!(overridden["cells"][0]["bg"], json!([0, 0, 255]));
        since = overridden["revision"].as_u64();
        // OSC 111 restores the host background, so the blank cells are omitted again.
        model.feed(b"\x1b]111\x07");
        let restored = model.snapshot(since);
        assert_eq!(restored["cells"].as_array().unwrap().len(), plain_cells);
    }
    #[test]
    fn reverse_video_repaints_certified_rows_and_matches_a_fresh_snapshot() {
        let steps: [&[u8]; 4] = [b"\x1b[31;44mhello", b"\x1b[?5h", b"\x1b[?5l", b"\x1b[?5h"];
        let sent = certified_steps(&steps, 12, 3);
        // Every row repaints, so the partial buys nothing and the answer is a full snapshot.
        assert!(sent[1].0.get("partial").is_none());
        assert_eq!(
            sent[1].0["cells"].as_array().unwrap().len(),
            36,
            "DECSCNM repaints every row"
        );
        assert_eq!(
            sent[1].1, 36,
            "DECSCNM rescans rather than reusing the swapped-off hashes"
        );
        assert_eq!(
            sent[2].0["cells"][0]["fg"], sent[0].0["cells"][0]["fg"],
            "switching back restores the foreground"
        );
        assert_eq!(
            sent[2].0["cells"][0]["bg"], sent[0].0["cells"][0]["bg"],
            "switching back restores the background"
        );
    }
    #[test]
    fn adding_and_removing_a_selection_repaints_certified_rows() {
        let mut model = Model::new(Size::validate(12, 3).unwrap(), 100);
        model.feed(b"alpha\r\nbeta\r\ngamma");
        let first = model.snapshot(None);
        let mut since = first["revision"].as_u64();
        // A drag selects row 1 without touching a cell.
        model
            .term
            .screen_mut()
            .select(Position { row: 1, col: 0 }, Position { row: 1, col: 3 });
        model.revision += 1;
        let selected = model.snapshot(since);
        assert_eq!(selected["partial"], true);
        assert_eq!(
            selected["dirty"],
            json!([1]),
            "only the selected row is sent"
        );
        assert!(selected["cells"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["row"] == 1 && c["selected"] == true));
        // The appearance stamp is global: the change costs a full rescan, but only the row that
        // actually repaints goes on the wire.
        assert_eq!(model.scanned_cells, 36);
        since = selected["revision"].as_u64();
        model.term.screen_mut().selection = None;
        model.revision += 1;
        let cleared = model.snapshot(since);
        assert_eq!(cleared["dirty"], json!([1]));
        assert!(
            !cleared["cells"]
                .as_array()
                .unwrap()
                .iter()
                .any(|c| c["selected"] == true),
            "the highlight is gone"
        );
    }
    #[test]
    fn the_text_prefilter_agrees_with_the_full_line_scan() {
        let mut model = Model::new(Size::validate(12, 4).unwrap(), 100);
        model.term.enable_grapheme_support(true);
        model.feed("plain ascii\r\n中文wide中\r\ne\u{301}cole cafe\u{301}\r\n👩\u{200d}💻 dev\r\nwrapped line that is long\r\n\x1b[5Cgap\r\n".as_bytes());
        let queries = [
            "a", "ascii", "中", "文w", "e\u{301}", "\u{301}", "e", "cafe", "👩", "\u{200d}", "dev", "d l", "long", "gap", " ", "zz",
            "ine th", "wrapped line",
        ];
        let top = -(model.term.screen().history.len() as i32);
        let bottom = model.term.rows() as i32 - 1;
        let mut hits = 0;
        for line in top..=bottom {
            for query in queries {
                let full: Vec<_> = line_text(&model.term, line)
                    .map(|text| match_spans(&text, query).into_iter().map(|span| (span.col, span.end_col)).collect())
                    .unwrap_or_default();
                assert_eq!(line_contains(&model.term, line, query), !full.is_empty(), "line {line} query {query:?}");
                assert_eq!(line_matches(&model.term, line, query), full, "line {line} query {query:?}");
                hits += full.len();
            }
        }
        assert!(hits > 20, "the cases must hit: {hits}");
        assert!(!line_contains(&model.term, bottom + 1, "a"));
    }
    #[test]
    fn match_spans_bisection_agrees_with_a_linear_glyph_scan() {
        // The reference: the glyph holding each end, found by scanning back from the line end.
        fn linear(line: &LineText, query: &str) -> Vec<(usize, usize, usize, usize)> {
            let mut found = Vec::new();
            let mut from = 0usize;
            while from < line.text.len() {
                let Some(pos) = line.text[from..].find(query) else { break };
                let (start, end) = (from + pos, from + pos + query.len());
                let start_glyph = line.glyphs.iter().rev().find(|glyph| glyph.0 <= start);
                let end_glyph = line.glyphs.iter().rev().find(|glyph| glyph.0 < end);
                if let (Some((_, col, _)), Some((_, end_col, width))) = (start_glyph, end_glyph) {
                    found.push((start, end, *col, end_col + width));
                }
                from = end;
            }
            found
        }
        let mut model = Model::new(Size::validate(16, 6).unwrap(), 100);
        model.term.enable_grapheme_support(true);
        model.feed("aaaaaaaaaaaaaaaa\r\n中a中aa中\r\ne\u{301}\u{301}e\u{301}e\u{301}a\r\n👩\u{200d}💻a👩\u{200d}💻\r\n\x1b[3Ca\x1b[2Caa\r\n".as_bytes());
        let mut hits = 0;
        for line in 0..model.term.rows() as i32 {
            let text = line_text(&model.term, line).unwrap();
            assert!(text.glyphs.windows(2).all(|pair| pair[0].0 < pair[1].0), "glyph offsets must strictly increase");
            for query in ["a", "aa", "中", "中a", "e", "\u{301}", "\u{301}e", "\u{200d}", "💻a", " ", "  a"] {
                let spans: Vec<_> = match_spans(&text, query).into_iter().map(|s| (s.start_byte, s.end_byte, s.col, s.end_col)).collect();
                assert_eq!(spans, linear(&text, query), "line {line} query {query:?}");
                hits += spans.len();
                // The per-cell cover answers what scanning the spans answered.
                let ranges = vec![spans.iter().map(|span| (span.2, span.3)).collect::<Vec<_>>()];
                let cover = search_cover(&ranges);
                for col in 0..20 {
                    let scanned = ranges[0].iter().any(|(start, end)| col >= *start && col < *end);
                    assert_eq!(search_marks(&cover, None, 0, col, 0).0, scanned, "line {line} query {query:?} col {col}");
                }
            }
        }
        assert!(hits > 40, "the cases must hit: {hits}");
    }
    #[test]
    fn adding_and_removing_a_search_mark_repaints_certified_rows() {
        let mut model = Model::new(Size::validate(12, 3).unwrap(), 100);
        model.feed(b"alpha\r\nbeta\r\nalpha again");
        let first = model.snapshot(None);
        let mut since = first["revision"].as_u64();
        let (row_id, generation) = {
            let row = model.term.screen().line(2).unwrap();
            (row.id, row.generation)
        };
        model.find = Some(FindMark {
            query: "alpha".into(),
            line: 2,
            start_col: 0,
            end_col: 5,
            row_id,
            generation,
        });
        model.revision += 1;
        let marked = model.snapshot(since);
        assert_eq!(marked["partial"], true);
        assert_eq!(marked["dirty"], json!([0, 2]), "both hits repaint");
        assert!(marked["cells"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["search"] == true));
        assert!(marked["cells"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["active_search"] == true));
        since = marked["revision"].as_u64();
        model.find = None;
        model.revision += 1;
        let cleared = model.snapshot(since);
        assert_eq!(cleared["dirty"], json!([0, 2]));
        assert!(!cleared["cells"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["search"] == true || c["active_search"] == true));
    }
    #[test]
    fn ed2_ed3_and_ris_never_reuse_a_forgotten_row() {
        let steps: [&[u8]; 6] = [
            b"keep\r\nthis",
            b"\x1b[2J",
            b"\x1b[Hafter",
            b"\x1b[3J",
            b"\x1bctop",
            b"\x1bc",
        ];
        let sent = certified_steps(&steps, 12, 3);
        assert_eq!(
            sent[1].0["cells"].as_array().unwrap().len(),
            0,
            "ED2 leaves a blank screen"
        );
        assert_eq!(
            sent[2].0["cells"].as_array().unwrap().len(),
            5,
            "the next glyphs land on the cleared grid"
        );
        assert_eq!(
            sent[3].0["dirty"],
            json!([]),
            "ED3 clears scrollback, so no row repaints"
        );
        assert_eq!(
            sent[5].0["cells"].as_array().unwrap().len(),
            0,
            "RIS leaves a blank screen"
        );
    }
    #[test]
    fn a_scroll_reuses_only_unmodified_rows_from_the_sent_viewport() {
        let steps: [&[u8]; 3] = [b"one\r\ntwo\r\nthree", b"\r\nfour", b"\r\nfive\r\nsix"];
        let sent = certified_steps(&steps, 12, 3);
        assert_eq!(sent[1].0["partial"], true);
        assert_eq!(sent[1].0["shift"], 1);
        assert_eq!(
            sent[1].0["dirty"],
            json!([2]),
            "the rows Swift shifts up stay out of the wire"
        );
        assert_eq!(sent[1].1, 12, "only the exposed row needs hashing");
        assert_eq!(sent[2].1, 24, "two new rows with one surviving row");

        let sent = certified_steps(
            &[
                b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix",
                b"\r\nseven\x1b[2;1HX",
                b"\x1b[2;6r\x1b[6;1H\neight\x1b[1;1Hstatus",
            ],
            12,
            6,
        );
        assert_eq!(
            sent[1].1, 24,
            "the edited row moved but its generation changed"
        );
        assert_eq!(sent[1].0["dirty"], json!([1, 5]));
        assert_eq!(sent[2].1, 24, "the status row and the exposed row changed");
        assert_eq!(sent[2].0["dirty"], json!([0, 5]));
    }
    #[test]
    fn moved_hashes_do_not_enable_shifts_for_legacy_clients() {
        let mut model = Model::new(Size::validate(12, 4).unwrap(), 100);
        model.feed(b"one\r\ntwo\r\nthree\r\nfour");
        let first = model.snapshot(None);
        model.feed(b"\r\nfive");
        let since = first["revision"].as_u64();
        let (snapshot, _) = model.build_snapshot(since, false, false).unwrap().unwrap();
        assert_eq!(model.scanned_cells, 12);
        assert!(snapshot.shift.is_none());
        let full = model.snapshot(None);
        assert_eq!(json!(snapshot.cells), full["cells"]);
        assert_eq!(json!(snapshot.lines), full["lines"]);
    }
    #[test]
    fn scrolled_hashes_do_not_carry_position_dependent_highlights() {
        for search in [false, true] {
            let mut model = Model::new(Size::validate(12, 4).unwrap(), 100);
            model.feed(b"hit1\r\nhit2\r\nhit3\r\nhit4");
            let mark = |model: &mut Model| {
                if search {
                    model.search("hit", FindDirection::Latest);
                } else {
                    let pos = Position { row: 2, col: 0 };
                    model.term.screen_mut().select(pos, pos);
                }
            };
            mark(&mut model);
            let first = model.snapshot(None);
            let mut client = (Vec::new(), Vec::new());
            apply(&mut client, &first, 12);
            model.feed(b"\r\nhit5");
            // The active hit can have exactly the old coordinates on a different row.
            if search {
                mark(&mut model);
            }
            let next = model.snapshot(first["revision"].as_u64());
            assert_eq!(model.scanned_cells, 48, "search={search}");
            apply(&mut client, &next, 12);
            let full = model.snapshot(None);
            assert_eq!(client.0, *full["cells"].as_array().unwrap());
            assert_eq!(json!(client.1), full["lines"]);
        }
    }
    #[test]
    fn highlights_survive_history_eviction_above_stationary_rows() {
        let mut model = Model::new(Size::validate(12, 5).unwrap(), 2);
        model.feed(b"old\r\nold\r\nhit1\r\nhit2\r\nhit3\r\nhit4\r\nhit5");
        let point = Position { row: 3, col: 0 };
        model.term.screen_mut().select(point, point);
        model.search("hit", FindDirection::Latest);
        let first = model.snapshot(None);
        let mut client = (Vec::new(), Vec::new());
        apply(&mut client, &first, 12);
        let mut since = first["revision"].as_u64();
        for digit in b'6'..=b'9' {
            model.feed(b"\x1b[1;3r\x1b[3;1H\nhit");
            model.feed(&[digit]);
            assert_eq!(model.term.screen().history.len(), 2);
            let change = model.snapshot(since);
            apply(&mut client, &change, 12);
            let full = model.snapshot(None);
            assert_eq!(client.0, *full["cells"].as_array().unwrap());
            assert_eq!(json!(client.1), full["lines"]);
            since = full["revision"].as_u64();
        }
    }
    #[test]
    fn a_selection_at_the_same_history_index_can_move_on_screen() {
        let mut model = Model::new(Size::validate(12, 5).unwrap(), 100);
        model.feed(b"one\r\ntwo\r\nthree\r\nfour\r\nfive");
        let start = Position { row: 3, col: 0 };
        model.term.screen_mut().select(start, start);
        let first = model.snapshot(None);
        let mut client = (Vec::new(), Vec::new());
        apply(&mut client, &first, 12);
        // Scroll only the top three rows to history, then reselect at the same absolute
        // index. Row 3 is stationary, but its old selection must disappear.
        model.feed(b"\x1b[1;3r\x1b[3;1H\nnew");
        let end = Position { row: 2, col: 0 };
        model.term.screen_mut().select(end, end);
        assert_eq!(model.term.screen().selection_range(), Some((start, start)));
        let changed = model.snapshot(first["revision"].as_u64());
        apply(&mut client, &changed, 12);
        let full = model.snapshot(None);
        assert_eq!(client.0, *full["cells"].as_array().unwrap());
    }
    #[test]
    fn a_resize_reflow_drops_the_certificate_and_matches_a_fresh_snapshot() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        model.feed(b"abcdefghijklmnop");
        let first = model.snapshot(None);
        // Reflow moves cells between rows without moving their generation and keeps their ids.
        model.resize_grid(Size::validate(10, 4).unwrap());
        model.size = Size::validate(10, 4).unwrap();
        model.revision += 1;
        let resized = model.snapshot(first["revision"].as_u64());
        assert!(
            resized.get("partial").is_none(),
            "a new grid is always a full snapshot"
        );
        assert_eq!(model.scanned_cells, 40);
        let mut client = (Vec::new(), Vec::new());
        apply(&mut client, &resized, 10);
        let mut fresh = Model::new(Size::validate(20, 3).unwrap(), 100);
        fresh.feed(b"abcdefghijklmnop");
        fresh.resize_grid(Size::validate(10, 4).unwrap());
        fresh.size = Size::validate(10, 4).unwrap();
        let full = fresh.snapshot(None);
        let mut expected: Vec<Value> = full["cells"].as_array().unwrap().clone();
        expected.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
        assert_eq!(client.0, expected);
    }
    #[test]
    fn alternate_resize_back_to_the_sent_geometry_drops_stale_row_certificates() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        model.feed(b"\x1b[?1049habcdefghijklmnopqrst");
        let first = model.snapshot(None);
        let since = first["revision"].as_u64();
        let mut client = (Vec::new(), Vec::new());
        apply(&mut client, &first, 20);

        for cols in [10, 20] {
            let size = Size::validate(cols, 3).unwrap();
            model.resize_grid(size);
            model.size = size;
            model.revision += 1;
        }
        let resized = model.snapshot(since);
        apply(&mut client, &resized, 20);

        let mut fresh = Model::new(Size::validate(20, 3).unwrap(), 100);
        fresh.feed(b"\x1b[?1049habcdefghijklmnopqrst");
        for cols in [10, 20] {
            let size = Size::validate(cols, 3).unwrap();
            fresh.resize_grid(size);
            fresh.size = size;
        }
        let full = fresh.snapshot(None);
        let mut expected: Vec<Value> = full["cells"].as_array().unwrap().clone();
        expected.sort_by_key(|c| (c["row"].as_u64().unwrap(), c["col"].as_u64().unwrap()));
        assert_eq!(client.0, expected, "truncated cells must not survive the round trip");
    }
    #[test]
    fn resize_invalidates_a_snapshot_that_commits_late() {
        let mut model = Model::new(Size::validate(20, 3).unwrap(), 100);
        model.feed(b"\x1b[?1049habcdefghijklmnopqrst");
        let (_value, commit) = model.build_snapshot(None, true, true).unwrap().unwrap();
        let revision = commit.revision;
        for cols in [10, 20] {
            let size = Size::validate(cols, 3).unwrap();
            model.resize_grid(size);
            model.size = size;
            model.revision += 1;
        }
        model.commit_snapshot(commit);
        assert!(model.sent.is_none(), "a pre-resize build cannot certify the resized cells");
        let snapshot = model.snapshot(Some(revision));
        assert!(snapshot.get("partial").is_none());
        assert_eq!(snapshot["cells"].as_array().unwrap().len(), 10);
    }
    #[test]
    fn a_crowded_link_table_drops_the_certificate_for_the_next_poll() {
        let size = Size::validate(24, 24).unwrap();
        let mut model = Model::new(size, 200);
        // Five distinct targets on every row: the retained table starts below the crowded threshold.
        let mut burst = String::new();
        for row in 1..=24 {
            for col in 1..=5 {
                burst.push_str(&format!(
                    "\x1b[{};{}H\x1b]8;;https://h/{row}/{col}\x07x\x1b]8;;\x07",
                    row, col
                ));
            }
        }
        model.feed(burst.as_bytes());
        let first = model.snapshot(None);
        assert_eq!(model.links.len(), 120);
        // One more target on twenty of the rows pushes the table past MAX_LINKS / 2 on a partial build;
        // the four untouched rows keep the answer partial instead of a full snapshot.
        let mut more = String::new();
        for row in 1..=20 {
            more.push_str(&format!(
                "\x1b[{};6H\x1b]8;;https://h/{row}/6\x07x\x1b]8;;\x07",
                row
            ));
        }
        model.feed(more.as_bytes());
        let snapshot = model.snapshot(first["revision"].as_u64());
        assert_eq!(snapshot["partial"], true);
        assert!(model.links.len() > MAX_LINKS / 2);
        assert!(
            model.sent.is_none(),
            "a crowded table drops the baseline and its certificate"
        );
        model.feed(b"\x1b[1;1HZ");
        let retry = model.snapshot(snapshot["revision"].as_u64());
        assert!(
            retry.get("partial").is_none(),
            "no diff against a dropped baseline"
        );
    }
    #[test]
    fn an_oversized_snapshot_drops_the_certificate_before_the_retry() {
        let mut model = Model::new(Size::validate(30, 4).unwrap(), 100);
        model.feed(b"alpha\r\nbeta");
        let first = model.snapshot(None);
        let since = first["revision"].as_u64().unwrap();
        model.feed(b"\r\ngamma");
        assert!(model.snapshot_json_within(Some(since), true, 16).is_err());
        assert!(
            model.sent.is_none(),
            "a snapshot the client never received leaves no baseline"
        );
        let retry = model.snapshot(Some(since));
        assert!(
            retry.get("partial").is_none(),
            "the retry is a full snapshot"
        );
        assert_eq!(
            retry["cells"].as_array().unwrap().len(),
            14,
            "5 + 4 + 5 glyphs"
        );
    }
    #[test]
    fn a_placeholder_row_is_always_rescanned_so_its_fragments_survive() {
        let mut model = Model::new(Size::validate(30, 3).unwrap(), 100);
        model.cell_px = (8, 16);
        model.feed(
            format!("\x1b_Ga=t,f=24,s=2,v=2,i=5,q=2;{PIXEL}\x1b\\\x1b_Ga=p,U=1,i=5,c=2,r=1,q=2\x1b\\")
                .as_bytes(),
        );
        model.feed("\x1b[38;2;0;0;5m\u{10EEEE}\u{305}\u{305}\u{10EEEE}\x1b[0m!".as_bytes());
        let first = model.snapshot(None);
        let images = first["images"].as_array().unwrap().len();
        assert!(images > 0, "{first}");
        model.feed(b"\x1b[0m");
        let snapshot = model.snapshot(first["revision"].as_u64());
        assert_eq!(snapshot["dirty"], json!([]));
        // Fragment decoding reads the graphics state, which no cell generation covers, so the row that
        // holds the placeholders is rescanned even though its cells are unchanged.
        assert_eq!(
            model.scanned_cells, 30,
            "only the placeholder row is rescanned"
        );
        assert_eq!(
            snapshot["images"].as_array().unwrap().len(),
            images,
            "the fragments still reach the client"
        );

        model.feed(b"\x1b[3;1H\x1b[1T");
        let moved = model.snapshot(snapshot["revision"].as_u64());
        assert_eq!(
            model.scanned_cells, 60,
            "only the new row and the moved placeholder need hashing"
        );
        assert_eq!(moved["images"].as_array().unwrap().len(), images);
        assert_eq!(moved["images"][0]["row"], 1);
        assert_eq!(moved["images"], model.snapshot(None)["images"]);
    }

    #[test]
    fn snapshot_distinguishes_a_written_space_from_wide_wrap_padding() {
        for (input, padded) in [("abc界", true), ("abc 界", false)] {
            let mut model = Model::new(Size::validate(4, 2).unwrap(), 10);
            model.feed(input.as_bytes());
            let screen = model.snapshot(None);
            assert_eq!(screen["wrapped"], json!([0]));
            assert_eq!(screen.get("wrap_padding").is_some(), padded);
        }
    }

    #[test]
    fn recent_text_keeps_text_when_the_last_row_is_wrapped() {
        let mut model = Model::new(Size::validate(10, 2).unwrap(), 10);
        model.feed(b"abcdefghij\x1b[2;1Hklmno");
        model.term.screen_mut().rows[0].wrapped = true;
        model.term.screen_mut().rows[1].wrapped = true;
        let text = model.recent_text();
        assert_eq!(text.trim_end(), "abcdefghijklmno");
        assert!(!text.contains('\n'));
    }

    /// Model overhead over the bare engine for the PTY benchmark's payloads, in the worker's 8 KiB
    /// pieces. `cargo test --release -p akitty-core --lib model_feed_overhead -- --ignored --nocapture`.
    #[test]
    #[ignore = "benchmark; run explicitly in release mode"]
    fn model_feed_overhead() {
        let workloads = [
            ("ascii", "the quick brown fox jumps over the lazy dog 0123456789\r\n"),
            ("ansi", "\x1b[38;2;23;175;92mcolored output\x1b[0m regular output 0123456789\r\n"),
            ("unicode", "漢字かな한글 👩‍💻 e\u{301} terminal output\r\n"),
        ];
        for (label, pattern) in workloads {
            let payload = pattern.repeat((8 * 1024 * 1024) / pattern.len());
            let bytes = payload.as_bytes();
            let size = Size { cols: 120, rows: 40 };
            let mut engine = Vec::new();
            let mut model = Vec::new();
            let mut engine_1k = Vec::new();
            for sample in 0..12 {
                let mut term = Terminal::new(size.cols, size.rows, 0).unwrap();
                let start = std::time::Instant::now();
                for piece in bytes.chunks(8192) { term.feed(piece, 0, |_| {}); }
                let elapsed = start.elapsed().as_secs_f64();
                if sample >= 2 { engine.push(elapsed); }
                let mut term = Terminal::new(size.cols, size.rows, 0).unwrap();
                let start = std::time::Instant::now();
                for piece in bytes.chunks(1024) { term.feed(piece, 0, |_| {}); }
                let elapsed = start.elapsed().as_secs_f64();
                if sample >= 2 { engine_1k.push(elapsed); }
                let mut state = Model::new(size, 0);
                let start = std::time::Instant::now();
                for piece in bytes.chunks(8192) { state.feed(piece); }
                let elapsed = start.elapsed().as_secs_f64();
                if sample >= 2 { model.push(elapsed); }
            }
            engine.sort_by(f64::total_cmp);
            model.sort_by(f64::total_cmp);
            engine_1k.sort_by(f64::total_cmp);
            println!("FEED {label}: engine in 1 KiB pieces {:.1} MiB/s", bytes.len() as f64 / 1048576.0 / engine_1k[engine_1k.len() / 2]);
            let mib = bytes.len() as f64 / 1048576.0;
            let (e, m) = (engine[engine.len() / 2], model[model.len() / 2]);
            println!("FEED {label}: engine {:.1} MiB/s, model {:.1} MiB/s, model overhead {:.1}%",
                     mib / e, mib / m, (m / e - 1.0) * 100.0);
        }
    }
}
