//! Terminal behavior implemented against public terminal protocol specifications.
//!
//! Every input chunk is applied in order. Content movement events describe actual
//! grid mutations, so consumers never need to simulate scrolling a second time.

use crate::cell::{self, Cell, CellStyle, Color, Link, Palette, Protection, RecordPool, Style};
use crate::grapheme::{self, Join};
use crate::parser::{Action, Csi, Input, Parser, StringKind, Terminator};
use crate::screen::{Cursor, Position, Row, Screen};
use base64::Engine;
use std::ops::Range;
use std::sync::Arc;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

pub const MAX_CELLS: usize = 1_048_576;
pub const SYNC_TIMEOUT_MS: u64 = 150;
const MAX_SYNC_MEMORY: usize = 2 * 1024 * 1024;
/// Queue storage kept between synchronized frames; a larger frame releases its own.
const SYNC_RETAINED_ENTRIES: usize = 1024;
const SYNC_RETAINED_TEXT: usize = 64 * 1024;
/// Deferred CSI records kept for reuse, so their parameter storage is not reallocated.
const SYNC_SPARE_CSI: usize = 64;
/// ASCII bytes after a non-ASCII character that return a general run to the
/// packed path. The blank-suffix writer can hand off after one 64-bit word.
const ASCII_HANDOFF: usize = 16;
/// Parameter vectors kept for reuse between recycled CSI records.
const SYNC_SPARE_PARAMS: usize = 256;
// XTSAVE stores independent switches. A screen transition, cursor save or
// synchronized frame has its own lifetime and cannot be replayed as a flag.
const SAVABLE_MODES: &[u16] = &[
    1, 5, 6, 7, 12, 25, 45, 66, 67, 69, 95, 1004, 1005, 1006, 1007, 1036, 1045, 2004, 2027,
];

#[derive(Debug, Default)]
struct SavedModes {
    switches: [Option<bool>; SAVABLE_MODES.len()],
    // Any of the three event modes names the same selector. Zero means
    // tracking was off. None means no selector was ever saved.
    mouse_tracking: Option<u16>,
}

/// One synchronized-output queue entry. Printable text stays a run (a range of the
/// queue's text plus its ASCII certificate) so it replays through row writes when the update ends.
#[derive(Debug)]
enum Deferred {
    Text(std::ops::Range<usize>, bool),
    Csi(Csi),
    /// A C0 control, the deferred `Action::Control`.
    Control(u8),
    Action(Action),
}

/// Synchronized output held until mode 2026 ends, a timeout or the memory bound.
/// Boxed so the terminal's own layout does not grow with the queue's buffers.
#[derive(Debug, Default)]
struct SyncQueue {
    entries: Vec<Deferred>,
    text: String,
    /// Bytes charged against `MAX_SYNC_MEMORY`, at the scalar-action rate.
    bytes: usize,
    spare_csi: Vec<Csi>,
    /// Parameter vectors released when a recycled record held more parameters than the
    /// sequence copied into it, reused when one holds fewer.
    spare_params: Vec<Vec<Option<u16>>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Reply(Vec<u8>),
    Title(String),
    Bell,
    Clipboard(String),
    Scroll {
        alternate: bool,
        top: usize,
        bottom: usize,
        lines: i32,
        history: usize,
        to_history: bool,
    },
    Resize {
        old_history: usize,
        history_delta: i32,
        history: usize,
        /// Main-screen retained-row destinations after reflow and history eviction.
        row_map: Vec<Option<usize>>,
        /// Rows removed from the top of the alternate screen, which has no history.
        alternate_delta: i32,
        /// New viewport row count; placements anchored on discarded rows must go.
        rows: usize,
    },
    ClearVisible {
        alternate: bool,
        rows: usize,
    },
    ClearHistory,
    Alternate(bool),
    Reset,
    Osc(Vec<u8>),
    Apc(Vec<u8>),
    Dcs(Vec<u8>),
}

#[derive(Clone, Debug)]
pub struct Modes {
    pub alternate: bool,
    pub cursor_visible: bool,
    pub cursor_blink: bool,
    pub app_cursor: bool,
    pub app_keypad: bool,
    /// DECBKM controls the keyboard, not received BS or DEL bytes.
    pub backarrow_key: bool,
    pub bracketed_paste: bool,
    pub focus_reporting: bool,
    pub mouse_click: bool,
    pub mouse_drag: bool,
    pub mouse_motion: bool,
    pub mouse_sgr: bool,
    pub mouse_utf8: bool,
    pub origin: bool,
    pub wrap: bool,
    pub reverse_wrap: bool,
    pub extended_reverse_wrap: bool,
    pub insert: bool,
    pub newline: bool,
    pub reverse_video: bool,
    pub cursor_shape: u8,
    pub modify_other_keys: u8,
    pub alt_escape: bool,
    pub alternate_scroll: bool,
    pub grapheme_clusters: bool,
}

impl Modes {
    fn mouse_tracking(&self) -> u16 {
        if self.mouse_click { 1000 }
        else if self.mouse_drag { 1002 }
        else if self.mouse_motion { 1003 }
        else { 0 }
    }
    fn set_mouse_tracking(&mut self, mode: u16) {
        self.mouse_click = mode == 1000;
        self.mouse_drag = mode == 1002;
        self.mouse_motion = mode == 1003;
    }
}

impl Default for Modes {
    fn default() -> Self {
        Self {
            alternate: false,
            cursor_visible: true,
            cursor_blink: true,
            app_cursor: false,
            app_keypad: false,
            backarrow_key: false,
            bracketed_paste: false,
            focus_reporting: false,
            mouse_click: false,
            mouse_drag: false,
            mouse_motion: false,
            mouse_sgr: false,
            mouse_utf8: false,
            origin: false,
            wrap: true,
            reverse_wrap: false,
            extended_reverse_wrap: false,
            insert: false,
            newline: false,
            reverse_video: false,
            cursor_shape: 0,
            modify_other_keys: 0,
            alt_escape: true,
            alternate_scroll: true,
            grapheme_clusters: false,
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct SavedState {
    style: Style,
    protection: Protection,
    origin: bool,
    wrap: bool,
    charsets: [bool; 4],
    charset: usize,
    single_shift: Option<usize>,
}

impl Default for SavedState {
    fn default() -> Self {
        Self {
            style: Style::default(),
            protection: Protection::default(),
            origin: false,
            wrap: true,
            charsets: [false; 4],
            charset: 0,
            single_shift: None,
        }
    }
}

/// One prepared presentation for a style and hyperlink, so a print run or a scalar
/// write reuses a packed template instead of repacking and reallocating it.
///
/// Slots are keyed on `Style`, erase protection and hyperlink identity, so a
/// cached template can never go stale: every SGR attribute/colour change, OSC 8
/// open/close/change, soft reset, RIS and alternate-screen switch simply stops matching.
/// A slot's side record never holds combining marks: it is shared by reference and
/// `Cell::push_combining` always detaches through `Arc::make_mut` because the slot keeps
/// one reference.
#[derive(Clone, Debug)]
struct StyleCache {
    style: Style,
    protection: Protection,
    link: Option<Arc<Link>>,
    template: CellStyle,
}

impl StyleCache {
    fn new(style: Style, protection: Protection, link: Option<&Arc<Link>>) -> Self {
        let template = CellStyle::new(&style, link).with_protection(protection);
        Self { style, protection, link: link.cloned(), template }
    }
    fn matches(&self, style: Style, protection: Protection, link: Option<&Arc<Link>>) -> bool {
        self.style == style && self.protection == protection
            && match (self.link.as_ref(), link) {
                (Some(cached), Some(current)) => Arc::ptr_eq(cached, current),
                (None, None) => true,
                _ => false,
            }
    }
}

/// Prepared presentations retained per terminal. Programs cycle through a handful of
/// styles (a theme colour, the reset style, a truecolor accent measured per line), so a
/// few slots stop the common alternating pattern from rebuilding — and reallocating a
/// side record — on every style change. The footprint is fixed: at most this many
/// templates and their side records exist per terminal, all shared with live cells.
const STYLE_SLOTS: usize = 4;

/// Resolve the ordered DECCARA / DECRARA operations once per request.
/// Their reset changes only the four DEC attributes, unlike SGR 0.
#[derive(Default)]
struct AttributeChange {
    mask: u16,
    value: u16,
    underline: Option<bool>,
    reverse: bool,
}

impl AttributeChange {
    fn from_csi(c: &Csi) -> Self {
        let mut change = Self { reverse: c.final_byte == b't', ..Self::default() };
        for index in 4..c.params.len().max(5) {
            let param = c.value(index, 0);
            let bits = match param {
                0 => cell::BOLD | cell::BLINK | cell::INVERSE,
                1 | 22 => cell::BOLD,
                4 | 24 => 0,
                5 | 25 => cell::BLINK,
                7 | 27 => cell::INVERSE,
                8 | 28 => cell::INVISIBLE,
                _ => continue,
            };
            if change.reverse {
                if param >= 22 { continue; }
                change.mask ^= bits;
                if matches!(param, 0 | 4) {
                    change.underline = if change.underline.is_none() { Some(true) } else { None };
                }
            } else {
                change.mask |= bits;
                if (1..=8).contains(&param) { change.value |= bits; } else { change.value &= !bits; }
                if matches!(param, 0 | 4 | 24) { change.underline = Some(param == 4); }
            }
        }
        change
    }

    fn apply(&self, mut style: Style) -> Style {
        if self.reverse {
            style.attrs ^= self.mask;
            if self.underline.is_some() { style.underline = u8::from(style.underline == 0); }
        } else {
            style.attrs = (style.attrs & !self.mask) | self.value;
            if let Some(on) = self.underline { style.underline = u8::from(on); }
        }
        style
    }
}

/// Cluster analyses retained per terminal.
///
/// Program output repeats the same emoji families, regional-indicator flags and marked
/// letters, and every repeat otherwise pays an exact `unicode_segmentation` walk plus a
/// `UnicodeWidthStr` measure of the same bytes. A slot remembers both answers for one
/// complete candidate cluster, so it is independent of style, cursor and columns: only
/// the column clamp depends on those, and it is applied after every read.
const CLUSTER_SLOTS: usize = 16;

/// Largest key a slot holds: a lead character, at most `cell::MAX_COMBINING` marks and
/// the incoming character, each at most four UTF-8 bytes. Anything longer is simply not
/// remembered, which keeps the footprint fixed and every key naturally bounded.
const CLUSTER_KEY_BYTES: usize = 4 * (cell::MAX_COMBINING + 2);

/// Slots for whole-tail analyses (see `join_tail`).
const TAIL_SLOTS: usize = 8;

/// Whether a cell's cluster takes a run of incoming characters as `print` would take
/// them one at a time with the cell's width unchanged throughout, keyed by the cell's
/// text and the characters together, with the split between them.
#[derive(Clone, Copy, Debug)]
struct TailAnalysis {
    key_len: u8,
    base_len: u8,
    key: [u8; CLUSTER_KEY_BYTES],
    /// The pair verdict for the first incoming character.
    first: Join,
    /// The clamped width every step keeps, or 0 when some step breaks the cluster or
    /// changes its width.
    width: u8,
}

/// One remembered exact analysis of a candidate cluster.
#[derive(Clone, Copy, Debug)]
struct ClusterAnalysis {
    key_len: u8,
    key: [u8; CLUSTER_KEY_BYTES],
    /// `UnicodeWidthStr::width` of the whole cluster before the column clamp. A cluster
    /// is a lead plus at most `MAX_COMBINING` marks plus one character, so the value is
    /// far below the stored maximum and never saturates.
    width: u16,
    /// Whether exact segmentation keeps the candidate in one cluster.
    joins: bool,
}

#[derive(Default)]
struct RunWrite {
    bytes: usize,
    join: Option<Join>,
}

#[derive(Debug)]
pub struct Terminal {
    parser: Parser,
    main: Screen,
    alternate: Screen,
    pub modes: Modes,
    pub palette: Palette,
    /// Private so every change passes a site that clears `current_template`.
    style: Style,
    protection: Protection,
    // EPA and DECSCA 0 end a field without unprotecting existing cells.
    // A soft reset stops consulting the fields until protection is selected again.
    erase_protection: Protection,
    pub cell_pixels: (u32, u32),
    pub revision: u64,
    pub title: String,
    link: Option<Arc<Link>>,
    link_id: u32,
    title_stack: Vec<String>,
    saved_state: [SavedState; 2],
    saved_modes: SavedModes,
    charsets: [bool; 4],
    charset: usize,
    single_shift: Option<usize>,
    last_printed: Option<char>,
    sync_deadline: Option<u64>,
    sync: Box<SyncQueue>,
    /// DECLRMM is shared by both screens. While enabled, CSI s sets the
    /// column range instead of saving the cursor, even at full width.
    lr_margins: Option<Range<usize>>,
    margin_options: u8,
    attribute_extent: u8,
    keep_on_column_change: bool,
    /// An explicit 7-bit DECSCL selection restricts level-specific requests.
    dec_level: Option<u16>,
    grapheme_supported: bool,
    grapheme_target: Option<Position>,
    /// A screen may hold a pending blank refill (see `materialize`).
    blank_pending: bool,
    cluster_scratch: String,
    /// The cell whose complete cluster text `cluster_scratch` holds: its position, row
    /// id and row generation. Every cell write advances the generation and a recycled
    /// row gets a new id, so a match means the text is still the cell's.
    cluster_scratch_at: Option<(Position, u64, u64)>,
    /// The bounded set of remembered cluster analyses (see `ClusterAnalysis`), with the
    /// next slot to overwrite.
    cluster_cache: [Option<ClusterAnalysis>; CLUSTER_SLOTS],
    cluster_slot: usize,
    tail_cache: [Option<TailAnalysis>; TAIL_SLOTS],
    tail_slot: usize,
    /// The bounded set of prepared templates allowed for this terminal (see
    /// `StyleCache`), with the next slot to overwrite.
    style_cache: [Option<StyleCache>; STYLE_SLOTS],
    style_slot: usize,
    /// The `style_cache` slot holding the template for the current style and
    /// hyperlink, cleared by every site that changes either (`style_changed`). Only
    /// `slot_template` replaces a slot, and it sets this to the slot it fills.
    current_slot: Option<usize>,
    /// Number of templates built, for tests that prove reuse.
    #[cfg(test)]
    template_builds: usize,
    /// Line feeds blank their new row at once, for tests that use it as a reference.
    #[cfg(test)]
    blank_at_once: bool,
    /// Every width change of a joined cluster takes the general repair, for tests that
    /// use it as a reference.
    #[cfg(test)]
    general_repair: bool,
    pub preserve_erased_screen: bool,
    pub title_max_bytes: usize,
    pub title_max_chars: usize,
}

/// The length of the leading bytes below 0x80, eight at a time.
fn ascii_prefix(bytes: &[u8]) -> usize {
    let mut length = 0;
    while let Some(word) = bytes.get(length..length + 8) {
        let word = u64::from_le_bytes(word.try_into().expect("eight bytes"));
        let high = word & 0x8080_8080_8080_8080;
        if high != 0 {
            return length + (high.trailing_zeros() / 8) as usize;
        }
        length += 8;
    }
    length + bytes[length..].iter().take_while(|byte| byte.is_ascii()).count()
}

/// The length of the leading single-column cells, checked eight at a time without an
/// early exit inside each group so the check needs no per-cell branch.
/// How many of the `ascii` cells from `col` of `row`, which starts before the row's
/// blank certificate, are single-column, and the row's single-column certificate
/// before the store.
#[inline(never)]
fn overwrite_prefix(row: &Row, col: usize, ascii: usize) -> (usize, Option<usize>) {
    let prior = row.single_end();
    let checked = (col + ascii).min(row.blank_from());
    let known = prior.clamp(col, checked);
    debug_assert_eq!(single_width_prefix(&row.cells[col..known]), known - col);
    let scanned = single_width_prefix(&row.cells[known..checked]);
    (if known + scanned == checked { ascii } else { known + scanned - col }, Some(prior))
}

fn single_width_prefix(cells: &[Cell]) -> usize {
    let mut length = 0;
    for group in cells.as_chunks::<8>().0 {
        if !group.iter().fold(true, |all, cell| all & (cell.width() == 1)) {
            break;
        }
        length += 8;
    }
    length + cells[length..].iter().take_while(|cell| cell.width() == 1).count()
}

impl Terminal {
    pub fn validate_size(cols: usize, rows: usize) -> Result<(), &'static str> {
        if cols == 0
            || rows == 0
            || cols > 4096
            || rows > 4096
            || cols.checked_mul(rows).is_none_or(|n| n > MAX_CELLS)
        {
            Err("terminal dimensions exceed resource limits")
        } else {
            Ok(())
        }
    }
    pub fn new(cols: usize, rows: usize, history: usize) -> Result<Self, &'static str> {
        Self::validate_size(cols, rows)?;
        Ok(Self {
            parser: Parser::default(),
            main: Screen::new(cols, rows, history.min(100_000), false),
            alternate: Screen::new(cols, rows, 0, true),
            modes: Modes::default(),
            palette: Palette::default(),
            style: Style::default(),
            protection: Protection::default(),
            erase_protection: Protection::default(),
            cell_pixels: (8, 16),
            revision: 0,
            title: String::new(),
            link: None,
            link_id: 0,
            title_stack: Vec::new(),
            saved_state: [SavedState::default(); 2],
            saved_modes: SavedModes::default(),
            charsets: [false; 4],
            charset: 0,
            single_shift: None,
            last_printed: None,
            sync_deadline: None,
            sync: Box::default(),
            lr_margins: None,
            margin_options: 0,
            attribute_extent: 0,
            keep_on_column_change: false,
            dec_level: None,
            grapheme_supported: false,
            grapheme_target: None,
            blank_pending: false,
            cluster_scratch: String::new(),
            cluster_scratch_at: None,
            cluster_cache: [None; CLUSTER_SLOTS],
            cluster_slot: 0,
            tail_cache: [None; TAIL_SLOTS],
            tail_slot: 0,
            style_cache: [None, None, None, None],
            style_slot: 0,
            current_slot: None,
            #[cfg(test)]
            template_builds: 0,
            #[cfg(test)]
            blank_at_once: false,
            #[cfg(test)]
            general_repair: false,
            preserve_erased_screen: true,
            title_max_bytes: crate::parser::MAX_STRING_BYTES,
            title_max_chars: 128,
        })
    }
    pub fn screen(&self) -> &Screen {
        self.screen_for(self.modes.alternate)
    }
    /// Read either retained screen without changing the active buffer or modes.
    pub fn screen_for(&self, alternate: bool) -> &Screen {
        if alternate {
            &self.alternate
        } else {
            &self.main
        }
    }
    pub fn screen_mut(&mut self) -> &mut Screen {
        if self.modes.alternate {
            &mut self.alternate
        } else {
            &mut self.main
        }
    }
    pub fn cols(&self) -> usize {
        self.screen().cols
    }
    pub fn rows(&self) -> usize {
        self.screen().rows.len()
    }
    pub fn cursor(&self) -> Position {
        self.screen().cursor.position
    }
    pub fn sync_deadline(&self) -> Option<u64> {
        self.sync_deadline
    }
    pub fn keyboard_flags(&self) -> u8 {
        self.screen().keyboard_flags
    }
    pub fn enable_grapheme_support(&mut self, enabled: bool) {
        self.grapheme_supported = enabled;
        self.modes.grapheme_clusters = enabled;
        self.grapheme_target = None;
    }

    pub fn feed(&mut self, bytes: &[u8], now_ms: u64, mut emit: impl FnMut(Event)) {
        self.expire_sync(now_ms, &mut emit);
        let mut parser = std::mem::take(&mut self.parser);
        let mut last_end = None;
        parser.feed_runs(bytes, |input| match input {
            Input::NextLine(text) => {
                if self.sync_deadline.is_some() || self.lr_margins.is_some() {
                    // The first control may itself flush a full queue.
                    self.dispatch(Action::Control(b'\r'), now_ms, &mut emit);
                    self.dispatch(Action::Control(b'\n'), now_ms, &mut emit);
                    self.print_text(text, true, &mut emit);
                } else if !self.append_ascii(text.as_bytes(), &mut emit) {
                    self.grapheme_target = None;
                    self.screen_mut().cursor.position.col = 0;
                    self.linefeed_deferring(&mut emit);
                    self.print_text(text, true, &mut emit);
                }
            }
            Input::Text(text, ascii) => self.print_text(text, ascii, &mut emit),
            Input::Csi(csi, after) => {
                let sync_control = csi.prefix == Some(b'?') && csi.intermediates.is_empty()
                    && matches!(csi.final_byte, b'h' | b'l')
                    && csi.params.iter().any(|p| p.first() == Some(&Some(2026)));
                if sync_control && csi.params.len() == 1 {
                    // Start (or re-arm) or end synchronized output, as `dispatch` does,
                    // without taking the parser's parameter storage.
                    if csi.final_byte == b'h' {
                        // An exact end ahead makes the entire frame observable
                        // within this feed. A split introducer has no offset, so
                        // conservatively queue it until the ordinary end dispatch.
                        let frame_closes = after.is_some_and(|offset| {
                            offset <= *last_end.get_or_insert_with(|| last_sync_end(bytes))
                        });
                        if !frame_closes {
                            self.sync_deadline = Some(now_ms.saturating_add(SYNC_TIMEOUT_MS));
                        }
                    } else {
                        self.flush_sync(&mut emit);
                    }
                } else if sync_control {
                    self.dispatch(Action::Csi(std::mem::take(csi)), now_ms, &mut emit);
                } else if self.sync_deadline.is_some() {
                    self.defer_csi(csi, &mut emit);
                } else {
                    self.grapheme_target = None;
                    self.csi(csi, &mut emit);
                }
            }
            // Outside synchronized output a control is applied at once, as `dispatch`
            // would, without the general action path.
            Input::Control(byte) | Input::Action(Action::Control(byte)) => {
                if self.sync_deadline.is_some() {
                    self.defer_control(byte, &mut emit);
                } else {
                    self.grapheme_target = None;
                    // A carriage return, half of every line ending, is applied here
                    // as `control` applies it, without the call.
                    if byte == b'\r' {
                        self.carriage_return();
                    } else {
                        self.control(byte, &mut emit);
                    }
                }
            }
            Input::Action(action) => self.dispatch(action, now_ms, &mut emit),
        });
        self.parser = parser;
        // A host reads cells only between calls, so none is left pending.
        self.materialize();
        if !bytes.is_empty() {
            self.revision = self.revision.wrapping_add(1);
        }
    }
    /// Complete any pending blank refill (see `Screen::materialize`). Every path that
    /// reads or writes cells calls it first, except runs that resolve it themselves.
    /// `blank_pending` is set whenever a screen may hold one, so the common case is
    /// one flag test.
    #[inline(always)]
    fn materialize(&mut self) {
        if self.blank_pending {
            self.materialize_screens();
        }
    }
    #[cold]
    #[inline(never)]
    fn materialize_screens(&mut self) {
        self.blank_pending = false;
        self.main.materialize();
        self.alternate.materialize();
    }

    pub fn expire_sync(&mut self, now_ms: u64, mut emit: impl FnMut(Event)) -> bool {
        if self
            .sync_deadline
            .is_some_and(|deadline| deadline <= now_ms)
        {
            self.flush_sync(&mut emit);
            self.materialize();
            self.revision = self.revision.wrapping_add(1);
            true
        } else {
            false
        }
    }
    fn flush_sync(&mut self, emit: &mut impl FnMut(Event)) {
        self.sync_deadline = None;
        self.sync.bytes = 0;
        if self.sync.entries.is_empty() {
            return;
        }
        // Deferred text replays as whole runs, so a synchronized frame takes the same
        // row writes as unsynchronized output instead of one dispatch per character.
        let mut entries = std::mem::take(&mut self.sync.entries);
        let mut text = std::mem::take(&mut self.sync.text);
        for entry in entries.drain(..) {
            match entry {
                Deferred::Text(range, ascii) => self.print_text(&text[range], ascii, emit),
                Deferred::Csi(csi) => {
                    self.grapheme_target = None;
                    self.csi(&csi, emit);
                    if self.sync.spare_csi.len() < SYNC_SPARE_CSI {
                        self.sync.spare_csi.push(csi);
                    }
                }
                Deferred::Control(byte) => {
                    self.grapheme_target = None;
                    self.control(byte, emit);
                }
                Deferred::Action(action) => self.apply(action, emit),
            }
        }
        // Keep an ordinary frame's storage for the next update. A frame that grew
        // toward the queue bound releases it instead of pinning it.
        text.clear();
        if entries.capacity() <= SYNC_RETAINED_ENTRIES && text.capacity() <= SYNC_RETAINED_TEXT {
            self.sync.entries = entries;
            self.sync.text = text;
        }
    }
    /// Queue printable text during synchronized output. Each character is charged the
    /// size of the scalar action it stands for, so the memory bound is reached on the
    /// same run as with a per-character queue. Where the flush falls inside that run is
    /// not observable: the run's characters print in order either way. Kept out of
    /// line so the unsynchronized run writer in `print_text` stays small.
    #[inline(never)]
    fn defer_text(&mut self, text: &str, ascii: bool, emit: &mut impl FnMut(Event)) {
        debug_assert!(!ascii || text.is_ascii());
        let queue = &mut *self.sync;
        let start = queue.text.len();
        queue.text.push_str(text);
        let end = queue.text.len();
        match queue.entries.last_mut() {
            Some(Deferred::Text(range, previous)) if range.end == start => {
                range.end = end;
                *previous &= ascii;
            }
            _ => queue.entries.push(Deferred::Text(start..end, ascii)),
        }
        let chars = if ascii { text.len() } else { text.chars().count() };
        queue.bytes += chars * std::mem::size_of::<Action>();
        if queue.bytes >= MAX_SYNC_MEMORY {
            self.flush_sync(emit);
        }
    }
    /// Queue a C0 control during synchronized output, charged as `dispatch` charges
    /// an `Action::Control`.
    #[inline(never)]
    fn defer_control(&mut self, byte: u8, emit: &mut impl FnMut(Event)) {
        let queue = &mut *self.sync;
        queue.bytes += std::mem::size_of::<Action>();
        queue.entries.push(Deferred::Control(byte));
        if queue.bytes >= MAX_SYNC_MEMORY {
            self.flush_sync(emit);
        }
    }
    /// Queue a CSI during synchronized output, charged exactly as `dispatch` charges an
    /// `Action::Csi`. The parser keeps its parameter storage: the sequence is copied
    /// into a recycled record instead of being taken.
    #[inline(never)]
    fn defer_csi(&mut self, csi: &Csi, emit: &mut impl FnMut(Event)) {
        let queue = &mut *self.sync;
        let mut owned = queue.spare_csi.pop().unwrap_or_default();
        owned.prefix = csi.prefix;
        owned.final_byte = csi.final_byte;
        owned.intermediates.clone_from(&csi.intermediates);
        // Match the parameter count from the pool first, so `clone_from` reuses every
        // vector instead of dropping or allocating one.
        while owned.params.len() > csi.params.len() {
            let released = owned.params.pop().expect("longer than the source");
            if queue.spare_params.len() < SYNC_SPARE_PARAMS {
                queue.spare_params.push(released);
            }
        }
        while owned.params.len() < csi.params.len() {
            owned.params.push(queue.spare_params.pop().unwrap_or_default());
        }
        owned.params.clone_from(&csi.params);
        queue.bytes += std::mem::size_of::<Action>()
            + csi.params.iter().map(|p| p.len() * std::mem::size_of::<Option<u16>>()).sum::<usize>();
        queue.entries.push(Deferred::Csi(owned));
        if queue.bytes >= MAX_SYNC_MEMORY {
            self.flush_sync(emit);
        }
    }
    fn dispatch(&mut self, action: Action, now: u64, emit: &mut impl FnMut(Event)) {
        if let Action::Csi(csi) = &action
            && csi.prefix == Some(b'?')
            && csi.intermediates.is_empty()
            && matches!(csi.final_byte, b'h' | b'l')
            && csi.params.len() > 1
            && csi
                .params
                .iter()
                .any(|parameter| parameter.first() == Some(&Some(2026)))
        {
            // Mode lists have the same left-to-right semantics as individual
            // commands, including starting or flushing synchronized output.
            for parameter in &csi.params {
                self.dispatch(
                    Action::Csi(Csi {
                        params: vec![parameter.clone()],
                        ..csi.clone()
                    }),
                    now,
                    emit,
                );
            }
            return;
        }
        if let Action::Csi(csi) = &action
            && csi.prefix == Some(b'?')
            && csi.intermediates.is_empty()
            && csi.params.len() == 1
            && csi.value(0, 0) == 2026
        {
            if csi.final_byte == b'h' {
                self.sync_deadline = Some(now.saturating_add(SYNC_TIMEOUT_MS));
                return;
            }
            if csi.final_byte == b'l' {
                self.flush_sync(emit);
                return;
            }
        }
        if self.sync_deadline.is_some() {
            self.sync.bytes += std::mem::size_of::<Action>()
                + match &action {
                    Action::String { payload, .. } => payload.len(),
                    Action::Csi(csi) => csi
                        .params
                        .iter()
                        .map(|p| p.len() * std::mem::size_of::<Option<u16>>())
                        .sum(),
                    _ => 0,
                };
            self.sync.entries.push(Deferred::Action(action));
            if self.sync.bytes >= MAX_SYNC_MEMORY {
                self.flush_sync(emit);
            }
        } else {
            self.apply(action, emit);
        }
    }
    fn columns(&self) -> Range<usize> {
        self.lr_margins.clone().unwrap_or_else(|| 0..self.cols())
    }
    /// Zero-based row and column ranges for origin-relative coordinates.
    /// Without DECOM, addressing covers the whole screen even with margins set.
    pub fn addressing_area(&self) -> (Range<usize>, Range<usize>) {
        if self.modes.origin {
            (self.screen().region.clone(), self.columns())
        } else {
            (0..self.rows(), 0..self.cols())
        }
    }
    /// Relative motion stops at the near margin. Starting beyond it still
    /// permits motion to the physical edge of the screen.
    fn left_limit(&self, col: usize) -> usize {
        self.lr_margins.as_ref().map_or(0, |m| if col < m.start { 0 } else { m.start })
    }
    fn right_limit(&self, col: usize) -> usize {
        match &self.lr_margins {
            Some(m) if col < m.end => m.end,
            _ => self.cols(),
        }
    }
    fn return_column(&self, pos: Position) -> usize {
        let Some(columns) = &self.lr_margins else { return 0 };
        if self.modes.origin { return columns.start; }
        // XTMARGINS defaults to the physical column one. Options select
        // the left margin, a right-side exception and row-independent CR.
        if self.margin_options & 1 != 0 && pos.col >= columns.start
            && (self.margin_options & 2 == 0 || pos.col < columns.end)
            && (self.margin_options & 4 != 0 || self.screen().region.contains(&pos.row))
        {
            columns.start
        } else { 0 }
    }
    #[inline]
    fn carriage_return(&mut self) {
        let col = self.return_column(self.cursor());
        let cursor = &mut self.screen_mut().cursor;
        cursor.position.col = col;
        cursor.pending_wrap = false;
    }
    /// A C0 control, as `apply(Action::Control(byte))` performs it after clearing the
    /// grapheme target.
    fn control(&mut self, byte: u8, emit: &mut impl FnMut(Event)) {
        // No control reads or writes cells except through `Screen::scroll`, which
        // completes a pending refill itself, so none needs `materialize` here.
        match byte {
            7 => emit(Event::Bell),
            8 => self.backward(1),
            9 => self.tab(1, false),
            10..=12 => {
                self.linefeed_deferring(emit);
                if self.modes.newline { self.carriage_return(); }
            }
            13 => self.carriage_return(),
            14 => self.charset = 1,
            15 => self.charset = 0,
            _ => {}
        }
    }
    fn apply(&mut self, action: Action, emit: &mut impl FnMut(Event)) {
        self.materialize();
        if !matches!(&action, Action::Print(_)) {
            self.grapheme_target = None;
        }
        match action {
            Action::Print(ch) => self.print(ch, emit),
            Action::Control(byte) => self.control(byte, emit),
            Action::Escape {
                intermediates,
                final_byte,
            } => self.escape(&intermediates, final_byte, emit),
            Action::Csi(csi) => self.csi(&csi, emit),
            Action::String {
                kind,
                payload,
                terminator,
            } => match kind {
                StringKind::Osc => self.osc(&payload, terminator, emit),
                StringKind::Apc => emit(Event::Apc(payload)),
                StringKind::Dcs => self.dcs(payload, emit),
                _ => {}
            },
        }
    }
    fn clear_wide_at(&mut self, row: usize, col: usize, bg: Color) {
        let width = self.screen().rows[row].cells[col].width();
        self.clear_wide(row, col, bg, width);
    }
    /// Clear the cell at `col` and the other half of a glyph `width` columns wide. A
    /// caller that has already taken the cell out of the grid passes the width it holds,
    /// because the slot no longer describes the glyph that occupied it.
    fn clear_wide(&mut self, row: usize, col: usize, bg: Color, width: u8) {
        let cols = self.cols();
        let line = &mut self.screen_mut().rows[row];
        // One blank per repair, so an RGB background shares one side record instead of
        // allocating one per cleared cell. `put_blank` keeps the row's heap flag honest.
        let spacer = width == 0 && col > 0;
        let tail = width == 2 && col + 1 < cols;
        line.record_write(col + 1 + usize::from(tail), 1);
        if spacer {
            line.put_blank(col - 1, bg);
        }
        if tail {
            line.put_blank(col + 1, bg);
        }
        line.put_blank(col, bg);
    }
    /// An ASCII run that fits on a new bottom row after CRLF or a committed
    /// wrap. Other cases follow the usual line feed and text paths.
    #[inline(always)]
    fn append_ascii(&mut self, bytes: &[u8], emit: &mut impl FnMut(Event)) -> bool {
        if self.modes.alternate || self.modes.insert || self.charsets[self.charset] || self.single_shift.is_some()
            || self.main.cursor.position.row + 1 != self.main.rows.len() || bytes.len() > self.main.cols
            || self.main.region != (0..self.main.rows.len()) {
            return false;
        }
        let Some(slot) = self.current_slot else { return false };
        let Some(style) = &self.style_cache[slot] else { return false };
        if style.template.has_side_data()
            || !self.main.append_ascii(bytes, style.template.packed_written_column(), self.style.bg) {
            return false;
        }
        self.main.cursor.pending_wrap = bytes.len() == self.main.cols;
        self.main.cursor.position.col = bytes.len().min(self.main.cols - 1);
        self.last_printed = Some(char::from(bytes[bytes.len() - 1]));
        self.grapheme_target = Some(Position { row: self.main.rows.len() - 1, col: bytes.len() - 1 });
        emit(Event::Scroll {
            alternate: false,
            top: 0,
            bottom: self.main.rows.len(),
            lines: 1,
            history: self.main.history.len(),
            to_history: true,
        });
        true
    }
    /// Write printable text a row at a time. Each run prepares one presentation
    /// template and writes the cells in a single pass, so an ordinary character costs
    /// one cell store instead of a full scalar dispatch. Synchronized output queues the
    /// whole run instead. Anything protocol-sensitive stays on the scalar path one
    /// character at a time: insert mode, character-set translation, a pending wrap,
    /// wide-cell repair, a leading combining mark, or a possible grapheme join.
    /// `ascii` promises that `text` is all ASCII; `false` promises nothing.
    fn print_text(&mut self, mut text: &str, ascii: bool, emit: &mut impl FnMut(Event)) {
        if text.is_empty() {
            return;
        }
        if self.sync_deadline.is_some() {
            self.defer_text(text, ascii, emit);
            return;
        }
        // A printable run cannot change the style or the hyperlink — it only ever
        // dispatches `Print` — so one presentation serves every chunk this run writes.
        let template = self.style_template();
        while !text.is_empty() {
            let scalar = self.modes.insert || self.lr_margins.is_some()
                || self.single_shift.is_some()
                || self.charsets[self.charset];
            let written = if scalar { RunWrite::default() } else { self.write_run(text, ascii, &template) };
            text = &text[written.bytes..];
            if let Some(verdict) = written.join {
                // The joining character and the non-simple characters after it, which
                // the loop below would print one at a time, in one step when that is
                // certain to end the same way.
                let tail = cluster_tail(text);
                if tail > text.chars().next().map_or(0, char::len_utf8) && self.join_tail(&text[..tail], verdict) {
                    text = &text[tail..];
                    continue;
                }
                let ch = text.chars().next().expect("join stops inside the run");
                self.print_with_verdict(ch, Some(verdict), emit);
                text = &text[ch.len_utf8()..];
                // A cluster usually continues (modifiers, joiners, the second regional
                // indicator), so characters up to the next simple one go straight to
                // the scalar path instead of setting up another run for each.
                while let Some(ch) = text.chars().next() {
                    if grapheme::simple_width(ch).is_some() {
                        break;
                    }
                    self.print(ch, emit);
                    text = &text[ch.len_utf8()..];
                }
                continue;
            }
            if written.bytes != 0 {
                continue;
            }
            // A printable ASCII run that cannot extend the previous cluster
            // can commit a pending wrap before storing its first character.
            if !scalar && self.screen().cursor.pending_wrap && self.modes.wrap
                && text.as_bytes()[0].is_ascii() && self.plain_ascii_run_start(text)
            {
                let row = self.cursor().row;
                let line = &mut self.screen_mut().rows[row];
                line.wrap_padding = false;
                line.wrapped = true;
                let span = &text.as_bytes()[..self.cols().min(text.len())];
                let count = if ascii { span.len() } else { ascii_prefix(span) };
                if self.append_ascii(&span[..count], emit) {
                    text = &text[count..];
                } else {
                    self.grapheme_target = None;
                    self.screen_mut().cursor.position.col = 0;
                    self.linefeed_deferring(emit);
                }
                continue;
            }
            // Synchronized output was ruled out above, so this is `apply(Print)`.
            let ch = text.chars().next().expect("non-empty text");
            self.print(ch, emit);
            text = &text[ch.len_utf8()..];
        }
    }
    /// The prepared presentation for the current style and hyperlink, rebuilt only when
    /// both are absent from the bounded slot set. At most `STYLE_SLOTS` templates are
    /// retained per terminal.
    fn style_template(&mut self) -> CellStyle {
        if let Some(slot) = self.current_slot
            && let Some(cache) = &self.style_cache[slot]
        {
            debug_assert!(
                cache.matches(self.style, self.protection, self.link.as_ref()),
                "a style or hyperlink change missed style_changed"
            );
            return cache.template.clone();
        }
        self.slot_template()
    }
    /// The current style or hyperlink may have changed.
    fn style_changed(&mut self) {
        self.current_slot = None;
    }
    fn slot_template(&mut self) -> CellStyle {
        let style = self.style;
        let link = self.link.as_ref();
        for (index, slot) in self.style_cache.iter().enumerate() {
            let Some(cache) = slot else { continue };
            if cache.matches(style, self.protection, link) {
                self.current_slot = Some(index);
                return cache.template.clone();
            }
        }
        let slot = StyleCache::new(style, self.protection, link);
        let template = slot.template.clone();
        self.current_slot = Some(self.style_slot % STYLE_SLOTS);
        self.style_cache[self.style_slot % STYLE_SLOTS] = Some(slot);
        self.style_slot = (self.style_slot + 1) % STYLE_SLOTS;
        #[cfg(test)]
        {
            self.template_builds += 1;
        }
        template
    }
    /// Templates built so far; a reuse regression shows up as a growing count.
    #[cfg(test)]
    fn template_builds_for_test(&self) -> usize {
        self.template_builds
    }
    /// Write the leading characters of `text` that this row can take in place. A join
    /// verdict belongs to the first unconsumed character, so its caller need not classify
    /// the same pair again on the scalar path.
    ///
    /// A printable ASCII prefix over single-column cells — the ordinary case — is one
    /// store per byte against a prepared packed word. A plain mixed run can also
    /// write directly into a fresh blank suffix when clustering is off. Other
    /// runs check for repairs, joins and side records at each character.
    fn write_run(&mut self, text: &str, all_ascii: bool, template: &CellStyle) -> RunWrite {
        debug_assert!(!all_ascii || text.is_ascii());
        let cols = self.cols();
        let cursor = self.screen().cursor;
        // The caller must handle a pending wrap before writing any cells.
        if cursor.pending_wrap {
            return RunWrite::default();
        }
        let pos = cursor.position;
        // A pending refill is the cursor row's: only a line feed leaves one, and any
        // other way of moving the cursor (a CSI or escape) completes it first. A run
        // can consume it by filling the blanks around its freshly written cells.
        debug_assert!(!self.blank_pending || self.screen().pending_row().is_none_or(|row| row == pos.row));
        if self.plain_ascii_run_start(text) {
            let span = (cols - pos.col).min(text.len());
            // A text run holds printable ASCII and whole multi-byte scalars only, so its
            // ASCII prefix ends at the first byte with the high bit set.
            let ascii = if all_ascii { span } else { ascii_prefix(&text.as_bytes()[..span]) };
            if ascii > 0 {
                let line = &self.screen().rows[pos.row];
                // Cells past the blank certificate are single-column blanks already.
                // Over older cells, those before the single-column certificate need no
                // check either, and the store extends the certificate; a store over
                // blanks leaves it to lapse, so a rewritten row earns it on its first
                // rewrite.
                let (count, prior) =
                    if pos.col >= line.blank_from() { (ascii, None) } else { overwrite_prefix(line, pos.col, ascii) };
                if count > 0 {
                    let packed = template.packed_written_column();
                    let side_data = template.has_side_data();
                    let finish = std::mem::replace(&mut self.blank_pending, false);
                    let screen = self.screen_mut();
                    let row = &mut screen.rows[pos.row];
                    let heap_free = row.heap_free() || row.plain_blank_suffix(pos.col);
                    row.record_write(pos.col + count, count as u64);
                    if let Some(prior) = prior {
                        row.note_single(prior, pos.col, pos.col + count);
                    }
                    let bytes = &text.as_bytes()[..count];
                    let cells = &mut row.cells[pos.col..pos.col + count];
                    if side_data {
                        for (cell, &byte) in cells.iter_mut().zip(bytes) {
                            template.overwrite(cell, char::from(byte), 1, true);
                        }
                        row.mark_heap();
                    } else if heap_free {
                        // No old cell owns heap, so the stores need no destructor.
                        Cell::store_ascii_heap_free(cells, bytes, packed);
                    } else {
                        // Old cells' own records go to the pool, so marks written next (a
                        // redraw of accented text) reuse them instead of allocating. That
                        // leaves no cell owning a record, so the stores need no destructor.
                        if Cell::any_own_records(cells) {
                            screen.pool.keep_all(cells);
                        }
                        Cell::store_ascii_heap_free(cells, bytes, packed);
                    }
                    row.charge_write(pos.col, count, template.side_identity());
                    let end = pos.col + count;
                    debug_assert!(screen.pending_row().is_none_or(|row| row == pos.row));
                    if finish {
                        screen.finish_pending(pos.col..end);
                    }
                    screen.cursor.position.col = end.min(cols - 1);
                    screen.cursor.pending_wrap = end >= cols;
                    self.last_printed = Some(char::from(bytes[count - 1]));
                    self.grapheme_target = Some(Position { row: pos.row, col: end - 1 });
                    return RunWrite { bytes: count, join: None };
                }
            }
        }
        if !self.modes.grapheme_clusters && let Some(words) = template.plain_words() {
            let row = &self.screen().rows[pos.row];
            if row.plain_blank_suffix(pos.col) {
                return self.write_unclustered_blanks(text, pos, cols, words);
            }
        }
        self.write_run_cells(text, pos, cols, template)
    }

    /// With grapheme clustering off, a zero-width scalar extends the preceding
    /// cell without changing its width. A fresh blank suffix needs no neighbour
    /// repairs. A mark can allocate behind the cursor, but every forward store
    /// still lands on a cell that owns no side record.
    #[inline(never)]
    fn write_unclustered_blanks(&mut self, text: &str, pos: Position, cols: usize, words: [u32; 3]) -> RunWrite {
        let finish = std::mem::replace(&mut self.blank_pending, false);
        let screen = self.screen_mut();
        let row = &mut screen.rows[pos.row];
        let mut col = pos.col;
        let mut last_col = col;
        let mut last = ' ';
        let mut chars = text.chars();
        let mut bytes = text.len();
        while let Some(ch) = chars.next() {
            // Finish a long ASCII tail in this run while the blank suffix is known.
            if ch.is_ascii()
                && let Some(&next) = chars.as_str().as_bytes().first_chunk::<8>()
                && u64::from_ne_bytes(next) & u64::from_ne_bytes([0x80; 8]) == 0
            {
                bytes -= 1 + chars.as_str().len();
                let tail = &text.as_bytes()[bytes..];
                let count = ascii_prefix(&tail[..tail.len().min(cols - col)]);
                if count != 0 {
                    Cell::store_ascii_heap_free(&mut row.cells[col..col + count], &tail[..count], words[0]);
                    col += count;
                    bytes += count;
                    last_col = col - 1;
                    last = char::from(tail[count - 1]);
                }
                break;
            }
            let width = grapheme::simple_width(ch).map_or_else(|| char_width(ch, cols), |w| usize::from(w).min(cols));
            if width == 0 {
                // A mark at the start may belong to a cell outside this run.
                if col == pos.col {
                    bytes = 0;
                    break;
                }
                row.push_fresh_mark(last_col, ch, &mut screen.pool);
            } else {
                if col + width > cols {
                    bytes -= ch.len_utf8() + chars.as_str().len();
                    break;
                }
                row.cells[col].store_heap_free(Cell::from_packed(ch, words[width - 1]));
                if width == 2 {
                    row.cells[col + 1].store_heap_free(Cell::from_packed(' ', words[2]));
                }
                last_col = col;
                last = ch;
                col += width;
            }
        }
        if finish { screen.finish_pending(pos.col..col); }
        if bytes != 0 {
            let row = &mut screen.rows[pos.row];
            row.record_write(col, (col - pos.col) as u64);
            row.charge_write(pos.col, col - pos.col, None);
            screen.cursor.position.col = col.min(cols - 1);
            screen.cursor.pending_wrap = col >= cols;
            self.last_printed = Some(last);
            self.grapheme_target = Some(Position { row: pos.row, col: last_col });
        }
        RunWrite { bytes, join: None }
    }
    /// One character at a time, for everything the batched prefix cannot take.
    #[allow(clippy::too_many_lines)]
    #[inline(never)]
    fn write_run_cells(&mut self, text: &str, pos: Position, cols: usize, template: &CellStyle) -> RunWrite {
        // A pending refill is this row's (see `write_run`), and the line feed that left
        // it cleared the cluster target. The row reads as blanks, so every cell is a
        // contained single-column cell and the containment loads are skipped (a stale
        // cell read anyway would only send the character to `print`, which completes
        // the refill first). The refill is completed around the written cells. Each
        // case has its own loop, so neither tests the other's condition per character.
        if self.blank_pending {
            debug_assert_eq!(self.screen().pending_row(), Some(pos.row));
            debug_assert!(self.grapheme_target.is_none());
            self.blank_pending = false;
            return self.write_run_cells_with::<true>(text, pos, cols, template);
        }
        self.write_run_cells_with::<false>(text, pos, cols, template)
    }
    #[inline(always)]
    fn write_run_cells_with<const PENDING: bool>(
        &mut self,
        text: &str,
        pos: Position,
        cols: usize,
        template: &CellStyle,
    ) -> RunWrite {
        let graphemes = self.modes.grapheme_clusters;
        // Only the cell recorded before the run can hold a cluster to join into, until
        // a flag joins inside the run and becomes the cell to consult.
        let mut target = self.grapheme_target;
        #[cfg(test)]
        let in_run_flags = !self.general_repair;
        #[cfg(not(test))]
        let in_run_flags = true;
        // The column of the last flag joined in this run.
        let mut flag = None;
        let mut col = pos.col;
        let mut bytes = 0;
        let mut join = None;
        let mut previous: Option<char> = None;
        // The class `previous` got when the pair rules last looked at it, carried so a
        // character is classified once instead of once as `next` and again as the tail
        // of the following pair. `None` means the pair was an ordinary ASCII pair that
        // needed no decision, and the class is filled in when one is needed.
        let mut previous_class: Option<grapheme::Classes> = None;
        // Whether the character written before this one is a `simple_width` character.
        let mut previous_simple = false;
        let mut last_col = pos.col;
        let mut last_char = ' ';
        // Without a side record the cells are built from packed words, and over a row
        // whose cells own no heap they are stored without running a destructor.
        let plain = template.plain_words();
        let screen = self.screen_mut();
        let row = &mut screen.rows[pos.row];
        let heap_free = row.heap_free();
        let stretches = plain.filter(|_| heap_free);
        while let Some(ch) = text[bytes..].chars().next() {
            // A simple character never joins the simple character written before it
            // (ordinary ASCII, Latin text, CJK, kana and Hangul syllables), so such text
            // does no grapheme work at all.
            let simple = grapheme::simple_width(ch);
            // After a simple character, a stretch of simple characters cannot join
            // anything, so with plain words over cells without records a smaller loop
            // that keeps its state in registers writes it. It stops exactly where this
            // loop would: before any other character, a column that does not fit, an
            // uncontained cell, or after a hand-off.
            if previous_simple && simple.is_some() && let Some(words) = stretches {
                let stretch = simple_stretch::<PENDING>(&mut row.cells, &text.as_bytes()[bytes..], col, cols, words);
                if stretch.bytes != 0 {
                    bytes += stretch.bytes;
                    col = stretch.col;
                    last_col = stretch.last_col;
                    last_char = stretch.last_char;
                    previous = Some(stretch.last_char);
                    previous_class = None;
                    if stretch.handoff {
                        break;
                    }
                    continue;
                }
            }
            let mut carried = None;
            if graphemes && !(previous_simple && simple.is_some()) {
                let verdict = match previous {
                    Some(lead) => {
                        let tail = previous_class.unwrap_or_else(|| grapheme::classes(lead));
                        let next = grapheme::classes(ch);
                        carried = Some(next);
                        grapheme::join_classes(tail, next, lead, &[])
                    }
                    None => match target {
                        Some(position)
                            if position.row == pos.row
                                && row.cells[position.col].width() != 0 =>
                        {
                            let cell = &row.cells[position.col];
                            let next = grapheme::classes(ch);
                            carried = Some(next);
                            let tail = cell.combining().last().copied().unwrap_or(cell.ch);
                            grapheme::join_classes(
                                grapheme::classes(tail),
                                next,
                                cell.ch,
                                cell.combining(),
                            )
                        }
                        Some(_) => Join::Unknown,
                        None => Join::No,
                    },
                };
                // A run writes every character into its own cell and remembers only the
                // one it wrote last. Anything whose cluster membership depends on more
                // than that pair — a mark, a joiner, a regional indicator, a jamo, a
                // pictograph after a ZWJ, or an unmodelled script — reports `Yes` or
                // `Unknown` when it arrives, so it breaks to `print`, which decides from
                // the complete cluster stored in the cell.
                // A flag's second regional indicator after the first, written in this
                // run as a plain one-column cell over a narrow cell: `print` would grow
                // the cell to two columns in place (the direct branch of
                // `join_grapheme`, since every pair measures two columns). That net
                // effect is stored here: the indicator appended, the width and spacer,
                // and three generation steps for the growth. The next character then
                // consults the flag's cell, as at the start of a run.
                if verdict == Join::Yes
                    && in_run_flags
                    && previous.is_some_and(regional_indicator)
                    && regional_indicator(ch)
                    && col < cols
                    && (PENDING || row.cells[col].width() == 1)
                {
                    debug_assert_eq!(col, last_col + 1);
                    grow_flag(row, &mut screen.pool, last_col, ch);
                    flag = Some(last_col);
                    col += 1;
                    bytes += ch.len_utf8();
                    last_char = ch;
                    target = Some(Position { row: pos.row, col: last_col });
                    previous = None;
                    previous_class = None;
                    previous_simple = false;
                    continue;
                }
                if verdict != Join::No {
                    join = Some(verdict);
                    break;
                }
            }
            let width = if let Some(width) = simple {
                usize::from(width).min(cols)
            } else {
                carried
                    .and_then(grapheme::Classes::width)
                    .map_or_else(|| char_width(ch, cols), |width| width.min(cols))
            };
            if width == 0 || col + width > cols {
                break;
            }
            let contained = PENDING
                || if width == 1 {
                    row.cells[col].width() == 1
                } else {
                    row.cells[col].width() != 0 && row.cells[col + 1].width() != 2
                };
            if !contained {
                break;
            }
            if let Some(words) = plain {
                let cells = &mut row.cells[col..col + width];
                let lead = Cell::from_packed(ch, words[width - 1]);
                if heap_free {
                    cells[0].store_heap_free(lead);
                    if width == 2 {
                        cells[1].store_heap_free(Cell::from_packed(' ', words[2]));
                    }
                } else {
                    cells[0] = lead;
                    if width == 2 {
                        cells[1] = Cell::from_packed(' ', words[2]);
                    }
                }
            } else {
                template.overwrite(&mut row.cells[col], ch, width as u8, true);
                if width == 2 {
                    let spacer = row.cells[col].spacer();
                    row.cells[col + 1] = spacer;
                }
            }
            last_col = col;
            last_char = ch;
            col += width;
            bytes += ch.len_utf8();
            previous = Some(ch);
            previous_class = carried;
            previous_simple = simple.is_some();
            // After a non-ASCII character, a long ASCII stretch returns to the caller so
            // the packed ASCII path writes it; a short one stays here, where switching
            // would cost more than it saves. Plain ASCII never joins a non-ASCII
            // character before it.
            if !ch.is_ascii()
                && text.as_bytes().get(bytes).is_some_and(u8::is_ascii)
                && let Some(&next) = text.as_bytes()[bytes..].first_chunk::<ASCII_HANDOFF>()
                && u128::from_ne_bytes(next) & u128::from_ne_bytes([0x80; ASCII_HANDOFF]) == 0
            {
                break;
            }
        }
        if PENDING {
            screen.finish_pending(pos.col..col);
        }
        let row = &mut screen.rows[pos.row];
        if bytes != 0 {
            let advance = col - pos.col;
            row.record_write(col, advance as u64);
            row.charge_write(pos.col, advance, template.side_identity());
            if template.has_side_data() {
                row.mark_heap();
            }
            screen.cursor.position.col = col.min(cols - 1);
            screen.cursor.pending_wrap = col >= cols;
            self.last_printed = Some(last_char);
            self.grapheme_target = Some(Position { row: pos.row, col: last_col });
            // As `print` leaves them: the last flag's text, remembered for its cell
            // while it is still the cell to join (later writes advance the generation
            // past the remembered one either way).
            if let Some(at) = flag {
                let mut scratch = std::mem::take(&mut self.cluster_scratch);
                let row = &self.screen().rows[pos.row];
                let cell = &row.cells[at];
                scratch.clear();
                scratch.push(cell.ch);
                scratch.extend(cell.combining());
                self.cluster_scratch_at = (at == last_col).then_some((Position { row: pos.row, col: at }, row.id, row.generation));
                self.cluster_scratch = scratch;
            }
        }
        RunWrite { bytes, join }
    }
    /// Whether the first character of `text` is certain to start a new cluster instead
    /// of joining the cell recorded before this run.
    fn plain_ascii_run_start(&self, text: &str) -> bool {
        let Some(position) = self.grapheme_target else {
            return true;
        };
        let Some(ch) = text.chars().next() else {
            return false;
        };
        if !ch.is_ascii() {
            return false;
        }
        if !self.modes.grapheme_clusters {
            return true;
        }
        let cursor = self.screen().cursor;
        if position.row != cursor.position.row {
            return false;
        }
        let cell = &self.screen().rows[position.row].cells[position.col];
        if cell.width() == 0 {
            return false;
        }
        if cell.ch.is_ascii() && cell.combining_len() == 0 && ch.is_ascii() {
            return true;
        }
        grapheme::join(cell.ch, cell.combining(), ch) == Join::No
    }
    fn print(&mut self, ch: char, emit: &mut impl FnMut(Event)) {
        self.print_with_verdict(ch, None, emit);
    }
    fn wrap_line(&mut self, padding: bool, emit: &mut impl FnMut(Event)) {
        let columns = self.columns();
        // A wrap between side panels cannot join entire physical rows in
        // selection or reflow. The outside text stays on its own line.
        let whole = columns.len() == self.cols();
        let row = self.cursor().row;
        let screen = self.screen_mut();
        screen.rows[row].wrapped = whole;
        screen.rows[row].wrap_padding = whole && padding;
        // Decide whether to scroll using the original column. Wrapping in
        // the right panel at the bottom must not shift the middle panel.
        self.linefeed(emit);
        self.screen_mut().cursor.position.col = columns.start;
    }
    fn print_with_verdict(&mut self, mut ch: char, verdict: Option<Join>, emit: &mut impl FnMut(Event)) {
        self.materialize();
        let charset = self.single_shift.take().unwrap_or(self.charset);
        if self.charsets[charset] {
            ch = dec_graphic(ch);
        }
        if self.modes.grapheme_clusters && self.join_grapheme(ch, verdict, emit) {
            return;
        }
        let width = ch.width().unwrap_or(0).min(2).min(self.cols());
        if width == 0 {
            let cursor = self.screen().cursor;
            let mut col = cursor.position.col;
            let left = self.left_limit(col);
            if !cursor.pending_wrap { col = col.saturating_sub(1).max(left); }
            let screen = self.screen_mut();
            let row = &mut screen.rows[cursor.position.row];
            if row.cells[col].width() == 0 {
                if col == left { return; }
                col -= 1;
            }
            if row.cells[col].push_combining_from(ch, &mut screen.pool) {
                row.record_write(col + 1, 1);
                row.cells[col].set_written(true);
                row.mark_heap();
                // The cell now owns a detached record, so the row must recount.
                row.charge_unknown();
            }
            return;
        }
        let limit = self.right_limit(self.cursor().col);
        if self.screen().cursor.pending_wrap || self.cursor().col + width > limit {
            if self.modes.wrap {
                let row = self.cursor().row;
                // The last column is padding only when it holds nothing. A wide glyph wrapping while the
                // cursor sits on an already-written last column leaves that text visible, and claiming the
                // column as padding would drop it from selection and from a wrapped-row join.
                let last = &self.screen().rows[row].cells[limit - 1];
                let empty = last.width() == 1 && !last.written();
                self.wrap_line(!self.screen().cursor.pending_wrap && empty, emit);
            } else {
                self.screen_mut().cursor.pending_wrap = false;
            }
        }
        let pos = self.cursor();
        let width = width.min(self.cols());
        let cols = self.right_limit(pos.col);
        if pos.col + width > cols {
            return;
        }
        if self.modes.insert {
            self.edit_chars(pos, width, true, false);
        }
        // Pre-clearing cells that will both be overwritten is redundant unless a
        // wide neighbour outside the span needs repair. Preserve the generation
        // advances of the scalar clear path even when the assignments are skipped.
        let cells = &self.screen().rows[pos.row].cells;
        let contained = if width == 1 {
            cells[pos.col].width() == 1
        } else {
            cells[pos.col].width() != 0 && cells[pos.col + 1].width() != 2
        };
        if contained {
            // Only the cells this character takes change, so the blank certificate
            // past them still holds.
            self.screen_mut().rows[pos.row].record_write(pos.col + width, width as u64);
        } else {
            self.clear_wide_at(pos.row, pos.col, self.style.bg);
            if width == 2 {
                self.clear_wide_at(pos.row, pos.col + 1, self.style.bg);
            }
        }
        let template = self.style_template();
        let row = &mut self.screen_mut().rows[pos.row];
        template.overwrite(&mut row.cells[pos.col], ch, width as u8, true);
        if width == 2 {
            let spacer = row.cells[pos.col].spacer();
            row.cells[pos.col + 1] = spacer;
        }
        if template.has_side_data() {
            row.mark_heap();
        }
        row.charge_write(pos.col, width, template.side_identity());
        let cursor = &mut self.screen_mut().cursor;
        cursor.position.col = (pos.col + width).min(cols - 1);
        cursor.pending_wrap = pos.col + width >= cols;
        self.last_printed = Some(ch);
        self.grapheme_target = Some(pos);
    }
    fn join_grapheme(&mut self, ch: char, verdict: Option<Join>, emit: &mut impl FnMut(Event)) -> bool {
        let Some(mut position) = self.grapheme_target else {
            return false;
        };
        // Character properties answer the boundary question for ordinary pairs; the
        // candidate cluster is still built below because a cluster's column width is
        // not a sum of character widths (emoji sequences and variation selectors).
        let verdict = match verdict {
            Some(verdict) => verdict,
            None => {
                let previous = &self.screen().rows[position.row].cells[position.col];
                if ch.is_ascii() && previous.ch.is_ascii() && previous.combining_len() == 0 {
                    return false;
                }
                if previous.width() == 0 {
                    Join::Unknown
                } else {
                    grapheme::join(previous.ch, previous.combining(), ch)
                }
            }
        };
        if verdict == Join::No {
            return false;
        }
        // Build the candidate cluster in a reused buffer instead of allocating a fresh
        // String for every printed non-ASCII character. It is moved back out below and
        // restored on every early return.
        let mut cluster = std::mem::take(&mut self.cluster_scratch);
        let remembered = self.cluster_scratch_at.take();
        {
            let row = &self.screen().rows[position.row];
            let previous = &row.cells[position.col];
            if remembered == Some((position, row.id, row.generation)) {
                debug_assert_eq!(
                    cluster,
                    if previous.width() != 0 { previous.text() } else { String::new() },
                    "the remembered cluster is the cell's"
                );
            } else {
                cluster.clear();
                if previous.width() != 0 {
                    cluster.push(previous.ch);
                    cluster.extend(previous.combining());
                }
            }
            cluster.push(ch);
        }
        // Programs repeat the same families, flags and marked letters, so the exact
        // analysis of the complete candidate is remembered and reused verbatim.
        let cached = self.cluster_analysis(&cluster);
        if verdict == Join::Unknown {
            let joins = match cached {
                Some((joins, _)) => joins,
                None => {
                    let joins = cluster.graphemes(true).nth(1).is_none();
                    if !joins {
                        self.remember_cluster(&cluster, false, 0);
                        self.cluster_scratch = cluster;
                        return false;
                    }
                    joins
                }
            };
            if !joins {
                // A remembered break settles it without walking the segmentation again,
                // and reaches exactly the answer the exact rules gave the first time.
                self.cluster_scratch = cluster;
                return false;
            }
        }
        if self.screen().rows[position.row].cells[position.col].combining_len() >= cell::MAX_COMBINING {
            self.cluster_scratch = cluster;
            return true;
        }
        let old_width = self.screen().rows[position.row].cells[position.col].width();
        // The remembered width is the unclamped `UnicodeWidthStr` measure; the column
        // clamp below is the only part of the decision that depends on this terminal.
        let measured = match cached {
            Some((_, width)) => width,
            None => {
                let width = cluster.width();
                self.remember_cluster(&cluster, true, width);
                width
            }
        };
        let limit = self.right_limit(position.col);
        let mut width = measured.clamp(1, 2).min(self.cols());
        // DECAWM off: keep the cluster inside the last column instead of
        // wrapping and advancing a row (print() clamps the same way).
        if position.col + width > limit && !self.modes.wrap {
            width = limit - position.col;
        }
        if width == usize::from(old_width) && position.col + width <= limit {
            self.cluster_scratch = cluster;
            let screen = self.screen_mut();
            let row = &mut screen.rows[position.row];
            let appended = row.cells[position.col].push_combining_from(ch, &mut screen.pool);
            debug_assert!(appended, "the combining bound was checked above");
            row.record_write(position.col + width, 1);
            row.mark_heap();
            row.charge_unknown();
            self.cluster_scratch_at = Some((position, row.id, row.generation));
            self.grapheme_target = Some(position);
            self.last_printed = Some(ch);
            return true;
        }
        // A cluster growing from one column to two over an ordinary narrow cell (a flag's
        // second indicator, an emoji presentation selector) inside the row: the repair
        // below would blank both cells, record three one-step writes ending at most two
        // columns on, and then store the cell and its spacer. Their net effect is
        // stored directly; one write of three steps records the same generation and
        // certificates.
        #[cfg(test)]
        let direct = !self.general_repair;
        #[cfg(not(test))]
        let direct = true;
        let insert_growth = self.modes.insert && width > usize::from(old_width);
        if direct
            && !insert_growth
            && old_width == 1
            && width == 2
            && position.col + 2 <= limit
            && self.screen().rows[position.row].cells[position.col + 1].width() == 1
        {
            self.cluster_scratch = cluster;
            let cols = limit;
            let screen = self.screen_mut();
            let row = &mut screen.rows[position.row];
            let cell = &mut row.cells[position.col];
            let appended = cell.push_combining_from(ch, &mut screen.pool);
            debug_assert!(appended, "the combining bound was checked above");
            cell.set_width(2);
            let trail = cell.spacer();
            row.cells[position.col + 1] = trail;
            row.record_write(position.col + 2, 3);
            row.mark_heap();
            row.charge_unknown();
            let at = (position, row.id, row.generation);
            screen.cursor = Cursor {
                position: Position { row: position.row, col: (position.col + 2).min(cols - 1) },
                pending_wrap: position.col + 2 >= cols,
            };
            self.cluster_scratch_at = Some(at);
            self.grapheme_target = Some(position);
            self.last_printed = Some(ch);
            return true;
        }
        // Width changes and wrapping still need the complete wide-cell repair. Take the
        // cell instead of cloning it so its combining record can grow in place.
        let mut cell = std::mem::take(&mut self.screen_mut().rows[position.row].cells[position.col]);
        let bg = cell.style().bg;
        self.cluster_scratch = cluster;
        cell.push_combining_from(ch, &mut self.screen_mut().pool);
        cell.set_width(width as u8);
        let wrapped = position.col + width > limit;
        if wrapped {
            self.clear_wide(position.row, position.col, bg, old_width);
            self.wrap_line(true, emit);
            position = self.cursor();
        }
        if insert_growth {
            // The base already inserted its original cells, unless it moved to a different row.
            let inserted = if wrapped { 0 } else { usize::from(old_width) };
            self.edit_chars(Position { row: position.row, col: position.col + inserted },
                            width - inserted, true, false);
        }
        if width != usize::from(old_width) {
            if wrapped {
                // The target is on a different row. Its first cell may be a
                // spacer whose lead sits just outside the left margin.
                self.clear_wide_at(position.row, position.col, bg);
            } else {
                self.clear_wide(position.row, position.col, bg, old_width);
            }
            if width == 2 {
                self.clear_wide_at(position.row, position.col + 1, bg);
            }
        }
        let trail = (width == 2).then(|| cell.spacer());
        let row = &mut self.screen_mut().rows[position.row];
        row.record_write(position.col + width, 1);
        row.cells[position.col] = cell;
        if width == 2 {
            row.cells[position.col + 1] = trail.expect("a wide cluster has a trailing cell");
        }
        row.mark_heap();
        row.charge_unknown();
        self.cluster_scratch_at = Some((position, row.id, row.generation));
        let cols = self.right_limit(position.col);
        self.screen_mut().cursor = Cursor {
            position: Position {
                row: position.row,
                col: (position.col + width).min(cols - 1),
            },
            pending_wrap: position.col + width >= cols,
        };
        self.grapheme_target = Some(position);
        self.last_printed = Some(ch);
        true
    }
    /// Join `tail` (a run's joining character, with `verdict`, and the non-simple
    /// characters after it) into the cluster target in one step, when `print` taking
    /// them one at a time would append each to the cell and keep its width: then it
    /// would neither repair neighbouring cells nor wrap, and the cell's marks, the
    /// row's generation and certificates, the cluster scratch and target and the last
    /// printed character end exactly as this leaves them. Returns false, changing
    /// nothing, otherwise.
    #[inline(never)]
    fn join_tail(&mut self, tail: &str, verdict: Join) -> bool {
        let Some(position) = self.grapheme_target else {
            return false;
        };
        let cols = self.cols();
        let cell = &self.screen().rows[position.row].cells[position.col];
        let old_width = usize::from(cell.width());
        let count = tail.chars().count();
        if old_width == 0
            || position.col + old_width > cols
            || cell.combining_len() + count > cell::MAX_COMBINING
            || tail.bytes().any(|byte| byte.is_ascii())
        {
            return false;
        }
        // The key is the cell's text followed by the tail.
        let mut key = [0u8; CLUSTER_KEY_BYTES];
        let mut len = 0;
        for ch in std::iter::once(cell.ch).chain(cell.combining().iter().copied()) {
            if len + ch.len_utf8() > CLUSTER_KEY_BYTES {
                return false;
            }
            len += ch.encode_utf8(&mut key[len..]).len();
        }
        let base_len = len;
        if len + tail.len() > CLUSTER_KEY_BYTES {
            return false;
        }
        key[len..len + tail.len()].copy_from_slice(tail.as_bytes());
        len += tail.len();
        let found = self.tail_cache.iter().flatten().find(|slot| {
            usize::from(slot.key_len) == len && usize::from(slot.base_len) == base_len && slot.key[..len] == key[..len]
        });
        let analysis = match found {
            Some(analysis) => *analysis,
            None => {
                let width = analyze_tail(cell.ch, cell.combining(), tail, verdict);
                let analysis =
                    TailAnalysis { key_len: len as u8, base_len: base_len as u8, key, first: verdict, width };
                self.tail_cache[self.tail_slot] = Some(analysis);
                self.tail_slot = (self.tail_slot + 1) % TAIL_SLOTS;
                analysis
            }
        };
        // A width of 0 (a step breaks or changes the width) never equals `old_width`.
        if analysis.first != verdict || usize::from(analysis.width).min(cols) != old_width {
            return false;
        }
        let screen = self.screen_mut();
        let row = &mut screen.rows[position.row];
        for ch in tail.chars() {
            let appended = row.cells[position.col].push_combining_from(ch, &mut screen.pool);
            debug_assert!(appended, "the combining bound was checked above");
        }
        row.record_write(position.col + old_width, count as u64);
        row.mark_heap();
        row.charge_unknown();
        let at = (position, row.id, row.generation);
        // SAFETY: `key[..len]` is the cell's characters and `tail`, each encoded whole.
        let text = unsafe { std::str::from_utf8_unchecked(&key[..len]) };
        self.cluster_scratch.clear();
        self.cluster_scratch.push_str(text);
        self.cluster_scratch_at = Some(at);
        self.last_printed = tail.chars().next_back();
        true
    }
    /// The remembered exact analysis of `cluster`, if this terminal has seen it.
    fn cluster_analysis(&self, cluster: &str) -> Option<(bool, usize)> {
        let bytes = cluster.as_bytes();
        self.cluster_cache
            .iter()
            .flatten()
            .find(|slot| usize::from(slot.key_len) == bytes.len() && &slot.key[..bytes.len()] == bytes)
            .map(|slot| (slot.joins, usize::from(slot.width)))
    }
    /// Remember one exact analysis, replacing `cluster_slot` round-robin so the footprint
    /// stays fixed. A candidate longer than a key is not cached; the natural bound is a
    /// lead character plus `MAX_COMBINING` marks plus the incoming one.
    fn remember_cluster(&mut self, cluster: &str, joins: bool, width: usize) {
        let bytes = cluster.as_bytes();
        if bytes.len() > CLUSTER_KEY_BYTES {
            return;
        }
        let mut key = [0u8; CLUSTER_KEY_BYTES];
        key[..bytes.len()].copy_from_slice(bytes);
        let analysis = ClusterAnalysis {
            key_len: bytes.len() as u8,
            key,
            width: width.min(usize::from(u16::MAX)) as u16,
            joins,
        };
        let slot = self.cluster_slot;
        self.cluster_slot = (slot + 1) % CLUSTER_SLOTS;
        self.cluster_cache[slot] = Some(analysis);
    }
    fn scroll(
        &mut self,
        region: Range<usize>,
        lines: i32,
        to_history: bool,
        emit: &mut impl FnMut(Event),
    ) {
        self.scroll_deferring(region, lines, to_history, false, emit);
    }
    fn scroll_deferring(
        &mut self,
        region: Range<usize>,
        lines: i32,
        to_history: bool,
        defer: bool,
        emit: &mut impl FnMut(Event),
    ) {
        if let Some(columns) = &self.lr_margins
            && columns.len() < self.cols()
        {
            // A partial shift leaves the outside cells, images and history
            // anchored on the same rows. Report it as ordinary cell damage.
            let columns = columns.clone();
            let bg = self.style.bg;
            self.screen_mut().scroll_columns(region, columns, lines, bg);
            return;
        }
        self.scroll_rows(region, lines, to_history, defer, emit);
    }
    fn scroll_rows(
        &mut self, region: Range<usize>, lines: i32, to_history: bool, defer: bool, emit: &mut impl FnMut(Event),
    ) {
        let alternate = self.modes.alternate;
        let to_history = to_history && !alternate && region.start == 0;
        let bg = self.style.bg;
        let moved = self
            .screen_mut()
            .scroll_deferring(region.clone(), lines, to_history, bg, defer);
        if moved != 0 {
            emit(Event::Scroll {
                alternate,
                top: region.start,
                bottom: region.end,
                lines: moved,
                history: self.screen().history.len(),
                to_history,
            });
        }
    }
    fn linefeed(&mut self, emit: &mut impl FnMut(Event)) {
        self.linefeed_with(false, emit);
    }
    /// A line feed that may leave the new bottom row's blank refill pending. Only the
    /// line-feed control uses it: the next cell access then comes from another entry
    /// point, each of which completes or consumes the refill first.
    fn linefeed_deferring(&mut self, emit: &mut impl FnMut(Event)) {
        #[cfg(test)]
        if self.blank_at_once {
            self.linefeed(emit);
            return;
        }
        self.linefeed_with(true, emit);
        self.blank_pending = self.screen().has_pending();
    }
    #[inline(always)]
    fn linefeed_with(&mut self, defer: bool, emit: &mut impl FnMut(Event)) {
        let pos = self.cursor();
        let region = self.screen().region.clone();
        if pos.row + 1 == region.end {
            if self.columns().contains(&pos.col) { self.scroll_deferring(region, 1, true, defer, emit); }
        } else if pos.row + 1 < self.rows() {
            self.screen_mut().cursor.position.row += 1;
        }
        self.screen_mut().cursor.pending_wrap = false;
    }
    fn reverse_index(&mut self, emit: &mut impl FnMut(Event)) {
        let region = self.screen().region.clone();
        if self.cursor().row == region.start {
            if self.columns().contains(&self.cursor().col) { self.scroll(region, -1, false, emit); }
        } else {
            self.screen_mut().cursor.position.row = self.cursor().row.saturating_sub(1);
        }
        self.screen_mut().cursor.pending_wrap = false;
    }
    fn tab(&mut self, count: usize, backward: bool) {
        let columns = self.columns();
        let low = if self.modes.origin { columns.start } else { 0 };
        for _ in 0..count.min(self.cols()) {
            let start = self.cursor().col;
            let col = if backward {
                (low..start)
                    .rev()
                    .find(|&i| self.screen().tabs[i])
                    .unwrap_or(low)
            } else {
                (start + 1..columns.end)
                    .find(|&i| self.screen().tabs[i])
                    .unwrap_or(columns.end - 1)
            };
            self.screen_mut().cursor.position.col = col;
        }
        self.screen_mut().cursor.pending_wrap = false;
    }
    fn save_cursor(&mut self) {
        self.screen_mut().saved_cursor = self.screen().cursor;
        self.saved_state[usize::from(self.modes.alternate)] = SavedState {
            style: self.style,
            protection: self.protection,
            origin: self.modes.origin,
            wrap: self.modes.wrap,
            charsets: self.charsets,
            charset: self.charset,
            single_shift: self.single_shift,
        };
    }
    fn restore_cursor(&mut self) {
        self.screen_mut().cursor = self.screen().saved_cursor;
        let saved = self.saved_state[usize::from(self.modes.alternate)];
        self.style = saved.style;
        self.protection = saved.protection;
        self.erase_protection.iso |= saved.protection.iso;
        self.erase_protection.dec |= saved.protection.dec;
        self.style_changed();
        self.modes.origin = saved.origin;
        self.modes.wrap = saved.wrap;
        self.charsets = saved.charsets;
        self.charset = saved.charset;
        self.single_shift = saved.single_shift;
    }
    fn escape(&mut self, intermediate: &[u8], byte: u8, emit: &mut impl FnMut(Event)) {
        if let [slot @ (b'(' | b')' | b'*' | b'+')] = intermediate {
            let index = match slot {
                b'(' => 0,
                b')' => 1,
                b'*' => 2,
                _ => 3,
            };
            self.charsets[index] = byte == b'0';
            return;
        }
        if intermediate == b"#" && byte == b'8' {
            self.screen_mut().region = 0..self.rows();
            if self.lr_margins.is_some() { self.lr_margins = Some(0..self.cols()); }
            self.goto(0, 0, false);
            for row in &mut self.screen_mut().rows {
                row.wrapped = false;
                row.record_full_write(1);
                row.cells.fill(Cell::plain('E'));
                // Alignment fill: no cell owns a side record any more.
                row.charge_plain();
            }
            return;
        }
        if !intermediate.is_empty() {
            return;
        }
        match byte {
            b'6' | b'9' => self.horizontal_index(byte == b'9'),
            b'7' => self.save_cursor(),
            b'8' => self.restore_cursor(),
            b'D' => self.linefeed(emit),
            b'E' => {
                self.linefeed(emit);
                self.carriage_return();
            }
            b'M' => self.reverse_index(emit),
            b'H' => {
                let col = self.cursor().col;
                self.screen_mut().tabs[col] = true;
            }
            b'=' => self.modes.app_keypad = true,
            b'>' => self.modes.app_keypad = false,
            b'V' | b'W' => {
                self.protection.iso = byte == b'V';
                self.erase_protection.iso |= self.protection.iso;
                self.style_changed();
            }
            b'N' => self.single_shift = Some(2),
            b'O' => self.single_shift = Some(3),
            b'c' => self.reset(emit),
            b'Z' => emit(Event::Reply(b"\x1b[?62;22c".to_vec())),
            _ => {}
        }
    }
    /// DECBI / DECFI move one column. At a horizontal edge, shift only
    /// the active scrolling region and discard the column at the far end.
    fn horizontal_index(&mut self, forward: bool) {
        let columns = self.columns();
        let first = columns.start;
        let last = columns.end - 1;
        let screen = self.screen_mut();
        let cursor = &mut screen.cursor;
        cursor.pending_wrap = false;
        if forward && cursor.position.col != last {
            cursor.position.col = (cursor.position.col + 1).min(screen.cols - 1);
            return;
        }
        if !forward && cursor.position.col != first {
            cursor.position.col = cursor.position.col.saturating_sub(1);
            return;
        }
        self.shift_columns(columns, 1, !forward);
    }
    /// Index at an edge shifts the entire region. DECIC and DECDC shift
    /// only the part from the cursor through the right margin.
    fn shift_columns(&mut self, columns: Range<usize>, count: usize, insert: bool) {
        let screen = self.screen_mut();
        if !screen.region.contains(&screen.cursor.position.row) { return; }
        let count = count.min(columns.len());
        let cut = if insert { columns.end - count } else { columns.start + count };
        for row in screen.rows.range_mut(screen.region.clone()) {
            row.record_full_write(1);
            // An inset edit leaves the physical line ending and any wide
            // wrap padding in the right-hand panel untouched.
            if columns.end == row.cells.len() {
                row.wrapped = false;
                row.wrap_padding = false;
            }
            // Remove split glyphs before any rotation can pair unrelated halves.
            row.cut_wide(columns.start, Color::Background);
            row.cut_wide(columns.end, Color::Background);
            row.cut_wide(cut, Color::Background);
            if insert {
                row.cells[columns.clone()].rotate_right(count);
                row.fill_blank(columns.start..columns.start + count, Color::Background);
            } else {
                row.cells[columns.clone()].rotate_left(count);
                row.fill_blank(columns.end - count..columns.end, Color::Background);
            }
        }
    }
    fn goto(&mut self, row: usize, col: usize, origin: bool) {
        let row = if origin && self.modes.origin {
            row.saturating_add(self.screen().region.start)
                .min(self.screen().region.end - 1)
        } else {
            row.min(self.rows() - 1)
        };
        let col = if origin && self.modes.origin {
            self.origin_column(col)
        } else { col.min(self.cols() - 1) };
        self.screen_mut().cursor = Cursor {
            position: Position { row, col },
            pending_wrap: false,
        };
    }
    fn origin_column(&self, col: usize) -> usize {
        let columns = self.columns();
        if self.modes.origin { col.saturating_add(columns.start).min(columns.end - 1) } else { col }
    }
    fn backward(&mut self, mut count: usize) {
        let Position { mut row, mut col } = self.cursor();
        let left = self.left_limit(col);
        if !self.modes.wrap || !(self.modes.reverse_wrap || self.modes.extended_reverse_wrap) {
            self.goto(row, col.saturating_sub(count).max(left), false);
            return;
        }
        // With reverse wrap, the first step at a pending wrap returns to
        // the last cell. This movement never scrolls or enters history.
        if self.screen().cursor.pending_wrap { count = count.saturating_sub(1); }
        let region = &self.screen().region;
        let (top, bottom) = if region.contains(&row) { (region.start, region.end) } else { (0, self.rows()) };
        let cols = self.right_limit(col) - left;
        col -= left;
        if self.modes.extended_reverse_wrap {
            // 1045 treats the region as a ring, even at a hard line break.
            let area = (bottom - top) * cols;
            let offset = ((row - top) * cols + col + area - count % area) % area;
            self.goto(top + offset / cols, left + offset % cols, false);
            return;
        }
        // 45 crosses only actual soft wraps and stops at the first hard break.
        while count > col && row > top && self.screen().rows[row - 1].wrapped {
            count -= col + 1;
            row -= 1;
            col = cols - 1;
        }
        self.goto(row, left + col.saturating_sub(count), false);
    }
    fn vertical(&mut self, count: usize, up: bool, cr: bool) {
        let pos = self.cursor();
        let region = self.screen().region.clone();
        let inside = region.contains(&pos.row);
        let low = if inside { region.start } else { 0 };
        let high = if inside {
            region.end - 1
        } else {
            self.rows() - 1
        };
        let row = if up {
            pos.row.saturating_sub(count).max(low)
        } else {
            pos.row.saturating_add(count).min(high)
        };
        self.goto(row, if cr { self.return_column(Position { row, col: pos.col }) } else { pos.col }, false);
    }
    /// Erase whole rows to blanks of the current background. A row that already holds
    /// only such blanks, with no wrap state, would come out identical: it is left as it
    /// is, generation included, so a snapshot does not resend it.
    fn erase_rows(&mut self, rows: Range<usize>) {
        let bg = self.style.bg;
        for row in self.screen_mut().rows.range_mut(rows) {
            if row.is_blank(bg) && !row.wrapped && !row.wrap_padding {
                continue;
            }
            row.reset_cells(bg);
            row.generation = row.generation.wrapping_add(1);
            row.mark_blank(bg);
            row.wrapped = false;
            row.wrap_padding = false;
        }
    }
    fn erase(&mut self, row: usize, range: Range<usize>) {
        let cols = self.cols();
        let bg = self.style.bg;
        let start = range.start.min(cols);
        let end = range.end.min(cols);
        if start < end {
            if start == 0 && end == cols {
                self.erase_rows(row..row + 1);
                return;
            } else {
                self.clear_wide_at(row, start, bg);
                if end < cols && self.screen().rows[row].cells[end].width() == 0 {
                    self.clear_wide_at(row, end, bg);
                }
                let line = &mut self.screen_mut().rows[row];
                line.record_write(end, 0);
                line.fill_blank(start..end, bg);
            }
        }
        if end == cols {
            self.screen_mut().rows[row].wrapped = false;
            self.screen_mut().rows[row].wrap_padding = false;
        }
    }
    /// ED, EL and ECH respect ISO protected fields. DECSED and DECSEL
    /// also skip cells written with DECSCA, regardless of the margins.
    fn erase_line(&mut self, row: usize, columns: Range<usize>, selective: bool) {
        let iso = self.erase_protection.iso;
        let dec = selective && self.erase_protection.dec;
        if (!iso && !dec) || self.screen().rows[row].heap_free() {
            self.erase(row, columns);
            return;
        }
        let mut start = columns.start;
        for col in columns.clone() {
            let protection = self.screen().rows[row].cells[col].protection();
            if (iso && protection.iso) || (dec && protection.dec) {
                if start < col { self.erase(row, start..col); }
                start = col + 1;
            }
        }
        if start < columns.end { self.erase(row, start..columns.end); }
    }

    fn erase_protected_display(&mut self, mode: u16, selective: bool) {
        let pos = self.cursor();
        let rows = match mode {
            0 => pos.row..self.rows(),
            1 => 0..pos.row + 1,
            2 => 0..self.rows(),
            _ => return,
        };
        for row in rows {
            let columns = match mode {
                0 if row == pos.row => pos.col..self.cols(),
                1 if row == pos.row => 0..pos.col + 1,
                _ => 0..self.cols(),
            };
            self.erase_line(row, columns, selective);
        }
    }

    fn whole_glyphs(cells: &[Cell], mut range: Range<usize>) -> Range<usize> {
        if cells[range.start].width() == 0 { range.start = range.start.saturating_sub(1); }
        if range.end < cells.len() && cells[range.end].width() == 0 { range.end += 1; }
        range
    }

    /// DECSERA consults the DEC attribute only. Replace the glyph with
    /// spaces retaining its visual rendition, clearing marks and links.
    fn selective_rectangle(&mut self, rows: Range<usize>, columns: Range<usize>) {
        let mut blank = Cell::blank(Color::Background);
        let protect = self.erase_protection.dec;
        for row in self.screen_mut().rows.range_mut(rows) {
            let range = Self::whole_glyphs(&row.cells, columns.clone());
            let mut erased_end = 0;
            let mut col = range.start;
            while col < range.end {
                // Both columns of a wide glyph are erased or preserved together.
                let end = (col + usize::from(row.cells[col].width().max(1))).min(range.end);
                let cells = &mut row.cells[col..end];
                if !protect || !cells.iter().any(|c| c.protection().dec) {
                    let style = cells[0].style();
                    if style != blank.style() {
                        blank = CellStyle::new(&style, None).cell(' ', 1, false);
                    }
                    cells.fill(blank.clone());
                    erased_end = end;
                }
                col = end;
            }
            if erased_end != 0 {
                row.record_full_write(1);
                row.charge_unknown();
                if erased_end == row.cells.len() {
                    row.wrapped = false;
                    row.wrap_padding = false;
                }
            }
        }
    }

    fn erase_display(&mut self, mode: u16, emit: &mut impl FnMut(Event)) {
        let pos = self.cursor();
        let rows = self.rows();
        let cols = self.cols();
        match mode {
            0 => {
                self.erase(pos.row, pos.col..cols);
                self.erase_rows(pos.row + 1..rows);
            }
            1 => {
                self.erase_rows(0..pos.row);
                self.erase(pos.row, 0..pos.col + 1);
            }
            2 => {
                emit(Event::ClearVisible {
                    alternate: self.modes.alternate,
                    rows,
                });
                if !self.modes.alternate && self.preserve_erased_screen {
                    let used = self
                        .screen()
                        .rows
                        .iter()
                        .rposition(|row| row.used() != 0)
                        .map_or(0, |i| i + 1);
                    self.scroll_rows(0..rows, used as i32, true, false, emit);
                }
                self.erase_rows(0..rows);
            }
            3 => {
                self.screen_mut().clear_history();
                emit(Event::ClearHistory);
            }
            _ => {}
        }
    }
    /// DEC rectangles use one-based inclusive bounds, relative to the
    /// origin when enabled. Missing or zero end coordinates mean the edge.
    fn rectangle(&self, c: &Csi, first: usize) -> Option<(Range<usize>, Range<usize>)> {
        let (rows, columns) = self.addressing_area();
        let span = |i: usize, area: Range<usize>| {
            let start = area.start + c.count(i).min(area.len()) - 1;
            let end = match c.value(i + 2, 0) {
                0 => area.end,
                n => area.start + usize::from(n).min(area.len()),
            };
            (start < end).then_some(start..end)
        };
        Some((span(first, rows)?, span(first + 1, columns)?))
    }

    fn change_attributes(&mut self, c: &Csi, rows: Range<usize>, columns: Range<usize>) {
        let change = AttributeChange::from_csi(c);
        if change.mask == 0 && change.underline.is_none() { return; }
        let rectangle = self.attribute_extent == 2;
        let mut previous: Option<StyleCache> = None;
        let height = rows.len();
        for (i, row) in self.screen_mut().rows.range_mut(rows).enumerate() {
            // In stream mode only the endpoints are relative to the origin.
            // Intervening rows span their full width, excluding unwritten cells.
            let start = if rectangle || i == 0 { columns.start } else { 0 };
            let end = if rectangle || i + 1 == height { columns.end } else { row.cells.len() };
            let range = Self::whole_glyphs(&row.cells, start..end);
            let mut changed = false;
            for cell in &mut row.cells[range.clone()] {
                if !rectangle && !cell.written() && cell.width() != 0 { continue; }
                let original = cell.style();
                let style = change.apply(original);
                if style == original { continue; }
                let protection = cell.protection();
                let link = cell.link();
                let slot = match &previous {
                    Some(slot) if slot.matches(style, protection, link) => slot,
                    _ => previous.insert(StyleCache::new(style, protection, link)),
                };
                slot.template.restyle(cell);
                changed = true;
            }
            if changed {
                row.record_full_write(1);
                row.charge_unknown();
                if Cell::any_own_records(&row.cells[range]) { row.mark_heap(); }
            }
        }
    }

    fn edit_rectangle(&mut self, c: &Csi) {
        if c.params.iter().any(|p| p.len() != 1) { return; }
        if matches!(c.final_byte, b'r' | b't') {
            if let Some((rows, columns)) = self.rectangle(c, 0) {
                self.change_attributes(c, rows, columns);
            }
            return;
        }
        let limit = match c.final_byte { b'x' => 5, b'z' | b'{' => 4, b'v' => 8, _ => return };
        if c.params.len() > limit { return; }
        let Some((rows, columns)) = self.rectangle(c, usize::from(c.final_byte == b'x')) else { return };
        if c.final_byte == b'{' {
            self.selective_rectangle(rows, columns);
            return;
        }
        if c.final_byte == b'v' {
            // AkiTTY has one page per active screen. Page parameters clamp
            // to that page and never address the inactive screen or history.
            let (area_rows, area_cols) = self.addressing_area();
            let top = area_rows.start + c.count(5).min(area_rows.len()) - 1;
            let left = area_cols.start + c.count(6).min(area_cols.len()) - 1;
            let height = rows.len().min(area_rows.end - top);
            let width = columns.len().min(area_cols.end - left);
            if top == rows.start && left == columns.start { return; }
            // Walk away from an overlap and snapshot just one source row.
            // Cut a partial glyph in the snapshot without modifying its source.
            let mut saved = Vec::with_capacity(width);
            for n in 0..height {
                let dy = if top > rows.start { height - n - 1 } else { n };
                saved.clear();
                saved.extend_from_slice(&self.screen().rows[rows.start + dy].cells[columns.start..columns.start + width]);
                if saved[0].width() == 0 { saved[0] = Cell::blank(self.style.bg); }
                if saved[width - 1].width() == 2 { saved[width - 1] = Cell::blank(self.style.bg); }
                self.write_rectangle_row(top + dy, left..left + width, &saved);
            }
            return;
        }
        let cell = if c.final_byte == b'z' {
            Cell::blank(self.style.bg)
        } else {
            let mut ch = match c.value(0, 0) {
                0 => ' ',
                n @ (32..=126 | 160..=255) => char::from(n as u8),
                _ => return,
            };
            if self.charsets[self.charset] { ch = dec_graphic(ch); }
            CellStyle::new(&self.style, None).with_protection(self.protection).cell(ch, 1, true)
        };
        let fill = vec![cell; columns.len()];
        for row in rows { self.write_rectangle_row(row, columns.clone(), &fill); }
    }

    fn write_rectangle_row(&mut self, y: usize, columns: Range<usize>, cells: &[Cell]) {
        let bg = self.style.bg;
        let row = &mut self.screen_mut().rows[y];
        row.record_full_write(1);
        row.cut_wide(columns.start, bg);
        row.cut_wide(columns.end, bg);
        if columns.end == row.cells.len() {
            row.wrapped = false;
            row.wrap_padding = false;
        }
        row.cells[columns].clone_from_slice(cells);
        if Cell::any_own_records(cells) { row.mark_heap(); }
        row.charge_unknown();
    }

    fn edit_chars(&mut self, pos: Position, count: usize, insert: bool, erase_only: bool) {
        let mut cols = self.cols();
        if !erase_only && let Some(margins) = &self.lr_margins {
            if !margins.contains(&pos.col) { return; }
            cols = margins.end;
        }
        let count = count.min(cols - pos.col);
        let bg = self.style.bg;
        // ICH, DCH and ECH edit in place; the next print must not wrap first.
        self.screen_mut().rows[pos.row].record_full_write(1);
        self.screen_mut().cursor.pending_wrap = false;
        if erase_only {
            self.erase_line(pos.row, pos.col..pos.col + count, false);
            return;
        }
        let row = &mut self.screen_mut().rows[pos.row];
        row.cut_wide(cols, bg);
        if insert {
            row.cells[pos.col..cols].rotate_right(count);
            row.fill_blank(pos.col..pos.col + count, bg);
        } else {
            // A delete that starts inside a wide pair leaves that glyph's lead outside the range and
            // shifts a foreign spacer in beside it. The width-adjacency repair below cannot tell that
            // spacer from the lead's own, so the lead would survive carrying another glyph's
            // presentation. Blank the split lead first, as an overwrite that splits one does.
            if count > 0 && pos.col > 0 && row.cells[pos.col].width() == 0 { row.put_blank(pos.col - 1, bg); }
            row.cells[pos.col..cols].rotate_left(count);
            row.fill_blank(cols - count..cols, bg);
        }
        // Edits can split either boundary of a wide cell. Repair orphan halves; the
        // blank may own a side record (an RGB background), which `put_blank` records.
        for col in pos.col.saturating_sub(1)..cols {
            if row.cells[col].width() == 2 && (col + 1 == cols || row.cells[col + 1].width() != 0)
                || row.cells[col].width() == 0 && (col == 0 || row.cells[col - 1].width() != 2)
            {
                row.put_blank(col, bg);
            }
        }
    }
    #[inline(always)]
    fn csi(&mut self, c: &Csi, emit: &mut impl FnMut(Event)) {
        // SGR changes future writes only. A row pending after a scroll already
        // holds its erase background and can still be filled around the next write.
        if c.final_byte == b'm' && c.prefix.is_none() && c.intermediates.is_empty() {
            self.sgr(&c.params);
            return;
        }
        self.materialize();
        self.csi_other(c, emit);
    }
    fn csi_other(&mut self, c: &Csi, emit: &mut impl FnMut(Event)) {
        let n = c.count(0);
        let pos = self.cursor();
        if c.intermediates == b"$" && c.final_byte == b'p' && matches!(c.prefix, None | Some(b'?')) {
            if self.dec_level.is_some_and(|level| level < 63) { return; }
            for param in &c.params {
                let mode = param.first().copied().flatten().unwrap_or(0);
                let ansi = c.prefix.is_none();
                let status = match self.mode(mode, ansi) {
                    Some(true) => 1,
                    Some(false) => 2,
                    // The ECMA-48 transfer, lock, control representation, editing
                    // direction, unit and tabulation options are permanently off.
                    None if ansi && matches!(mode, 1..=3 | 5 | 7 | 10 | 11 | 13..=18) => 4,
                    None => 0,
                };
                emit(Event::Reply(
                    format!(
                        "\x1b[{}{mode};{status}$y",
                        if c.prefix == Some(b'?') { "?" } else { "" }
                    )
                    .into_bytes(),
                ));
            }
            return;
        }
        if c.prefix.is_none() && self.dec_level.is_none_or(|level| level >= 64) {
            if c.intermediates == b"$" && matches!(c.final_byte, b'x' | b'z' | b'v' | b'{' | b'r' | b't') {
                self.edit_rectangle(c);
                return;
            }
            if c.intermediates == b"*" && c.final_byte == b'x' && c.params.len() <= 1
                && c.params.iter().all(|p| p.len() == 1) && c.value(0, 0) <= 2
            {
                self.attribute_extent = c.value(0, 0) as u8;
                return;
            }
        }
        if c.prefix.is_none() && c.intermediates == b" " && c.final_byte == b'q' {
            self.modes.cursor_shape = c.value(0, 0).min(6) as u8;
            self.modes.cursor_blink = c.value(0, 0) < 2 || c.value(0, 0) % 2 == 1;
            return;
        }
        if c.prefix.is_none() && c.intermediates == b"'" && matches!(c.final_byte, b'}' | b'~')
            && self.dec_level.is_none_or(|level| level >= 64)
            && c.params.len() <= 1 && c.params.iter().all(|p| p.len() == 1)
        {
            let columns = self.columns();
            if columns.contains(&pos.col) {
                self.shift_columns(pos.col..columns.end, n, c.final_byte == b'}');
            }
            return;
        }
        if c.prefix.is_none() && c.intermediates == b"\"" && c.final_byte == b'q'
            && c.params.len() <= 1 && c.params.iter().all(|p| p.len() == 1)
            && c.value(0, 0) <= 2
        {
            self.protection.dec = c.value(0, 0) == 1;
            self.erase_protection.dec = true;
            self.style_changed();
            return;
        }
        let soft_reset = c.prefix.is_none() && c.intermediates == b"!" && c.final_byte == b'p';
        // Only select levels with explicit 7-bit replies. Do not claim to
        // transmit raw C1 controls when the host uses UTF-8.
        let select_level = c.prefix.is_none() && c.intermediates == b"\"" && c.final_byte == b'p'
            && c.params.len() == 2 && c.params.iter().all(|p| p.len() == 1)
            && (61..=65).contains(&c.value(0, 0)) && c.value(1, 0) == 1;
        if soft_reset || select_level {
            if select_level {
                self.dec_level = Some(c.value(0, 0));
                self.keep_on_column_change = false;
            }
            self.style = Style::default();
            self.protection = Protection::default();
            self.erase_protection = Protection::default();
            self.style_changed();
            self.modes.cursor_visible = true;
            self.charsets = [false; 4];
            self.charset = 0;
            self.single_shift = None;
            self.screen_mut().saved_cursor = Cursor::default();
            self.saved_state[usize::from(self.modes.alternate)] = SavedState::default();
            self.modes.origin = false;
            self.modes.insert = false;
            self.modes.app_cursor = false;
            self.modes.app_keypad = false;
            self.modes.wrap = true;
            self.modes.reverse_wrap = false;
            self.modes.extended_reverse_wrap = false;
            self.lr_margins = None;
            self.screen_mut().cursor.pending_wrap = false;
            self.saved_modes = SavedModes::default();
            self.screen_mut().region = 0..self.rows();
            return;
        }
        if !c.intermediates.is_empty() {
            return;
        }
        if c.final_byte == b'u' && c.prefix.is_some() {
            self.keyboard(c, emit);
            return;
        }
        if matches!(c.final_byte, b'h' | b'l') && matches!(c.prefix, None | Some(b'?')) {
            for p in &c.params {
                self.set_mode(
                    p.first().copied().flatten().unwrap_or(0),
                    c.prefix != Some(b'?'),
                    c.final_byte == b'h',
                    emit,
                );
            }
            return;
        }
        match (c.prefix, c.final_byte) {
            (None, b'A') => self.vertical(n, true, false),
            (None, b'B' | b'e') => self.vertical(n, false, false),
            (Some(b'>'), b'e') => {
                if c.params.is_empty() { self.margin_options = 0; }
                for p in &c.params {
                    match p.as_slice() {
                        [None | Some(0)] => self.margin_options = 0,
                        [Some(bits)] => self.margin_options |= (bits & 7) as u8,
                        _ => {}
                    }
                }
            }
            (Some(b'?'), b'e') if c.params.is_empty() => {
                let response = if self.margin_options == 0 { "\x1b[>0e".into() }
                    else { format!("\x1b[>0;{}e", self.margin_options) };
                emit(Event::Reply(response.into_bytes()));
            }
            (None, b'C' | b'a') => self.goto(pos.row, (pos.col + n).min(self.right_limit(pos.col) - 1), false),
            (None, b'D') => self.backward(n),
            (None, b'E') => self.vertical(n, false, true),
            (None, b'F') => self.vertical(n, true, true),
            (None, b'G' | b'`') => self.goto(pos.row, self.origin_column(n - 1), false),
            (None, b'd') => {
                let row = if self.modes.origin {
                    let region = &self.screen().region;
                    (region.start + n - 1).min(region.end - 1)
                } else { n - 1 };
                self.goto(row, pos.col, false);
            }
            (None, b'H' | b'f') => self.goto(n - 1, c.count(1) - 1, true),
            (None, b'I') => self.tab(n, false),
            (None, b'Z') => self.tab(n, true),
            (None | Some(b'?'), b'J' | b'K') => {
                let selective = c.prefix.is_some();
                let mode = c.value(0, 0);
                if selective && (mode > 2 || c.params.len() > 1 || c.params.iter().any(|p| p.len() != 1)) {
                    return;
                }
                if c.final_byte == b'K' {
                    let columns = match mode {
                        0 => pos.col..self.cols(),
                        1 => 0..pos.col + 1,
                        2 => 0..self.cols(),
                        _ => return,
                    };
                    self.erase_line(pos.row, columns, selective);
                } else if selective || (mode <= 2 && self.erase_protection.iso && self.screen().rows.iter()
                    .any(|row| !row.heap_free() && row.cells.iter().any(|cell| cell.protection().iso)))
                {
                    // Full-screen clears may scroll into history or discard
                    // graphics. Never do either while preserving field data.
                    self.erase_protected_display(mode, selective);
                } else {
                    self.erase_display(mode, emit);
                }
                self.screen_mut().cursor.pending_wrap = false;
            }
            (None, b'@') => self.edit_chars(pos, n, true, false),
            (None, b'P') => self.edit_chars(pos, n, false, false),
            (None, b'X') => self.edit_chars(pos, n, false, true),
            (None, b'L' | b'M') => {
                let region = self.screen().region.clone();
                let columns = self.columns();
                if region.contains(&pos.row) && columns.contains(&pos.col) {
                    self.scroll(
                        pos.row..region.end,
                        (n as i32) * if c.final_byte == b'L' { -1 } else { 1 },
                        false,
                        emit,
                    );
                    // IL and DL return the cursor to the left margin (VT510, xterm).
                    self.goto(pos.row, columns.start, false);
                }
            }
            (None, b'S' | b'T') => self.scroll(
                self.screen().region.clone(),
                (n as i32) * if c.final_byte == b'S' { 1 } else { -1 },
                c.final_byte == b'S',
                emit,
            ),
            (None, b'b') => {
                if let Some(ch) = self.last_printed {
                    for _ in 0..n.min(MAX_CELLS) {
                        self.print(ch, emit);
                    }
                }
            }
            (None, b'g') => match c.value(0, 0) {
                0 => self.screen_mut().tabs[pos.col] = false,
                3 => self.screen_mut().tabs.fill(false),
                _ => {}
            },
            (Some(b'>'), b'm') if c.value(0, 0) == 4 => {
                self.modes.modify_other_keys = c.value(1, 0).min(2) as u8
            }
            (None, b'r') => {
                let start = n - 1;
                let bottom = c.value(1, 0);
                let end = if bottom == 0 { self.rows() } else { usize::from(bottom).min(self.rows()) };
                // Equal margins are invalid and must not move the cursor.
                if start + 1 < end {
                    self.screen_mut().region = start..end;
                    self.goto(0, 0, true);
                }
            }
            (Some(b'?'), b's' | b'r') => {
                for param in &c.params {
                    let [Some(mode)] = param.as_slice() else { continue };
                    if matches!(mode, 1000 | 1002 | 1003) {
                        if c.final_byte == b's' {
                            self.saved_modes.mouse_tracking = Some(self.modes.mouse_tracking());
                        } else if let Some(saved) = self.saved_modes.mouse_tracking {
                            self.modes.set_mouse_tracking(saved);
                        }
                        continue;
                    }
                    let Some(slot) = SAVABLE_MODES.iter().position(|value| value == mode) else { continue };
                    if c.final_byte == b's' {
                        self.saved_modes.switches[slot] = self.mode(*mode, false);
                    } else if let Some(saved) = self.saved_modes.switches[slot]
                        && self.mode(*mode, false) == Some(!saved)
                    {
                        self.set_mode(*mode, false, saved, emit);
                    }
                }
            }
            (None, b's') if self.lr_margins.is_some() => {
                let left = n - 1;
                let right = match c.value(1, 0) {
                    0 => self.cols(),
                    value => usize::from(value).min(self.cols()),
                };
                if left + 1 < right && c.params.len() <= 2 && c.params.iter().all(|p| p.len() <= 1) {
                    self.lr_margins = Some(left..right);
                    self.goto(0, 0, true);
                }
            }
            (None, b's') => self.save_cursor(),
            (None, b'u') => self.restore_cursor(),
            (None | Some(b'?'), b'n') if c.value(0, 0) == 6 => {
                // Both CPR forms report coordinates in the current origin mode.
                let (rows, columns) = self.addressing_area();
                let row = pos.row.saturating_sub(rows.start);
                let col = pos.col.saturating_sub(columns.start);
                emit(Event::Reply(
                    format!("\x1b[{}{};{}R", if c.prefix.is_some() { "?" } else { "" }, row + 1, col + 1)
                        .into_bytes(),
                ));
            }
            (None, b'n') if c.value(0, 0) == 5 => emit(Event::Reply(b"\x1b[0n".to_vec())),
            (Some(b'?'), b'n') if c.params.len() == 1 && c.params[0].len() == 1 => {
                // Report only this emulated terminal's capabilities. No host
                // printer, keyboard layout, pointing device or memory is read.
                let reply: &[u8] = match c.value(0, 0) {
                    15 => b"\x1b[?13n",   // No printer port
                    25 => b"\x1b[?21n",   // User-defined keys are locked
                    55 => b"\x1b[?53n",   // No DEC locator
                    56 => b"\x1b[?57;0n", // Unknown locator type
                    62 => b"\x1b[0*{",    // No macro storage
                    75 => b"\x1b[?70n",   // No serial communication errors
                    85 => b"\x1b[?83n",   // One session on this PTY
                    _ => return,
                };
                emit(Event::Reply(reply.to_vec()));
            }
            (None, b'c') if c.value(0, 0) == 0 => emit(Event::Reply(b"\x1b[?62;22c".to_vec())),
            (Some(b'>'), b'c') => emit(Event::Reply(b"\x1b[>1;139;0c".to_vec())),
            (Some(b'='), b'c') => emit(Event::Reply(b"\x1bP!|414b4954\x1b\\".to_vec())),
            (Some(b'>'), b'q') => emit(Event::Reply(b"\x1bP>|AkiTTY\x1b\\".to_vec())),
            (None, b't') => match c.value(0, 0) {
                14 => emit(Event::Reply(
                    format!(
                        "\x1b[4;{};{}t",
                        self.rows() as u64 * u64::from(self.cell_pixels.1),
                        self.cols() as u64 * u64::from(self.cell_pixels.0)
                    )
                    .into_bytes(),
                )),
                16 => emit(Event::Reply(
                    format!("\x1b[6;{};{}t", self.cell_pixels.1, self.cell_pixels.0).into_bytes(),
                )),
                18 => emit(Event::Reply(
                    format!("\x1b[8;{};{}t", self.rows(), self.cols()).into_bytes(),
                )),
                22 => {
                    if self.title_stack.len() < 16 {
                        self.title_stack.push(self.title.clone());
                    }
                }
                23 => {
                    if let Some(title) = self.title_stack.pop() {
                        self.title = title.clone();
                        emit(Event::Title(title));
                    }
                }
                _ => {}
            },
            _ => {}
        }
    }

    pub fn mode(&self, mode: u16, ansi: bool) -> Option<bool> {
        if ansi {
            return match mode {
                4 => Some(self.modes.insert),
                20 => Some(self.modes.newline),
                _ => None,
            };
        }
        Some(match mode {
            1 => self.modes.app_cursor,
            3 => false,
            5 => self.modes.reverse_video,
            6 => self.modes.origin,
            7 => self.modes.wrap,
            12 => self.modes.cursor_blink,
            25 => self.modes.cursor_visible,
            45 => self.modes.reverse_wrap,
            47 | 1047 | 1049 => self.modes.alternate,
            66 => self.modes.app_keypad,
            67 => self.modes.backarrow_key,
            69 if self.dec_level.is_none_or(|level| level >= 64) => self.lr_margins.is_some(),
            95 if self.dec_level.is_none_or(|level| level >= 65) => self.keep_on_column_change,
            1000 => self.modes.mouse_click,
            1002 => self.modes.mouse_drag,
            1003 => self.modes.mouse_motion,
            1004 => self.modes.focus_reporting,
            1005 => self.modes.mouse_utf8,
            1006 => self.modes.mouse_sgr,
            1007 => self.modes.alternate_scroll,
            1036 => self.modes.alt_escape,
            1045 => self.modes.extended_reverse_wrap,
            2027 if self.grapheme_supported => self.modes.grapheme_clusters,
            2004 => self.modes.bracketed_paste,
            2026 => self.sync_deadline.is_some(),
            _ => return None,
        })
    }
    fn set_mode(&mut self, mode: u16, ansi: bool, enabled: bool, emit: &mut impl FnMut(Event)) {
        if ansi {
            match mode {
                4 => self.modes.insert = enabled,
                20 => self.modes.newline = enabled,
                _ => {}
            }
            return;
        }
        match mode {
            1 => self.modes.app_cursor = enabled,
            3 => {
                self.screen_mut().region = 0..self.rows();
                if self.lr_margins.is_some() { self.lr_margins = Some(0..self.cols()); }
                // The host still owns window and PTY dimensions. DECNCSM
                // suppresses only the usual DECCOLM erase.
                if !self.keep_on_column_change { self.erase_display(2, emit); }
                self.goto(0, 0, false);
            }
            5 => self.modes.reverse_video = enabled,
            6 => {
                self.modes.origin = enabled;
                self.goto(0, 0, true);
            }
            7 => self.modes.wrap = enabled,
            12 => self.modes.cursor_blink = enabled,
            25 => self.modes.cursor_visible = enabled,
            45 => self.modes.reverse_wrap = enabled,
            47 | 1047 | 1049 => {
                if self.modes.alternate == enabled {
                    return;
                }
                if enabled && mode == 1049 {
                    self.save_cursor();
                }
                if enabled && mode != 47 {
                    self.alternate.clear();
                    self.saved_state[1] = SavedState::default();
                }
                self.modes.alternate = enabled;
                if !enabled && mode == 1049 {
                    self.restore_cursor();
                }
                emit(Event::Alternate(enabled));
            }
            66 => self.modes.app_keypad = enabled,
            67 => self.modes.backarrow_key = enabled,
            69 if self.mode(69, false) == Some(!enabled) => {
                self.lr_margins = enabled.then_some(0..self.cols());
                self.screen_mut().cursor.pending_wrap = false;
            }
            95 if self.mode(95, false).is_some() => self.keep_on_column_change = enabled,
            1000 | 1002 | 1003 => self.modes.set_mouse_tracking(if enabled { mode } else { 0 }),
            1004 => self.modes.focus_reporting = enabled,
            1005 => self.modes.mouse_utf8 = enabled,
            1006 => self.modes.mouse_sgr = enabled,
            1007 => self.modes.alternate_scroll = enabled,
            1036 => self.modes.alt_escape = enabled,
            1045 => self.modes.extended_reverse_wrap = enabled,
            1048 => {
                if enabled {
                    self.save_cursor();
                } else {
                    self.restore_cursor();
                }
            }
            2004 => self.modes.bracketed_paste = enabled,
            2027 if self.grapheme_supported => self.modes.grapheme_clusters = enabled,
            _ => {}
        }
    }
    fn keyboard(&mut self, c: &Csi, emit: &mut impl FnMut(Event)) {
        let flags = (c.value(0, 0) & 31) as u8;
        match c.prefix {
            Some(b'?') => emit(Event::Reply(
                format!("\x1b[?{}u", self.keyboard_flags()).into_bytes(),
            )),
            Some(b'>') => {
                let screen = self.screen_mut();
                if screen.keyboard_stack.len() == 16 {
                    screen.keyboard_stack.remove(0);
                }
                screen.keyboard_stack.push(screen.keyboard_flags);
                screen.keyboard_flags = flags;
            }
            Some(b'<') => {
                // An explicit 0 pops nothing; count() would clamp it to 1 (that clamp is for cursor movement).
                for _ in 0..usize::from(c.value(0, 1)).min(17) {
                    let screen = self.screen_mut();
                    screen.keyboard_flags = screen.keyboard_stack.pop().unwrap_or(0);
                }
            }
            Some(b'=') => {
                let screen = self.screen_mut();
                match c.value(1, 1) {
                    1 => screen.keyboard_flags = flags,
                    2 => screen.keyboard_flags |= flags,
                    3 => screen.keyboard_flags &= !flags,
                    _ => {}
                }
            }
            _ => {}
        }
    }
    fn sgr(&mut self, params: &[Vec<Option<u16>>]) {
        self.style_changed();
        if params.is_empty() {
            self.style = Style::default();
            return;
        }
        let mut index = 0;
        while index < params.len() {
            let part = &params[index];
            let value = part.first().copied().flatten().unwrap_or(0);
            match value {
                0 => self.style = Style::default(),
                1 => self.style.attrs |= cell::BOLD,
                2 => self.style.attrs |= cell::FAINT,
                3 => self.style.attrs |= cell::ITALIC,
                4 => {
                    self.style.underline = part.get(1).copied().flatten().unwrap_or(1).min(5) as u8
                }
                5 | 6 => self.style.attrs |= cell::BLINK,
                7 => self.style.attrs |= cell::INVERSE,
                8 => self.style.attrs |= cell::INVISIBLE,
                9 => self.style.attrs |= cell::STRIKE,
                21 => self.style.underline = 2,
                22 => self.style.attrs &= !(cell::BOLD | cell::FAINT),
                23 => self.style.attrs &= !cell::ITALIC,
                24 => self.style.underline = 0,
                25 => self.style.attrs &= !cell::BLINK,
                27 => self.style.attrs &= !cell::INVERSE,
                28 => self.style.attrs &= !cell::INVISIBLE,
                29 => self.style.attrs &= !cell::STRIKE,
                30..=37 => self.style.fg = Color::Indexed((value - 30) as u8),
                40..=47 => self.style.bg = Color::Indexed((value - 40) as u8),
                90..=97 => self.style.fg = Color::Indexed((value - 90 + 8) as u8),
                100..=107 => self.style.bg = Color::Indexed((value - 100 + 8) as u8),
                39 => self.style.fg = Color::Foreground,
                49 => self.style.bg = Color::Background,
                59 => self.style.underline_color = None,
                38 | 48 | 58 => {
                    let mut color = None;
                    if part.len() > 1 {
                        if part.get(1) == Some(&Some(5)) {
                            color = part
                                .get(2)
                                .copied()
                                .flatten()
                                .filter(|n| *n < 256)
                                .map(|n| Color::Indexed(n as u8));
                        } else if part.get(1) == Some(&Some(2)) {
                            let start = if part.len() >= 6 { 3 } else { 2 };
                            color = parse_channels(&part[start..]);
                        }
                    } else if let Some(kind) = params
                        .get(index + 1)
                        .and_then(|p| p.first())
                        .copied()
                        .flatten()
                    {
                        if kind == 5 {
                            color = params
                                .get(index + 2)
                                .and_then(|p| p.first())
                                .copied()
                                .flatten()
                                .filter(|n| *n < 256)
                                .map(|n| Color::Indexed(n as u8));
                            index = (index + 2).min(params.len());
                        } else if kind == 2 {
                            let channels: [Option<u16>; 3] = std::array::from_fn(|offset| {
                                params.get(index + 2 + offset).and_then(|p| p.first()).copied().flatten()
                            });
                            color = parse_channels(&channels);
                            index = (index + 4).min(params.len());
                        }
                    }
                    if let Some(color) = color {
                        match value {
                            38 => self.style.fg = color,
                            48 => self.style.bg = color,
                            _ => self.style.underline_color = Some(color),
                        }
                    }
                }
                _ => {}
            }
            index += 1;
        }
    }
    fn osc(&mut self, payload: &[u8], terminator: Terminator, emit: &mut impl FnMut(Event)) {
        let split = payload
            .iter()
            .position(|&b| b == b';')
            .unwrap_or(payload.len());
        let number = std::str::from_utf8(&payload[..split])
            .ok()
            .and_then(|s| s.parse::<u16>().ok());
        let body = payload.get(split + 1..).unwrap_or_default();
        let end = if terminator == Terminator::Bell {
            "\x07"
        } else {
            "\x1b\\"
        };
        match number {
            Some(0 | 2) => {
                if body.len() > self.title_max_bytes {
                    return;
                }
                self.title = String::from_utf8_lossy(body)
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(self.title_max_chars)
                    .collect();
                emit(Event::Title(self.title.clone()));
            }
            Some(8) => {
                if let Some(split) = body.iter().position(|&b| b == b';') {
                    let uri = &body[split + 1..];
                    let uri = std::str::from_utf8(uri).ok().filter(|s| {
                        !s.is_empty() && s.len() <= 2048 && !s.chars().any(char::is_control)
                    });
                    self.style_changed();
                    if let Some(uri) = uri {
                        self.link_id = self.link_id.wrapping_add(1).max(1);
                        self.link = Some(Arc::new(Link { id: self.link_id, uri: uri.into() }));
                    } else {
                        self.link = None;
                    }
                }
            }
            Some(52) => {
                if let Some(split) = body.iter().position(|&b| b == b';') {
                    // The reply names the selection back. xterm's selections are a few letters, so
                    // only a short selector is reflected: a long one would echo up to a whole string
                    // payload into the reply budget.
                    let clipboard = std::str::from_utf8(&body[..split])
                        .ok()
                        .filter(|selector| selector.len() <= 16 && !selector.chars().any(char::is_control))
                        .unwrap_or("c");
                    let data = &body[split + 1..];
                    if data == b"?" {
                        emit(Event::Reply(
                            format!("\x1b]52;{clipboard};{end}").into_bytes(),
                        ));
                    } else if data.len() <= 87384
                        && let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data)
                        && bytes.len() <= 65536
                        && let Ok(text) = String::from_utf8(bytes)
                    {
                        emit(Event::Clipboard(text));
                    }
                }
            }
            Some(4) => {
                let text = String::from_utf8_lossy(body);
                let mut parts = text.split(';');
                // One query per palette slot is a whole palette. A string of repeated queries would
                // otherwise turn each four payload bytes into a reply event.
                let mut queries = 0usize;
                while let (Some(index), Some(color)) = (parts.next(), parts.next()) {
                    if let Ok(index @ 0..=255) = index.parse::<u8>() {
                        if color == "?" {
                            if queries == 256 { continue; }
                            queries += 1;
                            self.color_reply(4, Color::Indexed(index), Some(index), end, emit);
                        } else if let Some(rgb) = parse_color(color) {
                            self.palette.set(usize::from(index), Some(rgb));
                        }
                    }
                }
            }
            Some(10..=12) => {
                for (code, color) in
                    (number.unwrap()..).zip(String::from_utf8_lossy(body).split(';'))
                {
                    if code > 12 {
                        break;
                    }
                    let role = if code == 11 {
                        Color::Background
                    } else {
                        Color::Foreground
                    };
                    if color == "?" {
                        self.color_reply(code, role, None, end, emit);
                    } else if let Some(rgb) = parse_color(color) {
                        self.palette.set(
                            match code {
                                11 => 257,
                                12 => 258,
                                _ => 256,
                            },
                            Some(rgb),
                        );
                    }
                }
            }
            Some(104) => {
                if body.is_empty() {
                    for index in 0..256 {
                        self.palette.set(index, None);
                    }
                } else {
                    for part in String::from_utf8_lossy(body).split(';') {
                        if let Ok(index @ 0..=255) = part.parse::<usize>() {
                            self.palette.set(index, None);
                        }
                    }
                }
            }
            Some(110) => self.palette.set(256, None),
            Some(111) => self.palette.set(257, None),
            Some(112) => self.palette.set(258, None),
            _ => emit(Event::Osc(payload.to_vec())),
        }
    }
    fn color_reply(
        &self,
        code: u16,
        color: Color,
        index: Option<u8>,
        end: &str,
        emit: &mut impl FnMut(Event),
    ) {
        let rgb = if code == 12 {
            self.palette
                .cursor()
                .unwrap_or_else(|| self.palette.resolve(Color::Foreground))
        } else {
            self.palette.resolve(color)
        };
        let prefix = index.map_or(String::new(), |i| format!("{i};"));
        emit(Event::Reply(
            format!(
                "\x1b]{code};{prefix}rgb:{:04x}/{:04x}/{:04x}{end}",
                (rgb >> 16 & 255) * 257,
                (rgb >> 8 & 255) * 257,
                (rgb & 255) * 257
            )
            .into_bytes(),
        ));
    }
    fn sgr_report(&self) -> String {
        let mut parts = vec!["0".to_string()];
        for (flag, code) in [
            (cell::BOLD, 1),
            (cell::FAINT, 2),
            (cell::ITALIC, 3),
            (cell::BLINK, 5),
            (cell::INVERSE, 7),
            (cell::INVISIBLE, 8),
            (cell::STRIKE, 9),
        ] {
            if self.style.attrs & flag != 0 {
                parts.push(code.to_string());
            }
        }
        if self.style.underline != 0 {
            parts.push(format!("4:{}", self.style.underline));
        }
        for (color, selector) in [
            (Some(self.style.fg), 38),
            (Some(self.style.bg), 48),
            (self.style.underline_color, 58),
        ] {
            match color {
                Some(Color::Indexed(index)) => parts.push(format!("{selector};5;{index}")),
                Some(Color::Rgb(rgb)) => parts.push(format!(
                    "{selector};2;{};{};{}",
                    rgb[0], rgb[1], rgb[2]
                )),
                _ => {}
            }
        }
        format!("{}m", parts.join(";"))
    }
    fn dcs(&mut self, payload: Vec<u8>, emit: &mut impl FnMut(Event)) {
        if payload.starts_with(b"$q") {
            let query = &payload[2..];
            let answer = match query {
                b"m" => Some(self.sgr_report()),
                b"*x" if self.dec_level.is_none_or(|level| level >= 64) => {
                    Some(format!("{}*x", self.attribute_extent))
                }
                b"\"p" => self.dec_level.map(|level| format!("{level};1\"p")),
                b"\"q" => Some(format!("{}\"q", u8::from(self.protection.dec))),
                b"s" if self.mode(69, false).is_some() => {
                    let columns = self.columns();
                    Some(format!("{};{}s", columns.start + 1, columns.end))
                }
                b"r" => Some(format!(
                    "{};{}r",
                    self.screen().region.start + 1,
                    self.screen().region.end
                )),
                b" q" => Some(format!("{} q", self.modes.cursor_shape)),
                _ => None,
            };
            emit(Event::Reply(
                match answer {
                    Some(value) => format!("\x1bP1$r{value}\x1b\\"),
                    None => "\x1bP0$r\x1b\\".into(),
                }
                .into_bytes(),
            ));
        } else {
            emit(Event::Dcs(payload));
        }
    }
    pub fn resize(
        &mut self,
        cols: usize,
        rows: usize,
        mut emit: impl FnMut(Event),
    ) -> Result<(), &'static str> {
        Self::validate_size(cols, rows)?;
        if (cols, rows) == (self.cols(), self.rows()) {
            return Ok(());
        }
        // A size change can move or split the cluster a pending join targets, so it is dropped. A
        // same-size resize changes no position and must leave it alone, or a following variation
        // selector silently fails to widen the grapheme it joined to.
        self.grapheme_target = None;
        self.cluster_scratch_at = None;
        let resized = self.main.resize_with_map(cols, rows, true);
        let alternate_delta = self.alternate.resize(cols, rows, false);
        if self.lr_margins.is_some() { self.lr_margins = Some(0..cols); }
        emit(Event::Resize {
            old_history: resized.old_history,
            history_delta: resized.history_delta,
            history: self.main.history.len(),
            row_map: resized.row_map,
            alternate_delta,
            rows,
        });
        self.revision = self.revision.wrapping_add(1);
        Ok(())
    }
    fn reset(&mut self, emit: &mut impl FnMut(Event)) {
        let cols = self.cols();
        let rows = self.rows();
        // RIS clears both screens, but keeps configured history capacity.
        self.main.clear_history();
        for row in self.main.rows.iter_mut().take(rows) {
            row.reset_cells(Color::Background);
            row.wrapped = false;
            row.generation = row.generation.wrapping_add(1);
            row.mark_blank(Color::Background);
        }
        self.main.cursor = Cursor::default();
        self.main.saved_cursor = Cursor::default();
        self.main.region = 0..rows;
        self.lr_margins = None;
        self.margin_options = 0;
        self.attribute_extent = 0;
        self.keep_on_column_change = false;
        self.dec_level = None;
        self.main.keyboard_stack.clear();
        self.main.keyboard_flags = 0;
        self.main.selection = None;
        self.main.tabs = (0..cols).map(|col| col != 0 && col % 8 == 0).collect();
        self.alternate.clear();
        self.modes = Modes::default();
        self.style = Style::default();
        self.palette.reset();
        self.protection = Protection::default();
        self.erase_protection = Protection::default();
        self.link = None;
        self.style_changed();
        self.modes.grapheme_clusters = self.grapheme_supported;
        self.grapheme_target = None;
        self.charsets = [false; 4];
        self.charset = 0;
        self.single_shift = None;
        self.title.clear();
        self.title_stack.clear();
        self.last_printed = None;
        self.saved_state = [SavedState::default(); 2];
        self.saved_modes = SavedModes::default();
        emit(Event::Reset);
        emit(Event::Title(String::new()));
    }
}

/// Only the last literal end matters, even in a chunk with many frames.
/// Offset zero also represents no match: a start always consumes at least one byte.
fn last_sync_end(bytes: &[u8]) -> usize {
    let end = b"\x1b[?2026l";
    bytes.windows(end.len()).rposition(|window| window == end).unwrap_or(0)
}

/// Grow the plain one-column regional indicator at `col` of `row` into a flag with
/// `second`, as `join_grapheme`'s direct branch would: the indicator appended, the
/// width and spacer, two more generation steps (the run records the third with its
/// advance), and the heap flag and charge for the record the cell now owns.
#[inline(never)]
fn grow_flag(row: &mut Row, pool: &mut RecordPool, col: usize, second: char) {
    let cell = &mut row.cells[col];
    debug_assert!(cell.width() == 1 && cell.combining_len() == 0);
    let appended = cell.push_combining_from(second, pool);
    debug_assert!(appended, "a fresh cell has room for a mark");
    cell.set_width(2);
    let trail = cell.spacer();
    row.cells[col + 1] = trail;
    row.record_write(col + 2, 2);
    row.mark_heap();
    row.charge_unknown();
}

/// Whether `ch` is a regional indicator.
fn regional_indicator(ch: char) -> bool {
    ('\u{1f1e6}'..='\u{1f1ff}').contains(&ch)
}
fn char_width(ch: char, cols: usize) -> usize {
    if ch.is_ascii() {
        1
    } else {
        ch.width().unwrap_or(0).min(2).min(cols)
    }
}
fn parse_channels(parts: &[Option<u16>]) -> Option<Color> {
    let [Some(r), Some(g), Some(b), ..] = parts else {
        return None;
    };
    if *r > 255 || *g > 255 || *b > 255 {
        return None;
    }
    Some(Color::rgb(*r as u8, *g as u8, *b as u8))
}
fn parse_color(text: &str) -> Option<u32> {
    if let Some(hex) = text.strip_prefix('#') {
        // X11 #RGB specifies the high bits of each channel. Keep the
        // high byte for longer specifications, padding shorter ones with zero.
        if !matches!(hex.len(), 3 | 6 | 9 | 12) || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        let width = hex.len() / 3;
        let mut rgb = 0;
        for i in 0..3 {
            let offset = i * width;
            let digits = &hex[offset..offset + width.min(2)];
            let value = u32::from_str_radix(digits, 16).ok()?;
            rgb = (rgb << 8) | if width == 1 { value << 4 } else { value };
        }
        return Some(rgb);
    }
    let mut channels = text.strip_prefix("rgb:")?.split('/');
    let mut rgb = 0;
    for _ in 0..3 {
        let part = channels.next()?;
        if part.is_empty() || part.len() > 4 || !part.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        let n = u32::from_str_radix(part, 16).ok()?;
        rgb = (rgb << 8) | (n * 255 / ((1u32 << (part.len() * 4)) - 1));
    }
    if channels.next().is_some() {
        return None;
    }
    Some(rgb)
}
fn dec_graphic(ch: char) -> char {
    match ch {
        '`' => '◆',
        'a' => '▒',
        'f' => '°',
        'g' => '±',
        'j' => '┘',
        'k' => '┐',
        'l' => '┌',
        'm' => '└',
        'n' => '┼',
        'o' => '⎺',
        'p' => '⎻',
        'q' => '─',
        'r' => '⎼',
        's' => '⎽',
        't' => '├',
        'u' => '┤',
        'v' => '┴',
        'w' => '┬',
        'x' => '│',
        'y' => '≤',
        'z' => '≥',
        '{' => 'π',
        '|' => '≠',
        '}' => '£',
        '~' => '·',
        _ => ch,
    }
}

/// What `simple_stretch` wrote.
struct Stretch {
    bytes: usize,
    col: usize,
    last_col: usize,
    last_char: char,
    /// It stopped after a non-ASCII character followed by a long ASCII stretch.
    handoff: bool,
}

/// Write the leading `simple_width` characters of `text` (valid UTF-8) into `cells`
/// from `col`, as `write_run_cells` writes them after a simple character: plain
/// `words` over cells that own no record, each cell checked for containment unless
/// `PENDING` (a pending row reads as blanks). Stops before any other character, a
/// character that does not fit before `cols` or an uncontained cell, and after a
/// non-ASCII character that `ASCII_HANDOFF` printable ASCII bytes follow.
#[inline(never)]
fn simple_stretch<const PENDING: bool>(
    cells: &mut [Cell],
    text: &[u8],
    mut col: usize,
    cols: usize,
    words: [u32; 3],
) -> Stretch {
    // SAFETY: the caller passes a suffix of a `&str` that starts at a character
    // boundary.
    let text = unsafe { std::str::from_utf8_unchecked(text) };
    // The state lives in locals so it stays in registers; the result is built once.
    let mut bytes = 0;
    let mut last_col = col;
    let mut last_char = ' ';
    let mut handoff = false;
    let input = text.as_bytes();
    while let Some(&lead) = input.get(bytes) {
        // Decode by lead byte and decide `simple_width` from the ranges each length can
        // reach: printable ASCII (a run holds no other ASCII), two-byte scalars below
        // U+0300, and the three-byte kana, CJK and Hangul blocks. Four-byte scalars are
        // never simple.
        let (ch, len, width) = match lead {
            0x00..=0x7f => (u32::from(lead), 1, 1),
            0xc2..=0xcb => {
                let code = (u32::from(lead & 0x1f) << 6) | u32::from(input[bytes + 1] & 0x3f);
                if code < 0xa0 || matches!(code, 0xa9 | 0xad | 0xae) {
                    break;
                }
                (code, 2, 1)
            }
            0xe3..=0xed => {
                let code = (u32::from(lead & 0x0f) << 12)
                    | (u32::from(input[bytes + 1] & 0x3f) << 6)
                    | u32::from(input[bytes + 2] & 0x3f);
                if !matches!(code, 0x3041..=0x3096 | 0x30a1..=0x30fa | 0x4e00..=0x9fff | 0xac00..=0xd7a3) {
                    break;
                }
                (code, 3, 2)
            }
            _ => break,
        };
        debug_assert!(ch >= 0x80 || (0x20..=0x7e).contains(&ch), "a run holds printable ASCII only");
        // SAFETY: `text` is valid UTF-8 and `ch` is the scalar its sequence at `bytes`
        // encodes.
        let ch = unsafe { char::from_u32_unchecked(ch) };
        debug_assert_eq!(grapheme::simple_width(ch), Some(width as u8));
        debug_assert_eq!(ch.len_utf8(), len);
        let width = width.min(cols);
        if col + width > cols {
            break;
        }
        if !PENDING {
            let contained = if width == 1 {
                cells[col].width() == 1
            } else {
                cells[col].width() != 0 && cells[col + 1].width() != 2
            };
            if !contained {
                break;
            }
        }
        cells[col].store_heap_free(Cell::from_packed(ch, words[width - 1]));
        if width == 2 {
            cells[col + 1].store_heap_free(Cell::from_packed(' ', words[2]));
        }
        last_col = col;
        last_char = ch;
        col += width;
        bytes += len;
        if len != 1
            && text.as_bytes().get(bytes).is_some_and(u8::is_ascii)
            && let Some(&next) = text.as_bytes()[bytes..].first_chunk::<ASCII_HANDOFF>()
            && u128::from_ne_bytes(next) & u128::from_ne_bytes([0x80; ASCII_HANDOFF]) == 0
        {
            handoff = true;
            break;
        }
    }
    Stretch { bytes, col, last_col, last_char, handoff }
}

/// The byte length of `text`'s first character and the characters after it that are
/// not `simple_width` characters.
fn cluster_tail(text: &str) -> usize {
    let mut chars = text.char_indices();
    if chars.next().is_none() {
        return 0;
    }
    chars.find(|&(_, ch)| grapheme::simple_width(ch).is_some()).map_or(text.len(), |(index, _)| index)
}

/// Simulate `print` taking each character of `tail` into the cell `lead` + `marks`:
/// the pair verdict (`first` for the first character, as the run writer gave it),
/// settled by exact segmentation when it is `Unknown`, and the clamped width of each
/// candidate. Returns the width every step keeps, or 0 when a step breaks or changes
/// the width.
fn analyze_tail(lead: char, marks: &[char], tail: &str, first: Join) -> u8 {
    let mut marks = marks.to_vec();
    let mut cluster = String::from(lead);
    cluster.extend(marks.iter());
    let mut width = None;
    for (index, ch) in tail.chars().enumerate() {
        let verdict = if index == 0 { first } else { grapheme::join(lead, &marks, ch) };
        cluster.push(ch);
        let joins = match verdict {
            Join::No => false,
            Join::Yes => true,
            Join::Unknown => cluster.graphemes(true).nth(1).is_none(),
        };
        if !joins {
            return 0;
        }
        let step = cluster.width().clamp(1, 2) as u8;
        if *width.get_or_insert(step) != step {
            return 0;
        }
        marks.push(ch);
    }
    width.unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn feed(term: &mut Terminal, bytes: &[u8]) -> Vec<Event> {
        feed_at(term, bytes, 0)
    }
    fn feed_at(term: &mut Terminal, bytes: &[u8], now: u64) -> Vec<Event> {
        let mut events = Vec::new();
        term.feed(bytes, now, |e| events.push(e));
        #[cfg(test)]
        for screen in [&term.main, &term.alternate] {
            for row in screen.rows.iter().chain(&screen.history) {
                row.assert_charge_matches_recount(std::str::from_utf8(bytes).unwrap_or("<bytes>"));
            }
        }
        events
    }
    // Compare all protocol and cell state, excluding only reset-range certificates
    // and retained parameter allocations, which may differ between fast/scalar paths.
    fn state(term: &Terminal) -> String {
        format!("{:?}{:?}{:?}{:?}{:?}{:?}", term.parser,
            term.main.state_for_test(), term.alternate.state_for_test(),
            (&term.modes, &term.palette, term.style, term.cell_pixels, term.revision,
             &term.title, &term.link, term.link_id, &term.title_stack, &term.saved_state, &term.saved_modes),
            (term.charsets, term.charset, term.single_shift, term.last_printed, term.sync_deadline,
             scalar_queue(term), term.sync.bytes, term.grapheme_supported, term.grapheme_target,
             &term.lr_margins, term.margin_options, term.dec_level),
            (&term.cluster_scratch, term.preserve_erased_screen, term.title_max_bytes, term.title_max_chars,
             term.protection, term.erase_protection, term.keep_on_column_change, term.attribute_extent))
    }
    /// The synchronized queue as the per-character action list it stands for, so a
    /// run-holding queue compares equal to the scalar path's queue.
    fn scalar_queue(term: &Terminal) -> Vec<Action> {
        let mut actions = Vec::new();
        for entry in &term.sync.entries {
            match entry {
                Deferred::Text(range, _) => actions.extend(term.sync.text[range.clone()].chars().map(Action::Print)),
                Deferred::Csi(csi) => actions.push(Action::Csi(csi.clone())),
                Deferred::Control(byte) => actions.push(Action::Control(*byte)),
                Deferred::Action(action) => actions.push(action.clone()),
            }
        }
        actions
    }
    /// The original scalar action path is an independent reference for run writes.
    fn feed_scalar(term: &mut Terminal, bytes: &[u8], now: u64) -> Vec<Event> {
        let mut events = Vec::new();
        term.expire_sync(now, |event| events.push(event));
        let mut parser = std::mem::take(&mut term.parser);
        parser.feed(bytes, |action| term.dispatch(action, now, &mut |event| events.push(event)));
        term.parser = parser;
        // As `feed` does: a scroll may leave its new row's refill pending.
        term.materialize();
        if !bytes.is_empty() { term.revision = term.revision.wrapping_add(1); }
        events
    }

    #[test]
    fn every_regional_indicator_pair_measures_two_columns() {
        use unicode_width::UnicodeWidthStr;
        for first in '\u{1f1e6}'..='\u{1f1ff}' {
            assert!(regional_indicator(first));
            assert_eq!(char_width(first, 8), 1);
            for second in '\u{1f1e6}'..='\u{1f1ff}' {
                assert_eq!(format!("{first}{second}").width(), 2, "{first}{second}");
            }
        }
        assert!(!regional_indicator('\u{1f1e5}') && !regional_indicator('\u{1f200}'));
    }

    #[test]
    fn simple_stretches_take_exactly_the_simple_characters() {
        // The stretch decodes by lead byte; every scalar a run can hold is taken exactly
        // when `simple_width` says so, at its width and length, and nothing is written
        // otherwise.
        let template = CellStyle::new(&Style::default(), None);
        let words = template.plain_words().expect("the default style packs");
        for code in 0x20..=0x2ffffu32 {
            let Some(ch) = char::from_u32(code) else { continue };
            if code == 0x7f {
                continue;
            }
            let text = format!("{ch}x");
            let mut cells = vec![Cell::blank(Color::Background); 8];
            let stretch = simple_stretch::<true>(&mut cells, text.as_bytes(), 0, 8, words);
            match grapheme::simple_width(ch) {
                Some(width) => {
                    assert_eq!(stretch.bytes, ch.len_utf8() + 1, "{code:#x}");
                    assert_eq!(stretch.col, usize::from(width) + 1, "{code:#x}");
                    assert_eq!((cells[0].ch, cells[0].width()), (ch, width), "{code:#x}");
                }
                None => assert_eq!(stretch.bytes, 0, "{code:#x}"),
            }
        }
    }

    #[test]
    fn clusters_growing_in_place_match_the_general_repair() {
        // Flags and presentation selectors grow a cell from one column to two, over
        // blanks, text, wide glyphs, spacers and styled cells, at and near the edge,
        // with and without autowrap, one character per feed and in whole runs.
        let corpus = [
            "🇯🇵 🇺🇸🇬🇧 ☺\u{fe0f} ❤\u{fe0f}x",
            "\x1b[1;1Habcdefgh\x1b[1;1H🇯🇵\x1b[1;4H☺\u{fe0f}",
            "\x1b[2;1H中中中中\x1b[2;1H🇯🇵\x1b[2;4H🇺🇸",
            "\x1b[3;7H🇯🇵\x1b[3;8H☺\u{fe0f}\x1b[3;6H❤\u{fe0f}",
            "\x1b[?7l\x1b[1;8H🇯🇵\x1b[?7h",
            "\x1b[48;2;1;2;3m\x1b[1;1H\x1b]8;;https://example.test\x1b\\🇯🇵\x1b]8;;\x1b\\\x1b[0m",
            "\x1b[1;1Hx\u{301}\x1b[1;1H🇯🇵 ok",
            // Runs of indicators, flags before text and marks, and pending rows.
            "\x1b[2;1H🇯🇵🇺🇸🇬\x1b[2;1H🇯🇵🇺\u{301}🇸x🇯🇵\u{200d}🇺🇸",
            "\x1b[3;1H\n\n\n🇯🇵 🇺🇸 \x1b[1;1H中🇯🇵\x1b[1;2H🇯🇵",
            // Over narrow cells: a mark after an indicator written in the run, and a
            // wide glyph right after the first indicator.
            "\x1b[1;1Habcdefgh\x1b[1;1H🇯🇵🇺\u{301}x\x1b[2;1Hab中中\x1b[2;2H🇯🇵",
        ];
        for cols in [2, 3, 8] {
            for whole in [true, false] {
                let mut direct = Terminal::new(cols, 3, 0).unwrap();
                let mut general = Terminal::new(cols, 3, 0).unwrap();
                general.general_repair = true;
                direct.enable_grapheme_support(true);
                general.enable_grapheme_support(true);
                for text in corpus {
                    let pieces: Vec<String> =
                        if whole { vec![text.to_string()] } else { text.chars().map(String::from).collect() };
                    for piece in pieces {
                        let mut events = Vec::new();
                        direct.feed(piece.as_bytes(), 0, |event| events.push(event));
                        let mut expected = Vec::new();
                        general.feed(piece.as_bytes(), 0, |event| expected.push(event));
                        assert_eq!(events, expected, "cols={cols} whole={whole} text={text:?}");
                        assert_eq!(state(&direct), state(&general), "cols={cols} whole={whole} text={text:?}");
                    }
                }
            }
        }
    }

    #[test]
    fn vertical_tab_and_form_feed_are_line_feeds_and_carriage_return_is_not() {
        for control in [b'\n', 0x0b, 0x0c] {
            let mut term = Terminal::new(10, 3, 0).unwrap();
            feed(&mut term, b"abc");
            feed(&mut term, &[control]);
            assert_eq!(term.cursor(), Position { row: 1, col: 3 }, "control {control:#x}");
            feed(&mut term, b"\r");
            assert_eq!(term.cursor(), Position { row: 1, col: 0 });
        }
    }

    #[test]
    fn rows_left_pending_by_a_line_feed_match_rows_blanked_at_once() {
        // Each case follows a line feed that scrolls a full screen (so the recycled row
        // holds stale text) with one way of reaching cells before the next store.
        let follow = [
            "after", "\x1b[K", "\x1b[1K", "\x1b[2K", "\x1b[J", "\x1b[1J", "\x1b[3@", "\x1b[2P",
            "\x1b[3X", "\x1b[L", "\x1b[M", "\x1b[S", "\x1b[T", "\x1b[2;3r\x1b[3;1H\n",
            "\x1bD", "\x1bE", "\x1bM", "\x1b7\x1b[H\x1b8x", "\x1b[?1049hx\x1b[?1049ly",
            "\x08\x08z", "\tq", "\r\nnext", "\n\n\nthree", "中wide", "e\u{301}", "\u{301}x",
            "\x1b]8;;https://example.test\x1b\\link\x1b]8;;\x1b\\", "\x1b[4hins\x1b[4l",
            "\x1b(0qqq\x1b(B", "a\x1b[3b", "\x1b#8", "\x1bcreset", "\x1b[5Cmid", "\x1b[48;2;1;2;3mbg\x1b[0m",
            "\x1b[48;2;1;2;3m\nbg\x1b[0m", "\x1b[41m\n\x1b[0mx", "\x1b[?2026hframe\nrow\x1b[?2026l",
            "\x1b[?2026h\nrow", "\x1b]0;title\x07t", "\x1bPq\x1b\\d", "\x1b[6n", "\x1b[?7lnowrapnowrap\x1b[?7h",
            "full line", "\x1b[1;3;4:3;58;2;9;9;9mul\x1b[0m", "\x1b[3b", "\x1b(0\nqqq\x1b(B",
            "\x1b[4h\nins\x1b[4l", "\x1b*0\x1bN\nq", "\x1b[?2026hrow\n", "\x1b[?2026h\x1b[2;3r\n\x1b[3b",
            "\x1b[2;3r\x1b[3;1H\n\x1b[r\x1b[3;1H\n\x1b[3b", "\x1b[?7l\n\x1b[3b\x1b[?7h", "\x1b[3S\x1b[3b",
            "\x1b[?1049h\n\x1b[?1049l\x1b[3b", "\x1b[?2026h\n\x1b#8\x1b[?2026l", "\x1b[?2026h\n\x1b[3b\x1b[?2026l",
            "\x1b[?2026h\n\x1b(0q\x1b(B\x1b[?2026l",
        ];
        for cols in [1, 4, 9] {
            for history in [0, 5] {
                for graphemes in [false, true] {
                    // Stale narrow cells, and stale wide cells and spacers.
                    for (case, fill) in follow.iter().flat_map(|case| {
                        ["#########\r\n%%%%%%%%%\r\n@@@@@@@@@", "中中中中#\r\n#中中中中\r\n中中中中"].map(|fill| (*case, fill))
                    }) {
                        let input = format!("{fill}\n{case}\n{case}");
                        let mut deferred = Terminal::new(cols, 3, history).unwrap();
                        let mut reference = Terminal::new(cols, 3, history).unwrap();
                        reference.blank_at_once = true;
                        deferred.enable_grapheme_support(graphemes);
                        reference.enable_grapheme_support(graphemes);
                        // An open synchronized frame is also applied by its timeout.
                        for (now, chunk) in [Some(input.as_bytes()), None, Some(b"tail\n"), Some(b"")].into_iter().enumerate() {
                            let now = now as u64 * 1_000;
                            let mut events = Vec::new();
                            let mut expected = Vec::new();
                            if let Some(chunk) = chunk {
                                deferred.feed(chunk, now, |event| events.push(event));
                                reference.feed(chunk, now, |event| expected.push(event));
                            } else {
                                deferred.expire_sync(u64::MAX, |event| events.push(event));
                                reference.expire_sync(u64::MAX, |event| expected.push(event));
                            }
                            assert_eq!(events, expected, "cols={cols} history={history} case={case:?}");
                            assert!(!deferred.blank_pending && !deferred.main.has_pending() && !deferred.alternate.has_pending());
                            assert_eq!(state(&deferred), state(&reference), "cols={cols} history={history} graphemes={graphemes} case={case:?}");
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn sgr_after_scrolling_keeps_the_erase_background_across_feed_boundaries() {
        let output = "\x1b[3;1H\x1b[44m\r\n\x1b[0mX";
        for (setup, end) in [
            ("", ""),
            ("\x1b[?1049h", ""),
            ("\x1b[?2026h", "\x1b[?2026l"),
            ("\x1b[2;3r", ""),
        ] {
            let sequence = format!("{setup}{output}{end}");
            for split in 0..=sequence.len() {
                let mut term = Terminal::new(5, 3, 0).unwrap();
                feed(&mut term, &sequence.as_bytes()[..split]);
                feed(&mut term, &sequence.as_bytes()[split..]);
                let row = term.screen().rows.back().unwrap();
                assert_eq!(row.cells[0].ch, 'X');
                assert_eq!(row.cells[0].style().bg, Color::Background);
                assert_eq!(row.cells[1].style().bg, Color::Indexed(4), "setup {setup:?}, split {split}");
            }
        }
    }

    #[test]
    fn scrolling_ascii_preserves_a_scrolled_back_viewport() {
        let mut fast = Terminal::new(40, 2, 8).unwrap();
        let mut scalar = Terminal::new(40, 2, 8).unwrap();
        for text in ["start\r\nline 2\r\nline 3", "\r\nnext\r\nmore", "\r\nlast\r\nend"] {
            fast.main.scroll_display(1);
            scalar.main.scroll_display(1);
            assert_eq!(feed_at(&mut fast, text.as_bytes(), 0), feed_scalar(&mut scalar, text.as_bytes(), 0));
            assert_eq!(state(&fast), state(&scalar));
        }
    }

    #[test]
    fn wrapping_ascii_runs_match_scalar_at_margins_and_split_marks() {
        let corpus = [
            "01234567", "ab0123456789xyz1234567890\r\n",
            "123456語", "\u{303}", "go0123456789abcd中e\u{301}終",
            "\r\nabcdefgh", "\x1b[?7lAB\x1b[?7h\x1b[6n",
            "\x1b[?1049h012345678901234567890123456789\x1b[?1049l",
            "\x1b[2;3r\x1b[3;1H12345678abcdefgh \u{301}X\x1b[r",
            "\x1b[48;2;1;2;3m123456語\u{301}abcde123456789\x1b[0m",
            "\x1b[?2026h12345678abcdefgh\nyz\x1b[?2026l\x1b[6n",
        ];
        for cols in [1, 2, 8] {
            for history in [0, 1, 5] {
                for clusters in [false, true] {
                    for chunk in [1, 9, 256] {
                        assert_corpus_matches_scalar(cols, 3, history, clusters, &corpus, chunk);
                    }
                }
            }
        }
    }

    #[test]
    fn ascii_tails_after_wide_text_stop_at_the_margin_and_preserve_join_targets() {
        let corpus = [
            "界01234567", "\r\n界012345678", "\r\n界0123456789\u{301}中\x1b[2b",
            "\r\n字\u{301}0123456789abcdef語", "\u{302}\x1b[6n",
            "\r\n\x1b[42m漢0123456789\x1b[0m\u{301}\r\n", "\x1b[?7l中0123456789\x1b[?7h",
        ];
        for cols in [1, 2, 3, 10, 11, 12, 24] {
            for history in [0, 1] {
                for chunk in [1, 11, 13, 128] {
                    assert_corpus_matches_scalar(cols, 2, history, false, &corpus, chunk);
                }
            }
        }
    }

    #[test]
    fn recycled_rows_keep_only_the_new_prefix_and_erase_background() {
        let input = [
            "\x1b[48;2;3;4;5mRGB old row\x1b[0m\r\n",
            "\x1b]8;;https://example.test\x1b\\linked text\x1b]8;;\x1b\\\r\n",
            "界\u{301}語\u{302}abcdefghi\u{303}\r\nstale trailing text",
            "\x1b[44m\r\nx\r\n字\u{300}\r\n\x1b[0my\r\nend\x1b[6n",
            "\r\n1234567890\r\nshort\r\n\r\n\x1b[2K\r\n漢\x1b[6n",
        ];
        for history in [0, 1, 3] {
            for chunk in [2, 11, 128] {
                let mut fast = Terminal::new(20, 2, history).unwrap();
                let mut scalar = Terminal::new(20, 2, history).unwrap();
                scalar.blank_at_once = true;
                for text in input.into_iter().cycle().take(input.len() * 2) {
                    fast.main.scroll_display(1);
                    scalar.main.scroll_display(1);
                    for bytes in text.as_bytes().chunks(chunk) {
                        assert_eq!(feed_at(&mut fast, bytes, 0), feed_scalar(&mut scalar, bytes, 0));
                        assert!(!fast.main.has_pending());
                        assert_eq!(state(&fast), state(&scalar), "history={history} chunk={chunk} input={text:?}");
                        assert_eq!(fast.main.history_bytes_for_test(),
                                   fast.main.history.iter().map(Row::recount_for_test).sum::<usize>());
                    }
                }
            }
        }
    }

    #[test]
    fn fresh_marks_after_a_styled_prefix_keep_the_exact_history_charge() {
        let marks = format!("{}語{}字", "あ\u{301}".repeat(10), "\u{302}".repeat(cell::MAX_COMBINING + 1));
        let text = format!("\x1b[48;2;1;2;3mhead\x1b[0m{marks}123456789\u{300}語\u{301}");
        let edit = "\r\x1b[5Gabc\x1b[6n\r\none\r\ntwo\r\nthree\r\n";
        for chunk in [1, 7, 16, 256] {
            let mut fast = Terminal::new(48, 2, 1).unwrap();
            let mut scalar = Terminal::new(48, 2, 1).unwrap();
            scalar.blank_at_once = true;
            for step in [&text[..], "\r\nnext\r\n", &text[..], edit] {
                for bytes in step.as_bytes().chunks(chunk) {
                    assert_eq!(feed_at(&mut fast, bytes, 0), feed_scalar(&mut scalar, bytes, 0));
                    assert_eq!(state(&fast), state(&scalar), "chunk={chunk} step={step:?}");
                    assert_charges_exact(&fast, step);
                }
            }
        }
    }

    #[test]
    fn scrolling_ascii_matches_scalar_through_eviction_and_pending_frames() {
        let corpus = [
            "start\r\nshort\r\n0123456789abcdefghijklmnop\r\nwith space ",
            "\x1b[38;2;17;33;250mred\r\ncolored\r\nnext", "\u{301}\x1b[2b",
            "\x1b[48;2;1;2;3mRGB background\r\nmore\x1b[0m\r\nplain",
            "\r\n\r\n\x1b[?2026hframe\r\nqueued", "\r\nend\x1b[?2026l",
            "\r\nlast\r\nmore\r\nend\r\n",
        ];
        for history in [0, 1, 6, 100] {
            for chunk in [1, 3, 19, 128] {
                assert_corpus_matches_scalar(32, 2, history, true, &corpus, chunk);
            }
        }
    }

    #[test]
    fn ascii_runs_match_scalar_state_and_events_through_modes_and_chunk_boundaries() {
        let inputs = [
            "abcdefghijklmnop ABC 0123456789!~", "\r\nnext line ", "\x1b[2;1Hoverwrite cells",
            "\x1b[1;3;4:3;38;2;17;82;201mstyled text\x1b[0m", "\x1b[?7lright margin writes",
            "\x1b[?7hwrap enabled again", "\x1b[4hinserting text\x1b[4l", "\x1b[2;3r\x1b[3;1Hbottom\n",
            "\x1b[r\x1b[H", "\x1b(0lqqqk\x1b(Bplain", "\x1b)0\x0eqqqx\x0fASCII",
            "\x1b*0\x1bNqsingle shift", "\x1b[?1049halt screen\x1b[?1049lback",
            "\x1b]8;;https://example.test\x1b\\linked text\x1b]8;;\x1b\\unlinked text",
            "中👩\u{200d}💻e\u{301}ASCII", "\u{600}abc1\u{fe0f}\u{20e3}xyz", "\x1b[1;1H中中\x1b[1;2Hwide repair",
            "\x1b[?2026hsynchronized text\x1b[6n", "pending text\x1b[?2026l", "\x1b[5brepeat",
            "\x1b[2J\x1b[Hcleared", "\x1b7saved\x1b8restored", "\x07\x1b[6n", "\x1bcreset",
        ];
        for cols in [1, 2, 9, 80] {
            for history in [0, 10] {
                for graphemes in [false, true] {
                    let mut fast = Terminal::new(cols, 3, history).unwrap();
                    let mut scalar = Terminal::new(cols, 3, history).unwrap();
                    fast.enable_grapheme_support(graphemes);
                    scalar.enable_grapheme_support(graphemes);
                    let mut rng = 42u64;
                    for step in 0..400 {
                        rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
                        let text = inputs[(rng >> 32) as usize % inputs.len()].as_bytes();
                        // Includes splits inside UTF-8 and escapes, as well as whole long runs.
                        let chunk_size = [1, 3, 7, text.len()][step % 4];
                        for chunk in text.chunks(chunk_size) {
                            let now = step as u64;
                            let mut events = Vec::new();
                            fast.feed(chunk, now, |event| events.push(event));
                            assert_eq!(events, feed_scalar(&mut scalar, chunk, now));
                            assert_eq!(state(&fast), state(&scalar), "cols={cols}, history={history}, graphemes={graphemes}, step={step}");
                        }
                    }
                }
            }
        }
    }

    /// Replay `corpus` into both terminals in chunks of `chunk` bytes, comparing events
    /// and complete state after every chunk.
    fn assert_corpus_matches_scalar(
        cols: usize,
        rows: usize,
        history: usize,
        graphemes: bool,
        corpus: &[&str],
        chunk: usize,
    ) {
        let mut fast = Terminal::new(cols, rows, history).unwrap();
        let mut scalar = Terminal::new(cols, rows, history).unwrap();
        fast.enable_grapheme_support(graphemes);
        scalar.enable_grapheme_support(graphemes);
        for (index, text) in corpus.iter().enumerate() {
            let now = index as u64;
            for part in text.as_bytes().chunks(chunk.max(1)) {
                assert_eq!(
                    feed_at(&mut fast, part, now),
                    feed_scalar(&mut scalar, part, now),
                    "cols={cols} rows={rows} history={history} graphemes={graphemes} chunk={chunk} text={text:?}"
                );
                assert_eq!(
                    state(&fast),
                    state(&scalar),
                    "cols={cols} rows={rows} history={history} graphemes={graphemes} chunk={chunk} text={text:?}"
                );
            }
        }
    }

    #[test]
    fn reused_side_records_carry_nothing_from_their_last_cell() {
        // Marked, linked and wide clusters scroll off and are blanked, so their records
        // are reused by the clusters written next, which must hold only their own marks.
        let mut term = Terminal::new(12, 2, 0).unwrap();
        term.enable_grapheme_support(true);
        let old = "\x1b]8;;https://example.invalid\x1b\\e\u{301}\u{302}\u{303}o\u{308}\x1b]8;;\x1b\\👩🏽\u{200d}💻🇯🇵\r\n";
        for _ in 0..4 {
            feed(&mut term, old.as_bytes());
        }
        assert!(term.main.pool.len() > 0, "blanking kept the records");
        feed(&mut term, "a\u{300}b\u{301}\u{302}🏳\u{fe0f}\r\n".as_bytes());
        let row = &term.screen().rows[0];
        assert_eq!(row.cells[0].text(), "a\u{300}");
        assert_eq!(row.cells[1].text(), "b\u{301}\u{302}");
        assert_eq!(row.cells[2].text(), "🏳\u{fe0f}");
        assert!(row.cells.iter().all(|cell| cell.link().is_none()));
        let mut reference = Terminal::new(12, 2, 0).unwrap();
        reference.enable_grapheme_support(true);
        feed(&mut reference, "\r\na\u{300}b\u{301}\u{302}🏳\u{fe0f}\r\n".as_bytes());
        let expected = &reference.screen().rows[0];
        for (cell, want) in row.cells.iter().zip(&expected.cells) {
            assert_eq!(format!("{cell:?}"), format!("{want:?}"));
        }
        for row in &term.screen().rows {
            row.assert_charge_matches_recount("after reuse");
        }
    }

    #[test]
    fn rewritten_rows_match_scalar_writes() {
        // The same rows rewritten in place, earning the single-column certificate,
        // then edited by every other kind of write before the next rewrite: wide
        // glyphs inside and past the certified columns, marks, inserts, deletes,
        // erases, wrapped first characters and partial rewrites that start past it.
        let corpus = [
            "\x1b[Habcdefghijkl\r\nmnopqrstuvwx",
            "\x1b[Habcdefghijkl\r\nmnopqrstuvwx",
            "\x1b[Habcdefghijkl\x1b[1;4H中\x1b[Habcdefghijkl",
            "\x1b[Habcdefghijkl\x1b[1;11H中\x1b[Habcdefghijkl",
            "\x1b[Habcdef\x1b[1;3He\u{301}\x1b[Habcdefghijkl",
            "\x1b[Habcdefghijkl\x1b[1;2H\x1b[2@中\x1b[Habcdefghijkl",
            "\x1b[Habcdefghijkl\x1b[1;2H\x1b[3P\x1b[Habcdefghijkl",
            "\x1b[Habcdefghijkl\x1b[1;5H\x1b[K\x1b[Habcdefghijkl",
            "\x1b[Habcdefghijkl\x1b[1;8Hxyz\x1b[1;4H中中\x1b[1;7Habcdefgh",
            "\x1b[1;9Habcd\x1b[Habcdefghijkl中\x1b[Habcdefghijkl",
            "\x1b[2;1Habcdefghijklmnopqrstuvwxyz\x1b[2;1Habcdefghijklmnop",
            "\x1b[Habcdefghijkl\x1b[1;1H\x1b[2J\x1b[Habcdefghijkl",
        ];
        for cols in [8usize, 12, 20] {
            for chunk in [1usize, 5, 256] {
                assert_corpus_matches_scalar(cols, 4, 4, true, &corpus, chunk);
            }
        }
        // A resize moves cells between rows without advancing their generations: rows
        // that earned the certificate receive wide glyphs from wrapped lines above.
        for (before, after) in [(12usize, 6usize), (6, 12), (12, 8), (8, 12)] {
            for setup in ["中中中中中中中中中中中中", "ab中cd中ef中gh中ij中kl中mn中", "abcdefgh中中中中中中中中"] {
                let mut fast = Terminal::new(before, 4, 0).unwrap();
                let mut scalar = Terminal::new(before, 4, 0).unwrap();
                for term in [&mut fast, &mut scalar] {
                    term.enable_grapheme_support(true);
                }
                let mut steps: Vec<Vec<u8>> = Vec::new();
                for row in 1..=4 {
                    for _ in 0..3 {
                        steps.push(format!("\x1b[{row};1Habcdefghijkl").into_bytes());
                    }
                }
                steps.push(format!("\x1b[H{setup}").into_bytes());
                for step in &steps {
                    feed(&mut fast, step);
                    feed_scalar(&mut scalar, step, 0);
                }
                fast.resize(after, 4, |_| {}).unwrap();
                scalar.resize(after, 4, |_| {}).unwrap();
                for row in 1..=4 {
                    let rewrite = format!("\x1b[{row};1Hxyzxyzxyzxyz\x1b[{row};1Hxyzxyzxyzxyz").into_bytes();
                    feed(&mut fast, &rewrite);
                    feed_scalar(&mut scalar, &rewrite, 0);
                }
                assert_eq!(state(&fast), state(&scalar), "{before} {after} {setup}");
            }
        }
    }

    #[test]
    fn marked_wide_cell_at_the_margin_keeps_its_charge_during_a_deferred_refill() {
        for count in [1, crate::cell::MAX_COMBINING + 1] {
            let mut fast = Terminal::new(2, 2, 0).unwrap();
            let mut scalar = Terminal::new(2, 2, 0).unwrap();
            let text = format!("語{}", "\u{301}".repeat(count));
            feed(&mut fast, b"ab\r\ncd\r");
            fast.linefeed_deferring(&mut |_| {});
            assert!(fast.blank_pending);
            let template = fast.style_template();
            assert_eq!(fast.write_run(&text, false, &template).bytes, text.len());
            assert!(!fast.blank_pending);
            assert!(fast.screen().cursor.pending_wrap);
            feed_scalar(&mut scalar, format!("ab\r\ncd\r\n{text}").as_bytes(), 0);
            assert_eq!(state(&fast), state(&scalar));
            assert_charges_exact(&fast, "wide mark after a deferred refill");
            let row = &fast.screen().rows[1];
            assert_eq!(row.cells[0].combining().len(), count.min(crate::cell::MAX_COMBINING));
            assert!(row.cells[0].side_bytes() > 0);
            assert_eq!(row.bytes_for_test(), scalar.screen().rows[1].recount_for_test());
        }
    }

    #[test]
    fn mixed_blank_runs_preserve_marks_and_pack_the_ascii_tail() {
        let mut term = Terminal::new(98, 2, 0).unwrap();
        let template = term.style_template();
        let text = format!("界\u{301}{}", "a".repeat(91));
        let written = term.write_run(&text, false, &template);
        assert_eq!(written.bytes, text.len(), "pack the ASCII suffix in the same write");
        assert_eq!(term.screen().rows[0].blank_from(), 93);
        assert_eq!(term.screen().rows[0].cells[0].combining(), &['\u{301}']);
        assert!(term.screen().rows[0].cells[2..93].iter().all(|cell| *cell == Cell::plain('a')));
        assert_eq!(term.cursor().col, 93);
        let mut split = Terminal::new(98, 2, 0).unwrap();
        let (lead, tail) = text.split_at("界\u{301}".len());
        assert_eq!(split.write_run(lead, false, &template).bytes, lead.len());
        assert_eq!(split.screen().rows[0].blank_from(), 2);
        assert_eq!(split.write_run(tail, true, &template).bytes, tail.len());
        assert_eq!(state(&term), state(&split));
        feed(&mut term, "\u{308}".as_bytes());
        assert_eq!(term.screen().rows[0].blank_from(), 93, "a split mark only touches its lead cell");
        assert_eq!(term.screen().rows[0].cells[92].combining(), &['\u{308}']);

        let excess = format!("語{}다\u{302}\x1b[3b\x1b[6n\r\n", "\u{301}".repeat(crate::cell::MAX_COMBINING + 2));
        let corpus = [
            "stale text 界𠮷\r\nold 文字\r\n", &text, "\r\n", &excess,
            "漢\u{301}한字🇯🇵\u{fe0f}e\u{308}\x1b[6n\r\n",
            "\u{301}あい\u{301}.\x1b[2b\r\n", "\x1b[?7lカナ\u{3099}字\u{301}\x1b[?7h\r\n",
            "\x1b[48;2;4;8;16m\x1b[2J\x1b[H語\u{301}\r\n続き\r\n\x1b[0m",
            "\x1b]8;;https://example.test\x1b\\字\u{300}\x1b]8;;\x1b\\\r\n",
            "\x1b[?2026h変化\u{301}\r\nあ👩🏽‍💻\x1b[?2026l\x1b[6n",
            "\x1b[?1049h全角\u{301}\x1b[?1049l\r\n\r\n\r\n",
        ];
        for cols in [1, 2, 7, 98] {
            for history in [0, 3] {
                for chunk in [3, 8192] {
                    assert_corpus_matches_scalar(cols, 2, history, false, &corpus, chunk);
                }
            }
        }
    }

    #[test]
    fn text_runs_match_scalar_writes_across_unicode_shapes_and_narrow_grids() {
        // Ordinary text, wide glyphs, combining marks, ZWJ sequences, regional
        // indicators, escape-driven edits, insert mode and wrapping in narrow grids.
        let corpus = [
            "ordinary ascii text 0123456789 !~",
            "中文 日本語 한국어 e\u{301} 😀 👩🏽‍💻 🇯🇵 🇺🇸 text",
            "\u{600}abc1\u{fe0f}\u{20e3}xyz ❤\u{fe0f} 🏳️‍🌈",
            // Marks past the combining bound, in one run and after a full cell.
            "e\u{301}\u{302}\u{303}\u{304}\u{305}\u{306}\u{307}\u{308}\u{309}\u{30a}\u{30b}\u{30c}\u{30d}\u{30e}\u{30f}\u{310}\u{311}\u{312} x",
            "☺\u{fe0f}\u{20e3}\u{20e3} 👩\u{200d}👩\u{200d}👧\u{200d}👦 ok",
            // Simple non-ASCII text after a simple character, over narrow cells, wide
            // leads and spacers.
            "\x1b[1;1Hab中中cd\x1b[1;1Hé中éé\x1b[1;1Habc中\x1b[1;2Héééé",
            "\x1b[2;1H中中中中\x1b[2;2Héé中\x1b[2;1Hé中中é",
            "\x1b[38;2;80;180;240mtruecolor run\x1b[0m plain",
            "\x1b[4:3;58;5;9munderlined\x1b[59m\x1b[24m",
            "\x1b[4hinsert\x1b[4l\x1b[2@\x1b[2P\x1b[2X",
            "\x1b[1;3H中中\x1b[1;2Hwide repair\x1b[1;1H中",
            "\x1b[?7lnarrow margins\x1b[?7h",
            "\x1b[?1049halt screen 中\r\nsecond\x1b[?1049lback",
            "\x1b]8;;https://example.test\x1b\\linked\x1b]8;;\x1b\\ plain",
            "\x1b[3;1H\x1b[2K\x1b[1K\x1b[2J\x1b[3J",
            "\x1b[2;3r\x1b[3;1Hscrolled\n\x1b[r\x1b[H",
            "\x1b[5brepeat me\x1b[2b",
            "\x1b[?2026hsynchronized 中 text\x1b[?2026l",
            "malformed \u{fffd} replacement",
        ];
        for cols in [1usize, 2, 3, 5, 8, 17, 80] {
            for graphemes in [false, true] {
                for chunk in [1usize, 3, 7, 64] {
                    assert_corpus_matches_scalar(cols, 4, 20, graphemes, &corpus, chunk);
                }
            }
        }
    }

    #[test]
    fn random_byte_streams_never_diverge_from_the_scalar_path() {
        // Arbitrary bytes: invalid UTF-8, truncated sequences, escapes that never
        // terminate, and long ordinary runs, in random chunk sizes.
        let mut rng = 0x5eed_1234_9abc_def0u64;
        for round in 0..24 {
            let mut bytes = Vec::new();
            for _ in 0..400 {
                rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let pick = (rng >> 33) as usize;
                bytes.push(match pick % 16 {
                    0..=5 => b"aZ 09!~"[pick % 7],
                    6 => 0x1b,
                    7 => b"[28;5;12HmDdJKP@Xrhl"[(pick >> 8) % 18],
                    8 => 0x0a,
                    9 => 0x0d,
                    10 => 0x09,
                    11 => "\u{4e2d}".as_bytes()[0],
                    12 => 0xc3,
                    13 => 0xff,
                    14 => "\u{301}".as_bytes()[pick % 2],
                    _ => "\u{200d}".as_bytes()[(pick >> 4) % 3],
                });
            }
            let text = String::from_utf8_lossy(&bytes).into_owned();
            let sanitized = text.as_bytes().iter().map(|&byte| byte as char).collect::<String>();
            let mut fast = Terminal::new(11, 3, 6).unwrap();
            let mut scalar = Terminal::new(11, 3, 6).unwrap();
            fast.enable_grapheme_support(round % 2 == 0);
            scalar.enable_grapheme_support(round % 2 == 0);
            let mut index = 0;
            while index < bytes.len() {
                rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
                let size = 1 + ((rng >> 40) as usize % 9);
                let end = (index + size).min(bytes.len());
                let part = &bytes[index..end];
                assert_eq!(feed_at(&mut fast, part, index as u64), feed_scalar(&mut scalar, part, index as u64));
                assert_eq!(state(&fast), state(&scalar), "round {round} offset {index}");
                index = end;
            }
            let _ = sanitized;
        }
    }

    #[test]
    fn run_writes_match_scalar_generations_and_history_bytes() {
        // History accounting and the generation counter must agree cell for cell, not
        // just in the visible text.
        let corpus = [
            "row one of plain text \r\n",
            "中中中中 with wide glyphs\r\n",
            "combining e\u{301}a\u{302} marks\r\n",
            "\x1b]8;;https://a.test\x1b\\linked row\x1b]8;;\x1b\\\r\n",
            "\x1b[38;2;1;2;3mtruecolor row\x1b[0m\r\n",
            "plain row that scrolls into history\r\n",
            "another scrolling row \r\n",
        ];
        for graphemes in [false, true] {
            let mut fast = Terminal::new(12, 2, 100).unwrap();
            let mut scalar = Terminal::new(12, 2, 100).unwrap();
            fast.enable_grapheme_support(graphemes);
            scalar.enable_grapheme_support(graphemes);
            for (index, text) in corpus.iter().enumerate() {
                let now = index as u64;
                for part in text.as_bytes().chunks(5) {
                    assert_eq!(feed_at(&mut fast, part, now), feed_scalar(&mut scalar, part, now));
                    assert_eq!(
                        fast.screen().history_bytes_for_test(),
                        scalar.screen().history_bytes_for_test(),
                        "history bytes differ at {text:?}"
                    );
                    for row in fast.screen().rows.iter().zip(scalar.screen().rows.iter()) {
                        assert_eq!(row.0.generation, row.1.generation, "generation differs at {text:?}");
                        assert_eq!(row.0.cells, row.1.cells, "cells differ at {text:?}");
                    }
                    for row in fast.screen().history.iter().zip(scalar.screen().history.iter()) {
                        assert_eq!(row.0.generation, row.1.generation, "history generation differs");
                        assert_eq!(row.0.cells, row.1.cells, "history cells differ");
                    }
                }
            }
            assert!(!fast.screen().history.is_empty(), "the corpus must scroll into history");
        }
    }

    #[test]
    fn resize_and_reflow_after_run_writes_match_the_scalar_path() {
        let corpus = [
            "abcdefghijklmnopqrstuvwxyz0123456789",
            "中文字元 and ascii mixed text that wraps",
            "👩🏽‍💻 emoji 🇯🇵 flags e\u{301} combining",
        ];
        for text in corpus {
            for (cols, rows) in [(7usize, 4usize), (4, 3), (13, 5), (2, 6)] {
                let mut fast = Terminal::new(19, 3, 50).unwrap();
                let mut scalar = Terminal::new(19, 3, 50).unwrap();
                fast.enable_grapheme_support(true);
                scalar.enable_grapheme_support(true);
                for part in text.as_bytes().chunks(6) {
                    assert_eq!(feed_at(&mut fast, part, 0), feed_scalar(&mut scalar, part, 0));
                }
                let mut actual = Vec::new();
                let mut expected = Vec::new();
                fast.resize(cols, rows, |event| actual.push(event)).unwrap();
                scalar.resize(cols, rows, |event| expected.push(event)).unwrap();
                assert_eq!(actual, expected, "{text:?} resized to {cols}x{rows}");
                assert_eq!(state(&fast), state(&scalar), "{text:?} resized to {cols}x{rows}");
                for part in text.as_bytes().chunks(9) {
                    assert_eq!(feed_at(&mut fast, part, 1), feed_scalar(&mut scalar, part, 1));
                    assert_eq!(state(&fast), state(&scalar));
                }
            }
        }
    }

    #[test]
    fn soft_reset_replaces_saved_cursor_position_and_attributes_with_defaults() {
        for alternate in [false, true] {
            let mut term = Terminal::new(8, 3, 10).unwrap();
            if alternate { feed(&mut term, b"\x1b[?1049h"); }
            feed(&mut term, b"kept\x1b[2;5H\x1b[31m\x1b(0\x1b7");
            feed(&mut term, b"\x1b[!p");
            assert_eq!(term.cursor(), Position { row: 1, col: 4 });
            feed(&mut term, b"\x1b8q");
            assert_eq!(term.cursor(), Position { row: 0, col: 1 });
            assert_eq!(term.screen().rows[0].text(), "qept    ");
            assert_eq!(term.screen().rows[0].cells[0].style(), Style::default());
        }
    }

    #[test]
    fn soft_reset_restores_a_hidden_cursor_without_erasing_or_moving_it() {
        for alternate in [false, true] {
            let mut term = Terminal::new(8, 3, 10).unwrap();
            if alternate { feed(&mut term, b"\x1b[?1049h"); }
            feed(&mut term, b"kept\x1b[2;3H\x1b[?25l");
            assert!(!term.modes.cursor_visible);
            feed(&mut term, b"\x1b[!p");
            assert!(term.modes.cursor_visible);
            assert_eq!(term.cursor(), Position { row: 1, col: 2 });
            assert_eq!(term.screen().rows[0].text(), "kept    ");
        }
    }

    #[test]
    fn soft_reset_restores_character_sets_and_cancels_a_single_shift() {
        for setup in ["\x1b(0", "\x1b)0\x0e", "\x1b*0\x1bN", "\x1b+0\x1bO"] {
            let mut term = Terminal::new(8, 2, 0).unwrap();
            feed(&mut term, setup.as_bytes());
            feed(&mut term, b"\x1b[!pqq");
            assert_eq!(term.screen().rows[0].text(), "qq      ", "setup {setup:?}");
            assert_eq!(term.charset, 0);
            assert_eq!(term.charsets, [false; 4]);
            assert_eq!(term.single_shift, None);
        }
    }

    #[test]
    fn private_cursor_reports_use_the_same_origin_as_standard_reports() {
        for alternate in [false, true] {
            let mut term = Terminal::new(8, 6, 0).unwrap();
            if alternate { feed(&mut term, b"\x1b[?1049h"); }
            feed(&mut term, b"\x1b[3;6r\x1b[?6h\x1b[2;4H");
            assert_eq!(term.cursor(), Position { row: 3, col: 3 });
            assert_eq!(feed(&mut term, b"\x1b[6n\x1b[?6n"), vec![
                Event::Reply(b"\x1b[2;4R".to_vec()), Event::Reply(b"\x1b[?2;4R".to_vec()),
            ]);
            feed(&mut term, b"\x1b[?6l\x1b[4;4H");
            assert_eq!(feed(&mut term, b"\x1b[6n\x1b[?6n"), vec![
                Event::Reply(b"\x1b[4;4R".to_vec()), Event::Reply(b"\x1b[?4;4R".to_vec()),
            ]);
        }
    }

    #[test]
    fn wide_overwrites_repair_neighbours_outside_the_span_and_keep_generations() {
        for (seed, col, expected) in [
            ("中中", 0, [('界', 2), (' ', 0), ('中', 2), (' ', 0)]),
            ("中中", 1, [(' ', 1), ('界', 2), (' ', 0), (' ', 1)]),
            ("中中", 2, [('中', 2), (' ', 0), ('界', 2), (' ', 0)]),
            ("a中b", 0, [('界', 2), (' ', 0), (' ', 1), ('b', 1)]),
            ("abcd", 1, [('a', 1), ('界', 2), (' ', 0), ('d', 1)]),
        ] {
            let mut term = Terminal::new(4, 1, 0).unwrap();
            feed(&mut term, seed.as_bytes());
            feed(&mut term, format!("\x1b[1;{}H", col + 1).as_bytes());
            let generation = term.screen().rows[0].generation;
            feed(&mut term, "界".as_bytes());
            let row = &term.screen().rows[0];
            assert_eq!(row.generation, generation + 2);
            assert_eq!(row.cells.iter().map(|c| (c.ch, c.width())).collect::<Vec<_>>(), expected);
        }
    }

    #[test]
    fn delete_chars_splitting_a_wide_pair_blanks_both_halves() {
        // DCH 2 from column 1 deletes 界's spacer and 中's lead. `rotate_left` then parks 中's spacer
        // next to 界, and the width-adjacency repair cannot tell a foreign spacer from the glyph's own,
        // so 界 would survive carrying another glyph's presentation on its second column. A wide glyph
        // split by an edit is blanked, exactly as one split by an overwrite is.
        let mut term = Terminal::new(4, 1, 0).unwrap();
        feed(&mut term, "\u{1b}[41m界\u{1b}[44m中".as_bytes());
        assert_eq!(term.screen().rows[0].cells.iter().map(|c| (c.ch, c.width())).collect::<Vec<_>>(),
                   [('界', 2), (' ', 0), ('中', 2), (' ', 0)]);
        feed(&mut term, b"\x1b[1;2H\x1b[2P");
        assert_eq!(term.screen().rows[0].cells.iter().map(|c| (c.ch, c.width())).collect::<Vec<_>>(),
                   [(' ', 1), (' ', 1), (' ', 1), (' ', 1)],
                   "both split glyphs are blanked and no lead keeps a foreign spacer");
    }

    #[test]
    fn delete_chars_ending_on_a_wide_lead_blanks_its_surviving_spacer() {
        // DCH 2 from column 0 deletes 界 entirely and 中's lead, leaving 中's spacer to shift into
        // column 0. An orphan spacer at column 0 must be blanked rather than adopted by nothing.
        let mut term = Terminal::new(4, 1, 0).unwrap();
        feed(&mut term, "界中".as_bytes());
        feed(&mut term, b"\x1b[1;1H\x1b[3P");
        assert_eq!(term.screen().rows[0].cells.iter().map(|c| (c.ch, c.width())).collect::<Vec<_>>(),
                   [(' ', 1), (' ', 1), (' ', 1), (' ', 1)],
                   "a spacer whose lead was deleted does not survive the shift");
    }

    #[test]
    fn delete_chars_starting_on_a_wide_lead_keeps_the_pair_before_it() {
        // The repair must not over-blank: deleting 中 removes that glyph, while the 界 pair before the
        // cursor keeps its own spacer and presentation.
        let mut term = Terminal::new(4, 1, 0).unwrap();
        feed(&mut term, "界中".as_bytes());
        feed(&mut term, b"\x1b[1;3H\x1b[1P");
        assert_eq!(term.screen().rows[0].cells.iter().map(|c| (c.ch, c.width())).collect::<Vec<_>>(),
                   [('界', 2), (' ', 0), (' ', 1), (' ', 1)],
                   "the untouched pair keeps its own spacer");
    }

    #[test]
    fn writing_into_wrap_padding_keeps_the_character_through_reflow() {
        let mut term = Terminal::new(4, 3, 10).unwrap();
        feed(&mut term, "abc界".as_bytes());
        // 界 does not fit in the fourth column, so it wraps and that column becomes wrap padding.
        assert_eq!(term.screen().rows[0].text(), "abc ");
        assert!(term.screen().rows[0].wrap_padding);
        feed(&mut term, b"\x1b[1;4HX");
        assert_eq!(term.screen().rows[0].text(), "abcX", "the padding column now holds a visible character");
        assert!(!term.screen().rows[0].trailing_padding(), "a written last column is not padding");
        // Move the cursor off the row: reflow widens the span it copies for the cursor's own row, so
        // leaving it parked on the written column would hide a dropped character.
        feed(&mut term, b"\x1b[2;3H");
        term.resize(8, 3, |_| {}).unwrap();
        assert_eq!(term.screen().rows[0].text().trim_end(), "abcX界",
                   "reflow must not drop a character written into the padding column");
    }

    #[test]
    fn selection_includes_a_character_written_into_wrap_padding() {
        let mut term = Terminal::new(4, 3, 10).unwrap();
        feed(&mut term, "abc界".as_bytes());
        feed(&mut term, b"\x1b[1;4HX");
        assert!(!term.screen().rows[0].trailing_padding(), "a written last column is not padding");
        term.screen_mut().select(Position { row: 0, col: 0 }, Position { row: 0, col: 3 });
        assert_eq!(term.screen().selection_text(), "abcX",
                   "the padding column holds a visible character, so copying must include it");
    }

    #[test]
    fn a_wide_wrap_over_existing_text_does_not_hide_that_text() {
        // The cursor can sit on a written last column without a pending wrap, so the column the wrap
        // calls padding may already hold visible text. Selection must not trim it.
        let mut term = Terminal::new(4, 3, 10).unwrap();
        feed(&mut term, b"abcd");
        feed(&mut term, b"\x1b[1;4H");
        feed(&mut term, "界".as_bytes());
        assert_eq!(term.screen().rows[0].text(), "abcd", "the wrapped glyph leaves the row's text intact");
        term.screen_mut().select(Position { row: 0, col: 0 }, Position { row: 0, col: 3 });
        assert_eq!(term.screen().selection_text(), "abcd", "a written last column is content, not padding");
    }

    #[test]
    fn a_non_reflow_resize_does_not_leave_a_real_character_marked_as_padding() {
        let mut term = Terminal::new(4, 3, 10).unwrap();
        feed(&mut term, b"\x1b[?1049h");
        feed(&mut term, "abc界".as_bytes());
        // Narrowing crops the padding column but keeps the flag; the new last column holds a real 'c'.
        term.resize(3, 3, |_| {}).unwrap();
        assert_eq!(term.screen().rows[0].text(), "abc");
        // The stored flag survives the crop; the predicate must not, or the 'c' is trimmed.
        assert!(!term.screen().rows[0].trailing_padding(), "a cropped row's new last column is content");
        term.screen_mut().select(Position { row: 0, col: 0 }, Position { row: 0, col: 2 });
        assert_eq!(term.screen().selection_text(), "abc", "cropping must not mark a real character as padding");
    }

    #[test]
    fn reflow_keeps_active_and_saved_cursors_on_wide_glyph_trailing_cells() {
        for saved in [false, true] {
            let mut term = Terminal::new(4, 4, 10).unwrap();
            feed(&mut term, "ab界\x1b[1;4H語\x1b[1;4H".as_bytes());
            assert_eq!(term.cursor(), Position { row: 0, col: 3 });
            assert!(!term.screen().rows[0].trailing_padding());
            if saved { feed(&mut term, b"\x1b7\x1b[2;1H"); }
            term.resize(8, 4, |_| {}).unwrap();
            if saved { feed(&mut term, b"\x1b8"); }
            assert_eq!(term.cursor(), Position { row: 0, col: 3 });
            feed(&mut term, b"X");
            let cells = &term.screen().rows[0].cells;
            assert_eq!((cells[3].ch, cells[3].width()), ('X', 1));
            assert_eq!((cells[4].ch, cells[4].width()), ('語', 2));
            assert_eq!(cells[5].width(), 0);
        }
    }

    #[test]
    fn reflow_preserves_a_wide_glyph_with_the_cursor_on_its_continuation_row() {
        for saved in [false, true] {
            let mut term = Terminal::new(4, 4, 10).unwrap();
            feed(&mut term, "ab界\x1b[1;4H語\x1b[2;1H\x1b[2K".as_bytes());
            if saved { feed(&mut term, b"\x1b7\x1b[1;1H"); }
            term.resize(8, 4, |_| {}).unwrap();
            if saved { feed(&mut term, b"\x1b8"); }
            assert_eq!(term.cursor(), Position { row: 0, col: 4 });
            feed(&mut term, b"X");
            let cells = &term.screen().rows[0].cells;
            assert_eq!((cells[2].ch, cells[2].width()), ('界', 2));
            assert_eq!(cells[3].width(), 0);
            assert_eq!((cells[4].ch, cells[4].width()), ('X', 1));
        }
    }

    #[test]
    fn reflow_discards_wrap_padding_under_the_active_cursor() {
        let mut term = Terminal::new(4, 2, 10).unwrap();
        feed(&mut term, "abc界\x1b[1;4H".as_bytes());
        term.resize(5, 1, |_| {}).unwrap();
        assert_eq!(term.screen().rows[0].text(), "abc界");
    }

    #[test]
    fn reflow_discards_wrap_padding_with_pending_cursors() {
        for active in [false, true] {
            let mut term = Terminal::new(4, 2, 10).unwrap();
            feed(&mut term, "abcd\x1b7\x1b[1;4H\x1b[K界".as_bytes());
            if active { feed(&mut term, b"\x1b8"); }
            term.resize(5, 2, |_| {}).unwrap();
            assert_eq!(term.screen().rows[0].text().trim_end(), "abc界");
            if !active { feed(&mut term, b"\x1b8"); }
            assert_eq!(term.cursor(), Position { row: 0, col: 3 });
            feed(&mut term, b"X");
            assert_eq!(term.screen().rows[0].text().trim_end(), "abcX");
        }
    }

    #[test]
    fn reflow_discards_a_hard_line_blank_under_the_saved_cursor() {
        let mut term = Terminal::new(5, 2, 10).unwrap();
        feed(&mut term, b"abcd\x1b7\r\nW\x1b[1;1H");
        term.resize(4, 2, |_| {}).unwrap();
        assert_eq!(term.screen().rows[0].text(), "abcd");
        assert_eq!(term.screen().rows[1].text().trim_end(), "W");
        assert!(term.screen().history.is_empty());
    }

    #[test]
    fn insert_mode_grapheme_growth_shifts_following_cells() {
        for (suffix, expected) in [("AB", [('A', 1), ('B', 1)]), ("界", [('界', 2), (' ', 0)])] {
            let mut term = Terminal::new(8, 2, 0).unwrap();
            term.enable_grapheme_support(true);
            feed(&mut term, suffix.as_bytes());
            feed(&mut term, b"\x1b[H\x1b[4h");
            feed(&mut term, "❤".as_bytes());
            feed(&mut term, "\u{fe0f}".as_bytes());
            let cells = &term.screen().rows[0].cells;
            assert_eq!(cells[0].text(), "❤️");
            assert_eq!(cells[0].width(), 2);
            assert_eq!(cells[1].width(), 0);
            assert_eq!([(cells[2].ch, cells[2].width()), (cells[3].ch, cells[3].width())], expected);
            assert_eq!(term.cursor(), Position { row: 0, col: 2 });
        }
    }

    #[test]
    fn insert_mode_grapheme_growth_wraps_without_overwriting_the_next_row() {
        let mut term = Terminal::new(8, 2, 0).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, b"\x1b[2;1HAB\x1b[1;8H\x1b[4h");
        feed(&mut term, "❤".as_bytes());
        feed(&mut term, "\u{fe0f}".as_bytes());
        let screen = term.screen();
        assert!(screen.rows[0].trailing_padding());
        assert_eq!(screen.rows[1].cells[0].text(), "❤️");
        assert_eq!(screen.rows[1].cells[0].width(), 2);
        assert_eq!(screen.rows[1].cells[1].width(), 0);
        assert_eq!(screen.rows[1].cells[2].ch, 'A');
        assert_eq!(screen.rows[1].cells[3].ch, 'B');
        assert_eq!(term.cursor(), Position { row: 1, col: 2 });
    }

    #[test]
    fn a_no_op_resize_keeps_a_pending_grapheme_join() {
        fn widths(term: &Terminal) -> Vec<(char, u8)> {
            term.screen().rows.iter().flat_map(|row| row.cells.iter().map(|c| (c.ch, c.width()))).collect()
        }
        let mut plain = Terminal::new(4, 3, 0).unwrap();
        plain.enable_grapheme_support(true);
        feed(&mut plain, "abc❤".as_bytes());
        feed(&mut plain, "\u{fe0f}".as_bytes());
        assert!(widths(&plain).contains(&('❤', 2)), "the selector widens the heart: {:?}", widths(&plain));
        let mut resized = Terminal::new(4, 3, 0).unwrap();
        resized.enable_grapheme_support(true);
        feed(&mut resized, "abc❤".as_bytes());
        // A window restore or SIGWINCH can report the size already in effect.
        resized.resize(4, 3, |_| {}).unwrap();
        feed(&mut resized, "\u{fe0f}".as_bytes());
        assert_eq!(widths(&resized), widths(&plain),
                   "a same-size resize must not discard the pending grapheme join");
    }

    #[test]
    fn prefix_resets_match_full_resets_through_edits_backgrounds_history_and_resize() {
        fn assert_screen(a: &Screen, b: &Screen) {
            assert_eq!((a.cursor, a.saved_cursor, a.offset, a.selection),
                       (b.cursor, b.saved_cursor, b.offset, b.selection));
            assert_eq!((&a.region, &a.tabs, a.keyboard_flags, &a.keyboard_stack, a.cols),
                       (&b.region, &b.tabs, b.keyboard_flags, &b.keyboard_stack, b.cols));
            assert_eq!((a.rows.len(), a.history.len()), (b.rows.len(), b.history.len()));
            for (a, b) in a.rows.iter().chain(&a.history).zip(b.rows.iter().chain(&b.history)) {
                assert_eq!((a.id, &a.cells, a.wrapped, a.wrap_padding, a.generation),
                           (b.id, &b.cells, b.wrapped, b.wrap_padding, b.generation));
            }
            // Side records are shared by identity, so identical visible rows can hold a
            // different number of distinct records depending on how they were written
            // (one batched run versus one write per character). The charge must stay
            // deduplicated and comparable; the exact per-row formula is asserted by
            // `shared_presentation_rows_charge_one_record_not_one_per_cell` and friends.
            for screen in [a, b] {
                for row in screen.rows.iter().chain(&screen.history) {
                    let base = row.cells.capacity() * std::mem::size_of::<Cell>();
                    let naive: usize = row.cells.iter().map(Cell::side_bytes).sum();
                    assert!(row.bytes_for_test() >= base, "base storage is always charged");
                    assert!(
                        row.bytes_for_test() <= base + naive,
                        "a shared record is never charged twice"
                    );
                }
            }
            let (left, right) = (a.history_bytes_for_test(), b.history_bytes_for_test());
            assert!(
                left.abs_diff(right) <= left.max(right) / 2 + 4 * std::mem::size_of::<Cell>(),
                "history charges must stay comparable: {left} vs {right}"
            );
        }
        let inputs = [
            "short\r\n", "          \r\n", "\x1b[1;8H ", "中中😀e\u{301}",
            "\x1b[48;2;1;2;3m\x1b[2K", "\x1b[49m\x1b[2J", "\x1b[31;4m styled ",
            "\x1b[H\x1b[2@", "\x1b[1;2H\x1b[3P", "\x1b[2;1H\x1b[4X", "\x1b[0K\x1b[1K",
            "\x1b[2;3r\x1b[3;1Hscroll\n\x1b[r", "\x1b[2S\x1b[T", "\x1b[L\x1b[M",
            "\x1b]8;;https://example.test\x1b\\linked\x1b]8;;\x1b\\",
            "\x1b[?1049h alternate 中\x1b[?1049l", "\x1b#8", "\x1bc", "\x1b[6n\x07",
            "\x1b[?2026h中 styled\x1b[48:2::7:8:9m \x1b[?2026l",
        ];
        for history in [0, 1, 10] {
            for graphemes in [false, true] {
                let mut fast = Terminal::new(11, 4, history).unwrap();
                let mut full = Terminal::new(11, 4, history).unwrap();
                fast.enable_grapheme_support(graphemes); full.enable_grapheme_support(graphemes);
                let mut rng = 42u64;
                for step in 0..1000 {
                    rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
                    let bytes = inputs[(rng >> 32) as usize % inputs.len()].as_bytes();
                    for chunk in bytes.chunks([1, 3, bytes.len()][step % 3]) {
                        full.main.force_full_reset_for_test(); full.alternate.force_full_reset_for_test();
                        assert_eq!(feed(&mut fast, chunk), feed(&mut full, chunk));
                        assert_screen(&fast.main, &full.main); assert_screen(&fast.alternate, &full.alternate);
                        assert_eq!(format!("{:?}", fast.modes), format!("{:?}", full.modes));
                    }
                    if step % 17 == 0 {
                        let cols = [1, 2, 7, 20][step / 17 % 4];
                        let rows = [1, 3, 5][step / 17 % 3];
                        full.main.force_full_reset_for_test(); full.alternate.force_full_reset_for_test();
                        let mut actual = Vec::new(); let mut expected = Vec::new();
                        fast.resize(cols, rows, |e| actual.push(e)).unwrap();
                        full.resize(cols, rows, |e| expected.push(e)).unwrap();
                        assert_eq!(actual, expected);
                        assert_screen(&fast.main, &full.main); assert_screen(&fast.alternate, &full.alternate);
                    }
                }
            }
        }
    }

    #[test]
    fn synchronized_text_runs_retain_ascii_certificates() {
        let mut term = Terminal::new(40, 2, 0).unwrap();
        feed(&mut term, b"\x1b[?2026h");
        feed(&mut term, b"plain");
        feed(&mut term, "中".as_bytes());
        feed(&mut term, b"tail");
        assert!(matches!(&term.sync.entries[..], [Deferred::Text(range, false)] if range == &(0..12)));
        assert_eq!(term.sync.bytes, 10 * std::mem::size_of::<Action>(), "the mixed run charges characters, not bytes");

        feed(&mut term, b"\x1b[31m");
        feed(&mut term, b"again");
        assert!(matches!(&term.sync.entries[..], [Deferred::Text(_, false), Deferred::Csi(_), Deferred::Text(range, true)] if range == &(12..17)));
        assert_eq!(term.sync.text, "plain中tailagain");
        feed(&mut term, b"\x1b[?2026l");
        assert!(term.sync.entries.is_empty());
        assert_eq!(term.screen().rows[0].text().trim_end(), "plain中tailagain");
    }

    #[test]
    fn synchronized_ascii_runs_flush_like_scalar_actions_on_end_and_timeout() {
        // Controls clear the grapheme target before a following mark, and CSIs with
        // changing parameter counts pass through recycled records.
        let text = format!("{}\x1b[31mstyled\x1b[0m中\x1b[1;1Hwide overwrite\x1b(0qqq\x1b(Bascii{}\x1b[6n\x07",
                           "ordinary text 0123456789 ".repeat(600),
                           "a\n\u{301}b\x1b[1;2;3mc\x1b[m\x1b[38;5;1;4md\x0b\u{301}\x1b[2;3H");
        for timeout in [false, true] {
            let mut fast = Terminal::new(17, 4, 10).unwrap();
            let mut scalar = Terminal::new(17, 4, 10).unwrap();
            for term in [&mut fast, &mut scalar] {
                term.enable_grapheme_support(true);
                term.feed(b"\x1b[?2026h", 0, |_| panic!("unexpected event"));
                term.feed(text.as_bytes(), 0, |_| panic!("synchronized output escaped"));
                assert!(term.sync_deadline.is_some());
            }
            // Flush the reference strictly through the original scalar apply path.
            scalar.sync_deadline = None; scalar.sync.bytes = 0;
            let mut expected = Vec::new();
            let queued = scalar_queue(&scalar);
            scalar.sync.entries.clear(); scalar.sync.text.clear();
            for action in queued {
                scalar.apply(action, &mut |event| expected.push(event));
            }
            scalar.revision = scalar.revision.wrapping_add(1);
            let mut actual = Vec::new();
            if timeout { assert!(fast.expire_sync(200, |event| actual.push(event))); }
            else { fast.feed(b"\x1b[?2026l", 1, |event| actual.push(event)); }
            assert_eq!(actual, expected);
            assert_eq!(state(&fast), state(&scalar));
        }
    }
    #[test]
    fn entering_the_alternate_screen_restores_default_tab_stops() {
        // Stops cleared or added on the alternate screen do not survive its next clear.
        let defaults = Terminal::new(20, 2, 0).unwrap().alternate.tabs.clone();
        for edit in ["\x1b[3g", "\x1b[1;3H\x1bH", "\x1b[1;9H\x1b[g"] {
            let mut term = Terminal::new(20, 2, 0).unwrap();
            feed(&mut term, format!("\x1b[?1049h{edit}\x1b[?1049l").as_bytes());
            assert_ne!(term.alternate.tabs, defaults, "{edit:?} changed a stop");
            feed(&mut term, b"\x1b[?1049h");
            assert_eq!(term.alternate.tabs, defaults, "{edit:?}");
        }
    }
    #[test]
    fn erasing_rows_that_are_already_blank_keeps_their_generation() {
        // ED and EL over rows that would come out identical leave them untouched, so a
        // snapshot does not resend them; rows with content or wrap state still change.
        // Each case names the rows it erases whole; a partial erase still edits cells.
        let cases: [(&str, &[usize]); 4] = [
            ("\x1b[2J", &[0, 1, 2]),
            ("\x1b[1;1H\x1b[J", &[0, 1, 2]),
            ("\x1b[3;1H\x1b[1J", &[0, 1]),
            ("\x1b[2;1H\x1b[2K", &[1]),
        ];
        for (erase, whole) in cases {
            let mut term = Terminal::new(6, 3, 0).unwrap();
            // Row 0 wraps into row 1 and row 2 holds text, so the first erase changes them.
            feed(&mut term, b"abcdefgh\x1b[3;1Hz");
            let written: Vec<u64> = term.main.rows.iter().map(|row| row.generation).collect();
            feed(&mut term, erase.as_bytes());
            let erased: Vec<u64> = term.main.rows.iter().map(|row| row.generation).collect();
            feed(&mut term, erase.as_bytes());
            let again: Vec<u64> = term.main.rows.iter().map(|row| row.generation).collect();
            for &row in whole {
                assert_ne!(erased[row], written[row], "{erase:?} row {row} had content");
                assert_eq!(again[row], erased[row], "{erase:?} row {row} was already blank");
            }
        }
        // A row of blanks that still carries wrap state is cleared of it. Input cannot
        // produce one today (full-width erases clear the flags), so set it directly.
        let mut term = Terminal::new(4, 2, 0).unwrap();
        term.main.rows[0].wrapped = true;
        let generation = term.main.rows[0].generation;
        feed(&mut term, b"\x1b[2K");
        assert!(!term.main.rows[0].wrapped);
        assert_ne!(term.main.rows[0].generation, generation);
    }
    #[test]
    fn full_erases_after_a_coloured_partial_erase_restore_default_blanks() {
        // The skip for rows already certified blank must not hide a partial erase in
        // another colour, through ED/EL or the alternate screen's clear.
        let mut term = Terminal::new(12, 2, 0).unwrap();
        feed(&mut term, b"\x1b[41m\x1b[1;5H\x1b[K\x1b[0m\x1b[2K");
        let fresh = Terminal::new(12, 2, 0).unwrap();
        assert_eq!(term.main.rows[0].cells, fresh.main.rows[0].cells);
        let mut term = Terminal::new(12, 2, 0).unwrap();
        feed(&mut term, b"\x1b[41m\x1b[1;5H\x1b[K\x1b[0m\x1b[?1049h\x1b[?1049l\x1b[2J");
        assert_eq!(term.main.rows[0].cells, fresh.main.rows[0].cells);
    }
    #[test]
    fn word_prefixes_match_their_one_at_a_time_forms() {
        // Every length up to three words, with the stopping element at every position.
        for length in 0..=24usize {
            for stop in 0..=length {
                let mut bytes = vec![b'a'; length];
                if stop < length { bytes[stop] = 0xe4; }
                assert_eq!(ascii_prefix(&bytes), bytes.iter().take_while(|b| b.is_ascii()).count());
                let mut wide = Terminal::new(2, 1, 0).unwrap();
                feed(&mut wide, "中".as_bytes());
                let mut cells = vec![Cell::default(); length];
                if stop < length { cells[stop] = wide.main.rows[0].cells[(stop % 2).min(1)].clone(); }
                assert_eq!(single_width_prefix(&cells), cells.iter().take_while(|c| c.width() == 1).count(),
                           "length {length} stop {stop}");
            }
        }
    }
    #[test]
    fn ascii_runs_scan_cells_when_the_blank_certificate_is_stale() {
        // A cell change that bypasses the row's write tracking leaves its blank
        // certificate stale. ASCII written over either half of a wide glyph must
        // still repair the other half.
        for (column, text) in [(5, "a"), (6, "a"), (4, "ab"), (6, "abc")] {
            let edit = format!("\x1b[1;{column}H{text}");
            let mut reference = Terminal::new(12, 2, 0).unwrap();
            feed(&mut reference, format!("\x1b[1;5H中{edit}").as_bytes());
            let mut wide = Terminal::new(12, 2, 0).unwrap();
            feed(&mut wide, "\x1b[1;5H中".as_bytes());
            let mut term = Terminal::new(12, 2, 0).unwrap();
            let row = &mut term.main.rows[0];
            row.cells.clone_from(&wide.main.rows[0].cells);
            row.generation = row.generation.wrapping_add(1);
            feed(&mut term, edit.as_bytes());
            assert_eq!(term.main.rows[0].cells, reference.main.rows[0].cells, "{edit:?}");
        }
    }
    #[test]
    fn ascii_runs_overwrite_heap_rows_and_blanks_without_losing_records() {
        // Rows holding links, combining marks and RGB blanks take the destructor path;
        // heap-free rows take plain stores. Both must agree with the scalar path.
        let corpus = [
            "\x1b]8;;https://example.test\x1b\\linked\x1b]8;;\x1b\\\x1b[1;1Hplain over link",
            "e\u{301}e\u{301}\x1b[1;1Hascii over marks\r\n",
            "\x1b[48;2;1;2;3m\x1b[2Kblank rgb\x1b[0m\r\nnext\r\n\x1b[3;1Hover rgb\n\n\n",
            "ordinary text written into recycled rows 0123456789\r\n",
        ];
        for chunk in [1usize, 5, 64] {
            assert_corpus_matches_scalar(9, 3, 0, false, &corpus, chunk);
            assert_corpus_matches_scalar(9, 3, 4, true, &corpus, chunk);
        }
    }
    #[test]
    fn frames_closed_within_a_chunk_match_queued_frames() {
        // Whole chunks apply a closed frame directly; one byte at a time every frame is
        // queued and replayed. Events and the whole state must agree after each chunk.
        let big = "x".repeat(MAX_SYNC_MEMORY / std::mem::size_of::<Action>() + 3);
        let cases = [
            "a\x1b[?2026hb\x1b[6nc\x1b[?2026$pd\x1b[?2026le\x1b[?2026$p".to_string(),
            "\x1b[?2026h\x1b]0;t\x1b[?2026lafter\x1b[?2026l".to_string(),
            "\x1b[?2026h\x1bP1$r\x1b[?2026lafter".to_string(),
            "\x1b[?2026hx\u{9b}?2026ly\x1b[6n".to_string(),
            "\x1b[?2026hx\x1b[?2026:1ly\x1b[?2026lz".to_string(),
            "\x1b[?2026hx\x1b[?2026;25ly\x1b[6n\x1b[?2026lz".to_string(),
            "\x1b[?2026hx\x1b[?2026hy\x1b[?2026l\x1b[?2026hz\x1b[6n".to_string(),
            "e\x1b[?2026h\u{301}\x1b[?2026l\u{301}\x1b[?2026;25hq\x1b[?2026l".to_string(),
            format!("\x1b[?2026h\x1b[31m{big}\x1b[6n\x1b[?2026h{big}\x1b[?2026lend"),
            "\x1b[?2026hopen frame \x1b[6n".to_string(),
        ];
        for case in &cases {
            for split in [None, Some(case.len() / 2)] {
                let mut whole = Terminal::new(9, 3, 4).unwrap();
                let mut bytes = Terminal::new(9, 3, 4).unwrap();
                for term in [&mut whole, &mut bytes] { term.enable_grapheme_support(true); }
                let parts: Vec<&[u8]> = match split {
                    Some(at) => vec![&case.as_bytes()[..at], &case.as_bytes()[at..]],
                    None => vec![case.as_bytes()],
                };
                for part in parts {
                    let expected: Vec<Event> = part.chunks(1).flat_map(|byte| feed_at(&mut bytes, byte, 0)).collect();
                    assert_eq!(feed_at(&mut whole, part, 0), expected, "{case:?}");
                    // Only the live parser state matters; its UTF-8 scratch bytes
                    // depend on how the input was chunked.
                    whole.parser.clear_scratch_for_test();
                    bytes.parser.clear_scratch_for_test();
                    // The revision counts `feed` calls, not content.
                    whole.revision = bytes.revision;
                    assert_eq!(state(&whole), state(&bytes), "{case:?} split {split:?}");
                }
            }
        }
    }
    #[test]
    fn last_sync_end_matches_a_forward_search() {
        // Ends among near misses: other finals, introducers, a cut-off end, `?` at the
        // very start, repeated `?`, with every split of a pseudo-random concatenation.
        let end = b"\x1b[?2026l";
        let fragments: [&[u8]; 9] = [end, b"?", b"\x1b[?2026h", b"x[?2026l", b"\x1b]?2026l",
                                     b"\x1b[??2026l", b"plain text ", b"\x1b[?2026", b"\x1b"];
        let mut seed = 0x9e37_79b9u32;
        for _ in 0..2000 {
            let mut bytes = Vec::new();
            for _ in 0..(seed % 9) {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                bytes.extend_from_slice(fragments[(seed >> 24) as usize % fragments.len()]);
            }
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            for start in 0..=bytes.len() {
                let input = &bytes[start..];
                let expected = (0..input.len()).rfind(|&i| input[i..].starts_with(end));
                assert_eq!(last_sync_end(input), expected.unwrap_or(0));
            }
        }
    }
    #[test]
    fn deferred_text_overflows_at_the_scalar_queue_bound() {
        // A per-character queue flushes on the character that reaches the memory bound.
        // Runs that end just short of, on and just past that character must agree, as
        // must runs behind other queued actions and runs of multi-byte characters.
        let charge = std::mem::size_of::<Action>();
        let room = MAX_SYNC_MEMORY.div_ceil(charge);
        for lead in ["", "\x1b[31m", "\x1b[1;2H\x1b]0;title\x07"] {
            for unit in ["a", "中", "é"] {
                for count in room - 2..=room + 1 {
                    let body = unit.repeat(count);
                    let text = format!("\x1b[?2026h{lead}{body}\x1b[6nafter\x1b[?2026lend");
                    let split = text.find("\x1b[6n").unwrap();
                    for chunk in [split + 1, 4093] {
                        assert_corpus_matches_scalar(9, 3, 4, false, &[&text], chunk);
                    }
                }
            }
        }
    }

    #[test]
    fn grapheme_widening_respects_decawm() {
        // With DECAWM off, widening the last-column cell into a two-column
        // grapheme cluster must not wrap or linefeed (print() already clamps).
        let mut term = Terminal::new(4, 2, 10).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, "\x1b[?7labc\u{2764}\u{fe0f}".as_bytes());
        assert_eq!(term.cursor().row, 0, "no linefeed with DECAWM off");
        assert_eq!(term.screen().history.len(), 0);
        assert!(!term.screen().rows[0].wrapped);
        assert_eq!(term.screen().rows[0].cells[3].ch, '\u{2764}');
        assert!(term.screen().rows[0].cells[3].combining().contains(&'\u{fe0f}'));
        // With DECAWM on (the default) the cluster still wraps to the next row.
        let mut term = Terminal::new(4, 2, 10).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, "abc\u{2764}\u{fe0f}".as_bytes());
        assert_eq!(term.cursor().row, 1, "wrap allowed with DECAWM on");
    }
    #[test]
    fn width_changing_graphemes_keep_a_bounded_modified_prefix() {
        let mut term = Terminal::new(12, 2, 10).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, "abc\u{2764}".as_bytes());
        assert_eq!(term.screen().rows[0].modified_end_for_test(), 4);
        feed(&mut term, "\u{fe0f}".as_bytes());
        assert_eq!(term.screen().rows[0].cells[3].width(), 2);
        assert_eq!(term.screen().rows[0].modified_end_for_test(), 5);
    }
    #[test]
    fn edits_styles_and_queries_survive_all_chunk_boundaries() {
        let stream = "abc中e\u{301}\x1b[2;3H\x1b[38:2::1:2:3;4:3mX\x1b[6n\x1b[?25l\x1b]8;;https://a.test\x1b\\Z".as_bytes();
        let mut whole = Terminal::new(12, 3, 10).unwrap();
        let expected_events = feed(&mut whole, stream);
        for cut in 0..=stream.len() {
            let mut term = Terminal::new(12, 3, 10).unwrap();
            let mut events = feed(&mut term, &stream[..cut]);
            events.extend(feed(&mut term, &stream[cut..]));
            assert_eq!(events, expected_events, "cut {cut}");
            assert_eq!(term.cursor(), whole.cursor());
            assert!(!term.modes.cursor_visible);
            for row in 0..3 {
                assert_eq!(
                    term.screen().rows[row].cells,
                    whole.screen().rows[row].cells
                );
            }
        }
    }
    #[test]
    fn actual_scroll_events_keep_history_and_region_consistent() {
        let mut term = Terminal::new(5, 3, 2).unwrap();
        let events = feed(&mut term, b"a\r\nb\r\nc\r\nd\r\ne\r\nf");
        assert_eq!(term.screen().history.len(), 2);
        assert_eq!(term.screen().line(-2).unwrap().text().trim_end(), "b");
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Scroll { .. }))
                .count(),
            3
        );
        let events = feed(&mut term, b"\x1b[2;3r\x1b[3;1H\n");
        assert!(matches!(
            &events[0],
            Event::Scroll {
                top: 1,
                bottom: 3,
                to_history: false,
                ..
            }
        ));
        assert_eq!(term.screen().history.len(), 2);
        assert_eq!(term.screen().rows[0].text().trim_end(), "d");
    }
    #[test]
    fn alternate_restores_main_cursor_and_separate_keyboard_stack() {
        let mut term = Terminal::new(10, 3, 10).unwrap();
        feed(&mut term, b"main\x1b[>5u\x1b[?1049halt\x1b[>8u");
        assert_eq!(term.keyboard_flags(), 8);
        assert_eq!(term.screen().rows[0].text().trim_end(), "alt");
        feed(&mut term, b"\x1b[?1049l");
        assert_eq!(term.keyboard_flags(), 5);
        assert_eq!(term.cursor().col, 4);
        assert_eq!(term.screen().rows[0].text().trim_end(), "main");
    }
    #[test]
    fn keyboard_pop_count_treats_explicit_zero_as_none() {
        let mut term = Terminal::new(10, 3, 10).unwrap();
        feed(&mut term, b"\x1b[>5u\x1b[>8u");
        assert_eq!(term.keyboard_flags(), 8);
        // An explicit zero pops nothing; an omitted parameter pops one.
        feed(&mut term, b"\x1b[<0u");
        assert_eq!(term.keyboard_flags(), 8);
        feed(&mut term, b"\x1b[<u");
        assert_eq!(term.keyboard_flags(), 5);
        feed(&mut term, b"\x1b[<2u");
        assert_eq!(term.keyboard_flags(), 0);
    }

    #[test]
    fn synchronized_output_flushes_queries_once_on_host_deadline() {
        let mut term = Terminal::new(10, 3, 10).unwrap();
        assert!(feed(&mut term, b"\x1b[?2026hword\x1b[6n").is_empty());
        assert_eq!(term.screen().rows[0].text().trim_end(), "");
        let mut events = Vec::new();
        assert!(term.expire_sync(151, |e| events.push(e)));
        assert_eq!(events, vec![Event::Reply(b"\x1b[1;5R".to_vec())]);
        assert!(!term.expire_sync(999, |_| panic!("duplicate")));
    }
    #[test]
    fn selection_tracks_rows_and_includes_wide_cells_once() {
        let mut term = Terminal::new(10, 2, 10).unwrap();
        feed(&mut term, "ab中e\u{301}\r\nnext".as_bytes());
        term.screen_mut()
            .select(Position { row: 0, col: 3 }, Position { row: 0, col: 4 });
        assert_eq!(term.screen().selection_text(), "中e\u{301}");
        feed(&mut term, b"\r\nlast");
        assert_eq!(term.screen().selection_text(), "中e\u{301}");
        assert!(term.screen().selected(-1, 2));
    }
    #[test]
    fn resize_reflows_wrapped_text_and_keeps_cursor() {
        let mut term = Terminal::new(6, 3, 100).unwrap();
        feed(&mut term, b"abcdefghijkl");
        term.resize(4, 4, |_| {}).unwrap();
        assert_eq!(term.screen().rows[0].text(), "abcd");
        assert_eq!(term.screen().rows[1].text(), "efgh");
        assert_eq!(term.screen().rows[2].text(), "ijkl");
        assert_eq!(term.cursor(), Position { row: 2, col: 3 });
        assert!(term.screen().cursor.pending_wrap);
        feed(&mut term, b"m");
        assert_eq!(term.screen().rows[3].text(), "m   ");
    }
    #[test]
    fn single_shift_uses_g2_or_g3_for_one_character_and_preserves_gl() {
        for (input, expected) in [
            ("\x1b*0\x1bNqq", "─q      "),
            ("\x1b+0\x1bOxx", "│x      "),
            ("\x1b)0\x0e\x1bNqq", "q─      "),
        ] {
            let mut term = Terminal::new(8, 2, 10).unwrap();
            feed(&mut term, input.as_bytes());
            assert_eq!(term.screen().rows[0].text(), expected);
        }
    }

    #[test]
    fn synchronized_mode_lists_hold_output_until_the_reset_mode_is_processed() {
        let mut term = Terminal::new(8, 2, 10).unwrap();
        term.feed(b"\x1b[?25l\x1b[?2026;25habc\x1b[6n", 10, |_| {
            panic!("synchronized reply escaped early")
        });
        assert!(term.sync_deadline().is_some());
        assert!(!term.modes.cursor_visible);
        assert_eq!(term.screen().rows[0].text(), "        ");
        let mut events = Vec::new();
        term.feed(b"\x1b[?2026;25l", 11, |event| events.push(event));
        assert!(term.sync_deadline().is_none());
        assert!(!term.modes.cursor_visible);
        assert_eq!(term.screen().rows[0].text(), "abc     ");
        assert_eq!(events, vec![Event::Reply(b"\x1b[1;4R".to_vec())]);
        assert!(!term.expire_sync(1000, |_| panic!("reply repeated")));
    }

    #[test]
    fn reflow_preserves_cursor_on_the_trailing_half_of_a_wide_cell() {
        for (input, cols, rows, expected) in [
            ("中abc\x1b[1;2H", 10, 3, Position { row: 0, col: 1 }),
            ("ab中xyz\x1b[1;4H", 3, 4, Position { row: 1, col: 1 }),
        ] {
            let mut term = Terminal::new(8, 3, 10).unwrap();
            feed(&mut term, input.as_bytes());
            term.resize(cols, rows, |_| {}).unwrap();
            assert_eq!(term.cursor(), expected, "{input:?}");
            feed(&mut term, b"Z");
            assert_eq!(term.screen().rows[expected.row].cells[expected.col].ch, 'Z');
        }
    }

    #[test]
    fn overwritten_mark_records_are_reused_by_the_next_marks() {
        // Only the batched ASCII store pools: per-character stores in a mixed run measured
        // slower with the extra check than the allocations it saves.
        for (redraw, case) in [("abcd", "ascii run"), ("abcd ef", "ascii run with a tail")] {
            let mut term = Terminal::new(10, 2, 0).unwrap();
            feed(&mut term, "e\u{301}e\u{301}e\u{301}e\u{301}".as_bytes());
            assert_eq!(term.main.pool.len(), 0, "{case}");
            feed(&mut term, format!("\r{redraw}").as_bytes());
            assert_eq!(term.main.pool.len(), 4, "{case}");
            let pooled = term.main.pool.len();
            feed(&mut term, "\re\u{301}a\u{308}".as_bytes());
            assert_eq!(term.main.pool.len(), pooled - 2, "{case}");
            assert_eq!(term.main.rows[0].text().trim_end(), format!("e\u{301}a\u{308}{}", &redraw[2..]), "{case}");
        }
    }

    #[test]
    fn a_reflow_that_skips_evicted_lines_matches_reflowing_every_line() {
        // Everything a resize leaves, except row ids and the spare cells: skipped lines take no
        // new ids, so rows made later number differently. Ids are opaque, and `row_map` checks
        // where each old row went.
        fn retained(term: &Terminal) -> String {
            let screen = &term.main;
            let rows = |rows: &std::collections::VecDeque<crate::screen::Row>| {
                rows.iter().map(|r| format!("{:?}", (&r.cells, r.wrapped, r.wrap_padding, r.generation))).collect::<Vec<_>>()
            };
            format!("{:?}{:?}{:?}", rows(&screen.rows), rows(&screen.history),
                (screen.cursor, screen.saved_cursor, screen.offset, screen.history.len(), term.alternate.state_for_test()))
        }
        let pieces = [
            "word ", "中", "e\u{301}", "\r\n", "\r\n\r\n", "0123456789abcdefghij", "\x1b7", "\x1b[2A", "\x1b[3C",
            "\x1b]8;;https://example.test\x1b\\ln\x1b]8;;\x1b\\", "\x1b[41mbg\x1b[0m", "x", "\x1b[?1049hA\x1b[?1049l",
        ];
        let mut rng = 7u64;
        let mut next = |bound: usize| {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            (rng % bound as u64) as usize
        };
        let mut skipped = 0;
        for round in 0..400 {
            let (cols, rows, history) = ([6, 13, 40][round % 3], [1, 3, 5][round / 3 % 3], [0, 3, 20, 100][round / 9 % 4]);
            let input: String = (0..20 + next(200)).map(|_| pieces[next(pieces.len())]).collect();
            let back = next(history + 2) as i32;
            let [mut term, mut reference] = [(); 2].map(|_| {
                let mut term = Terminal::new(cols, rows, history).unwrap();
                feed(&mut term, input.as_bytes());
                term.screen_mut().scroll_display(back);
                term
            });
            let mut diverged = false;
            for step in 0..3 {
                let (new_cols, new_rows) = ([1, 2, 3, 5, 7, 12, 50][next(7)], [1, 2, 4, 6][next(4)]);
                let mut fast_map = None;
                let mut full_map = None;
                term.resize(new_cols, new_rows, |event| {
                    if let Event::Resize { row_map, history, .. } = event { fast_map = Some((row_map, history)); }
                }).unwrap();
                crate::screen::REFLOW_EVERY_LINE.set(true);
                reference.resize(new_cols, new_rows, |event| {
                    if let Event::Resize { row_map, history, .. } = event { full_map = Some((row_map, history)); }
                }).unwrap();
                crate::screen::REFLOW_EVERY_LINE.set(false);
                let case = format!("round {round} step {step}: {cols}x{rows}+{history} -> {new_cols}x{new_rows} {input:?}");
                assert_eq!(fast_map, full_map, "{case}");
                assert_eq!(retained(&term), retained(&reference), "{case}");
                // Row ids differ from the first skip on, so count each round once.
                if !diverged && term.main.state_for_test() != reference.main.state_for_test() {
                    diverged = true;
                    skipped += 1;
                }
                // Both keep working the same way afterwards.
                feed(&mut term, b"after\r\nmore");
                feed(&mut reference, b"after\r\nmore");
                let text = |term: &Terminal| term.main.history.iter().chain(&term.main.rows).map(|row| row.text()).collect::<Vec<_>>();
                assert_eq!(text(&term), text(&reference), "{case}");
            }
        }
        assert!(skipped > 50, "the cases must skip lines: {skipped}");
        // A saved cursor on a line older than the cursor's keeps its reflowed place.
        for (cols, rows, history, input, new_cols, new_rows, restore, expected) in [
            (6, 4, 0, "ab\x1b7cdef\r\nghijkl\r\nM", 2, 1, "\x1b8X", "X "),
            (3, 5, 0, "abc\r\nabc\r\n\x1b7abc\r\nabc\r\n", 2, 2, "\x1b8X", "X"),
            (10, 10, 0, "\x1b[8;5H\x1b70123456789\r\nabcdefghij\r\n", 2, 3, "\x1b8X", "X"),
            (12, 3, 50, "saved \x1b7here\r\n0123456789ab\r\n0123456789ab\r\nend", 1, 2, "\x1b8X", "X"),
        ] {
            let [mut term, mut reference] = [(); 2].map(|_| {
                let mut term = Terminal::new(cols, rows, history).unwrap();
                feed(&mut term, input.as_bytes());
                term
            });
            term.resize(new_cols, new_rows, |_| {}).unwrap();
            crate::screen::REFLOW_EVERY_LINE.set(true);
            reference.resize(new_cols, new_rows, |_| {}).unwrap();
            crate::screen::REFLOW_EVERY_LINE.set(false);
            assert_eq!(retained(&term), retained(&reference), "{input:?}");
            feed(&mut term, restore.as_bytes());
            feed(&mut reference, restore.as_bytes());
            assert_eq!(retained(&term), retained(&reference), "{input:?}");
            let saved = term.main.rows.iter().find(|row| row.text().contains('X')).map(|row| row.text());
            assert!(saved.as_ref().is_some_and(|row| row.starts_with(expected)), "{input:?}: {saved:?}");
        }
    }

    #[test]
    fn reflow_maps_a_wrapped_source_row_by_its_logical_position() {
        let mut term = Terminal::new(20, 6, 50).unwrap();
        feed(&mut term, b"abcdefghijklmnopqrstabcdefghijklmnopqrst");
        let mut mapped = None;
        term.resize(10, 6, |event| {
            if let Event::Resize { row_map, .. } = event { mapped = Some(row_map); }
        }).unwrap();
        let map = mapped.unwrap();
        assert_eq!(map[1], Some(2), "{map:?}");
    }

    #[test]
    fn resizing_scrolled_history_keeps_the_visible_row() {
        let mut term = Terminal::new(8, 3, 100).unwrap();
        feed(&mut term, b"zero\r\none\r\ntwo\r\nthree\r\nfour\r\nfive");
        term.screen_mut().scroll_display(2);
        assert_eq!(
            term.screen().viewport_line(0).unwrap().text().trim_end(),
            "one"
        );
        for (cols, rows) in [(8, 4), (10, 3), (8, 2)] {
            term.resize(cols, rows, |_| {}).unwrap();
            assert_eq!(
                term.screen().viewport_line(0).unwrap().text().trim_end(),
                "one"
            );
        }
    }

    #[test]
    fn native_selection_preserves_soft_wrap_spaces_and_omits_wide_padding() {
        for (input, end, expected) in [
            ("ab  cd", Position { row: 1, col: 1 }, "ab  cd"),
            ("abc中", Position { row: 1, col: 1 }, "abc中"),
        ] {
            let mut term = Terminal::new(4, 3, 10).unwrap();
            feed(&mut term, input.as_bytes());
            term.screen_mut().select(Position { row: 0, col: 0 }, end);
            assert_eq!(term.screen().selection_text(), expected);
        }
    }

    #[test]
    fn cursor_save_restores_charset_designation_and_locking_selection() {
        for (input, expected) in [
            ("\x1b(0\x1b7\x1b(B\x1b8q", "─       "),
            ("\x1b)0\x0e\x1b7\x0f\x1b8q", "─       "),
            ("\x1b)0\x0e\x1b[?1049h\x0f\x1b[?1049lq", "─       "),
        ] {
            let mut term = Terminal::new(8, 3, 10).unwrap();
            feed(&mut term, input.as_bytes());
            assert_eq!(term.screen().rows[0].text(), expected);
        }
    }

    #[test]
    fn zero_bottom_margin_resets_the_full_screen_region() {
        let mut term = Terminal::new(8, 4, 10).unwrap();
        feed(&mut term, b"\x1b[2;3r\x1b[0;0r");
        assert_eq!(term.screen().region, 0..4);
        feed(&mut term, b"\x1b[2;0r");
        assert_eq!(term.screen().region, 1..4);
        feed(&mut term, b"\x1b[3;3r");
        assert_eq!(term.screen().region, 1..4);
    }

    #[test]
    fn resizing_reflows_the_saved_cursor_and_its_delayed_wrap() {
        let mut term = Terminal::new(4, 3, 10).unwrap();
        feed(&mut term, b"abcd\x1b7");
        term.resize(8, 3, |_| {}).unwrap();
        feed(&mut term, b"\x1b8e");
        assert_eq!(term.screen().rows[0].text(), "abcde   ");
        assert_eq!(term.cursor(), Position { row: 0, col: 5 });
        feed(&mut term, b"fghij\x1b7");
        term.resize(4, 4, |_| {}).unwrap();
        feed(&mut term, b"\x1b8k");
        assert_eq!(term.screen().rows[2].text(), "ijk ");
    }

    #[test]
    fn resizing_reflows_the_top_visible_wrapped_history_row() {
        let mut term = Terminal::new(4, 2, 10).unwrap();
        feed(&mut term, b"abcdefghijklmnop");
        term.screen_mut().scroll_display(1);
        assert_eq!(term.screen().viewport_line(0).unwrap().text(), "efgh");
        term.resize(2, 2, |_| {}).unwrap();
        assert_eq!(term.screen().viewport_line(0).unwrap().text(), "ef");
        term.resize(8, 2, |_| {}).unwrap();
        assert_eq!(term.screen().viewport_line(0).unwrap().text(), "abcdefgh");
    }

    #[test]
    fn cursor_save_restores_character_sets_and_pending_single_shift() {
        let mut term = Terminal::new(8, 2, 10).unwrap();
        feed(&mut term, b"\x1b)0\x0e\x1b*0\x1bN\x1b7\x1b(B\x1b)B\x1b*B\x0fq\x1b8qq");
        assert_eq!(term.screen().rows[0].text(), "──      ");
    }

    #[test]
    fn cursor_save_restores_autowrap_mode() {
        let mut term = Terminal::new(4, 2, 10).unwrap();
        feed(&mut term, b"\x1b7\x1b[?7l\x1b8abcde");
        assert_eq!(term.screen().rows[0].text(), "abcd");
        assert_eq!(term.screen().rows[1].text(), "e   ");
    }

    #[test]
    fn column_margins_keep_side_columns_fixed_during_wrapping_and_scrolling() {
        let mut t = Terminal::new(8, 3, 8).unwrap();
        feed(&mut t, b"AA1111aa\r\nBB2222bb\r\nCC3333cc");
        let ids: Vec<_> = t.screen().rows.iter().map(|row| row.id).collect();
        let events = feed(&mut t, b"\x1b[?69h\x1b[3;6s\x1b[3;3HabcdX");
        assert_eq!(t.screen().rows.iter().map(Row::text).collect::<Vec<_>>(),
                   ["AA2222aa", "BBabcdbb", "CCX   cc"]);
        assert_eq!(t.cursor(), Position { row: 2, col: 3 });
        assert!(t.screen().history.is_empty());
        assert_eq!(t.screen().rows.iter().map(|row| row.id).collect::<Vec<_>>(), ids);
        assert!(!events.iter().any(|e| matches!(e, Event::Scroll { .. })));
        feed(&mut t, b"\x1b[>1e\r\nZ\x1b[1;4H\x1bM");
        assert_eq!(t.screen().rows.iter().map(Row::text).collect::<Vec<_>>(),
                   ["AA    aa", "BBabcdbb", "CCX   cc"]);
        feed(&mut t, b"\x1b[3;7H\n\x1b[1;2H\x1bM");
        assert_eq!(t.screen().rows[1].text(), "BBabcdbb");
        feed(&mut t, b"\x1b[?69l\x1b[3;7H\r\nZ");
        assert_eq!(t.screen().history.len(), 1);
        assert_eq!(t.screen().rows[2].text(), "Z       ");
    }

    #[test]
    fn column_margins_address_relative_to_origin_and_restore_dec_cursor_semantics() {
        let mut t = Terminal::new(20, 8, 0).unwrap();
        feed(&mut t, b"\x1b[2;6r\x1b[?69h\x1b[4;11s\x1b[?6h");
        assert_eq!(t.addressing_area(), (1..6, 3..11));
        assert_eq!(t.cursor(), Position { row: 1, col: 3 });
        feed(&mut t, b"\x1b[3;8H\x1b[9d\x1b[3G");
        assert_eq!(t.cursor(), Position { row: 5, col: 5 });
        let replies: Vec<_> = feed(&mut t, b"\x1b[?69$p\x1bP$qs\x1b\\\x1b[6n")
            .into_iter().filter_map(|e| if let Event::Reply(b) = e { Some(b) } else { None }).flatten().collect();
        assert_eq!(replies, b"\x1b[?69;1$y\x1bP1$r4;11s\x1b\\\x1b[5;3R");
        feed(&mut t, b"\x1b[?6l\x1b[4;9H\x1b[4;4s\x1b[19;2s");
        assert_eq!(t.addressing_area(), (0..8, 0..20));
        assert_eq!(t.cursor(), Position { row: 3, col: 8 });
        for (start, movement, expected) in [
            (4, "\x08", 4), (3, "\x08", 2), (8, "\x1b[55D", 4), (5, "\x1b[55C", 11),
            (19, "\x1b[55D", 4), (1, "\x1b[55C", 11),
            (12, "\x1b[55C", 20), (5, "\x1b[2I", 11), (19, "\r", 1), (3, "\r", 1),
        ] {
            feed(&mut t, format!("\x1b[3;{start}H{movement}").as_bytes());
            assert_eq!(t.cursor().col + 1, expected, "{movement:?} at {start}");
        }
        feed(&mut t, b"\x1b[3;8H\x1b7\x1b[5;9H\x1b[s\x1b8");
        assert_eq!(t.cursor(), Position { row: 2, col: 7 });
        feed(&mut t, b"\x1b[?69l\x1b[s\x1b[5;9H\x1b[u");
        assert_eq!(t.cursor(), Position { row: 2, col: 7 });
        assert_eq!(t.mode(69, false), Some(false));
    }

    #[test]
    fn column_margins_distinguish_origin_and_explicit_return_options() {
        let mut t = Terminal::new(12, 6, 0).unwrap();
        feed(&mut t, b"\x1b[?69h\x1b[4;9s\x1b[2;5r");
        // The options accumulate. Bits 2 and 4 only modify the behavior
        // requested by bit 1 and do not select the left margin alone.
        for (arg, cols) in [
            ("0;2", [1, 1, 1, 1]), ("0;4", [1, 1, 1, 1]),
            ("0", [1, 1, 1, 1]), ("1", [1, 4, 4, 1]), ("2", [1, 4, 1, 1]),
            ("4", [1, 4, 1, 4]), ("0;5", [1, 4, 4, 4]), ("", [1, 1, 1, 1]),
        ] {
            feed(&mut t, format!("\x1b[>{arg}e").as_bytes());
            for ((y, x), expected) in [(3, 2), (3, 6), (3, 11), (6, 6)].into_iter().zip(cols) {
                feed(&mut t, format!("\x1b[{y};{x}H\r").as_bytes());
                assert_eq!(t.cursor().col + 1, expected, "options {arg} at {y};{x}");
            }
        }
        assert_eq!(feed(&mut t, b"\x1b[?e\x1b[>1;4e\x1b[?e"),
                   [Event::Reply(b"\x1b[>0e".to_vec()), Event::Reply(b"\x1b[>0;5e".to_vec())]);
        feed(&mut t, b"\x1b[>0e\x1b[?6h\x1b[2;4H\r");
        assert_eq!(t.cursor(), Position { row: 2, col: 3 });
        feed(&mut t, b"\x1b[?6l\x1b[2;6H\x1b[2E");
        assert_eq!(t.cursor(), Position { row: 3, col: 0 });
    }

    #[test]
    fn no_clear_on_column_change_preserves_cells_without_resizing_the_host() {
        let mut t = Terminal::new(7, 3, 4).unwrap();
        let events = feed(&mut t, b"content\x1b[2;3r\x1b[?69h\x1b[2;4s\x1b[?95h\x1b[?3h");
        assert!(events.is_empty());
        assert_eq!(t.mode(95, false), Some(true));
        assert_eq!((t.cols(), t.rows()), (7, 3));
        assert_eq!(t.columns(), 0..7);
        assert_eq!(t.screen().region, 0..3);
        assert_eq!(t.screen().rows[0].text(), "content");
        assert_eq!(t.cursor(), Position { row: 0, col: 0 });
        feed(&mut t, b"\x1b[?95s\x1b[?95l\x1b[?95r\x1b[?3l");
        assert!(t.screen().history.is_empty());
        assert_eq!(t.screen().rows[0].text(), "content");
        let erase = feed(&mut t, b"\x1b[?95l\x1b[?3h");
        assert!(erase.iter().any(|ev| matches!(ev, Event::ClearVisible { .. })));
        assert_eq!(t.screen().rows[0].used(), 0);
        feed(&mut t, b"\x1b[?95h\x1bc");
        assert_eq!(t.mode(95, false), Some(false));
    }

    #[test]
    fn column_margins_require_level_four_after_explicit_conformance_selection() {
        let mut t = Terminal::new(10, 2, 0).unwrap();
        assert!(feed(&mut t, b"\x1b[62;1\"p\x1b[4$p").is_empty());
        assert_eq!(feed(&mut t, b"\x1b[63;1\"p\x1b[4$p"), [Event::Reply(b"\x1b[4;2$y".to_vec())]);
        feed(&mut t, b"\x1b[?69h\x1b[3;6s\x1b[9G");
        assert_eq!(t.mode(69, false), None);
        assert_eq!(t.cursor().col, 8);
        feed(&mut t, b"\x1b[64;1\"p\x1b[?69h\x1b[3;6s");
        assert_eq!(t.columns(), 2..6);
        assert_eq!(feed(&mut t, b"\x1bP$q\"p\x1b\\"), [Event::Reply(b"\x1bP1$r64;1\"p\x1b\\".to_vec())]);
        feed(&mut t, b"\x1b[?69s\x1b[?69l\x1b[?69r");
        assert_eq!(t.mode(69, false), Some(true));
        assert_eq!(t.columns(), 0..10);
    }

    #[test]
    fn column_margins_keep_right_panel_wraps_and_left_edge_marks_out_of_other_cells() {
        let mut t = Terminal::new(8, 3, 3).unwrap();
        feed(&mut t, "a界12xyz\r\nBB3456bb\r\nCC7890cc\x1b[?69h\x1b[3;6s".as_bytes());
        feed(&mut t, "\x1b[1;3H\u{0301}".as_bytes());
        assert_eq!(t.screen().rows[0].cells[1].combining_len(), 0);
        feed(&mut t, b"\x1b[3;8HAB");
        assert_eq!(t.screen().rows[1].text(), "BB3456bb");
        assert_eq!(t.screen().rows[2].text(), "CCB890cA");
        assert_eq!(t.cursor(), Position { row: 2, col: 3 });
        feed(&mut t, b"\x1b[2;8H\t");
        assert_eq!(t.cursor(), Position { row: 1, col: 5 });
        feed(&mut t, b"\x1b[3;5H\x1bE");
        assert_eq!(t.screen().rows[1].text(), "BBB890bb");
        assert_eq!(t.cursor(), Position { row: 2, col: 0 });
    }

    #[test]
    fn column_margins_keep_line_and_character_edits_inside_the_rectangle() {
        let mut t = Terminal::new(8, 4, 0).unwrap();
        feed(&mut t, b"top\r\nAA1234aa\r\nBB5678bb\r\nbottom\x1b[?69h\x1b[3;6s\x1b[2;3r");
        feed(&mut t, b"\x1b[2;1H\x1b[2L\x1b[3;7H\x1b[2M\x1b[3;2H\x1b[P");
        assert_eq!(t.screen().rows[2].text(), "BB5678bb");
        feed(&mut t, b"\x1b[2;2H\x1bM");
        assert_eq!(t.cursor(), Position { row: 1, col: 1 });
        feed(&mut t, b"\x1b[3;7H\n");
        assert_eq!(t.cursor(), Position { row: 2, col: 6 });
        feed(&mut t, b"\x1b[2;4H\x1b[P\x1b[2@");
        assert_eq!(t.screen().rows[1].text(), "AA1  3aa");
        feed(&mut t, b"\x1b[2;6H\x1b9");
        assert_eq!(t.screen().rows[1].text(), "AA  3 aa");
        assert_eq!(t.screen().rows[2].text(), "BB678 bb");
        feed(&mut t, b"\x1b[2;3H\x1b6\x1b[2;5H\x1b[M");
        assert_eq!(t.cursor(), Position { row: 1, col: 2 });
        assert_eq!(t.screen().rows.iter().map(Row::text).collect::<Vec<_>>(),
                   ["top     ", "AA 678aa", "BB    bb", "bottom  "]);
        feed(&mut t, b"\x1b[L");
        assert_eq!(t.screen().rows[2].text(), "BB 678bb");
    }

    #[test]
    fn column_margins_handle_incremental_grapheme_growth_and_crlf_in_sync_frames() {
        let mut t = Terminal::new(9, 3, 8).unwrap();
        t.enable_grapheme_support(true);
        feed(&mut t, b"L1     1R\r\nL2     2R\r\nL3     3R\x1b[?69h\x1b[3;7s\x1b[>1e\x1b[1;7H");
        for byte in "❤\u{fe0f}".as_bytes() { feed(&mut t, &[*byte]); }
        assert_eq!(t.screen().rows[0].text(), "L1     1R");
        assert!(!t.screen().rows[0].wrap_padding && !t.screen().rows[0].wrapped);
        assert_eq!(t.screen().rows[1].cells[2].ch, '❤');
        assert_eq!(t.screen().rows[1].cells[2].width(), 2);
        assert_eq!(t.cursor(), Position { row: 1, col: 4 });
        feed(&mut t, "\x1b[?2026h\x1b[48;2;10;30;50m界-\r\nABCDE".as_bytes());
        assert_eq!(t.screen().rows[2].text(), "L3     3R");
        feed(&mut t, b"\r\nZ\x1b[?2026l");
        assert_eq!(t.screen().rows[0].cells[2].ch, '❤');
        assert_eq!(t.screen().rows[0].cells[4].ch, '界');
        assert_eq!(t.screen().rows[0].cells[6].ch, '-');
        assert_eq!(t.screen().rows[0].cells[7].ch, '1');
        assert_eq!(t.screen().rows[1].text(), "L2ABCDE2R");
        assert_eq!(t.screen().rows[2].text(), "L3Z    3R");
        assert_eq!(t.screen().rows[2].cells[6].style().bg, Color::rgb(10, 30, 50));
        assert_eq!(t.screen().rows[2].cells[7].style().bg, Color::Background);
        assert_charges_exact(&t, "partial scroll");
        feed(&mut t, b"\x1b[?69l\r\nz\r\nz\r\nz");
        assert_eq!(t.screen().history.len(), 3);
        assert_charges_exact(&t, "history after partial scroll");
    }

    #[test]
    fn wrapped_grapheme_repairs_wide_glyphs_at_its_new_position() {
        for insert in [false, true] {
            let mut t = Terminal::new(9, 2, 0).unwrap();
            t.enable_grapheme_support(true);
            feed(&mut t, "\x1b[2;1HL界語12AB\x1b[?69h\x1b[3;7s\x1b[1;7H".as_bytes());
            if insert { feed(&mut t, b"\x1b[4h"); }
            feed(&mut t, "❤".as_bytes());
            feed(&mut t, "\u{fe0f}".as_bytes());
            let cells = &t.screen().rows[1].cells;
            assert_eq!((cells[0].ch, cells[1].ch, cells[2].ch), ('L', ' ', '❤'));
            assert_eq!((cells[2].width(), cells[3].width()), (2, 0));
            assert_eq!(cells[4].ch, ' ');
            assert_eq!(cells[5].ch, if insert { '語' } else { '1' });
            assert_eq!((cells[7].ch, cells[8].ch), ('A', 'B'));
            assert_charges_exact(&t, "grapheme wrapped into a spacer");
        }
    }

    #[test]
    fn column_margins_cut_wide_pairs_cleanly_and_reset_on_resize_and_soft_reset() {
        for op in ["\x1b[S", "\x1b[T", "\x1b[3;3H\x1b6", "\x1b[2;6H\x1b9",
                   "\x1b[2;4H\x1b[2P", "\x1b[3;3H\x1b[2@", "\x1b[2;5H\x1b[4h語"] {
            let mut t = Terminal::new(8, 3, 3).unwrap();
            feed(&mut t, "l界12界r\r\nl好34好r\r\nl語56語r\x1b[?69h\x1b[3;6s".as_bytes());
            feed(&mut t, op.as_bytes());
            for row in &t.screen().rows {
                assert_eq!((row.cells[0].ch, row.cells[7].ch), ('l', 'r'));
                for (i, cell) in row.cells.iter().enumerate() {
                    assert_eq!(cell.width() == 0, i > 0 && row.cells[i - 1].width() == 2, "{op:?} at {i}");
                }
                assert_ne!(row.cells[7].width(), 2);
            }
            assert_charges_exact(&t, op);
            t.resize(2, 2, |_| {}).unwrap();
            assert_eq!(t.columns(), 0..2);
            feed(&mut t, b"\x1b[?6h\x1b[2;3H\x1b[!p");
            assert_eq!(t.mode(69, false), Some(false));
            feed(&mut t, b"\x1b[?69h\x1bc");
            assert_eq!(t.mode(69, false), Some(false));
        }
    }

    #[test]
    fn column_margins_scroll_both_ways_for_every_vertical_region_and_distance() {
        for top in 0..5 {
            for end in top + 2..=6 {
                for distance in [-65535_i32, -4, -2, -1, 1, 2, 4, 65535] {
                    let mut t = Terminal::new(5, 6, 3).unwrap();
                    feed(&mut t, b"A111a\r\nB222b\r\nC333c\r\nD444d\r\nE555e\r\nF666f");
                    let command = if distance < 0 { 'T' } else { 'S' };
                    feed(&mut t, format!("\x1b[?69h\x1b[2;4s\x1b[{};{end}r\x1b[{}{command}",
                                         top + 1, distance.abs()).as_bytes());
                    for (i, row) in t.screen().rows.iter().enumerate() {
                        let source = i as i32 + if (top..end).contains(&i) { distance } else { 0 };
                        let mid = if (top..end).contains(&i) && !(top..end).contains(&(source as usize)) {
                            ' '
                        } else { char::from(b'1' + source as u8) };
                        assert_eq!(row.text(), format!("{}{mid}{mid}{mid}{}",
                                                       char::from(b'A' + i as u8), char::from(b'a' + i as u8)));
                    }
                    assert!(t.screen().history.is_empty());
                }
            }
        }
    }

    #[test]
    fn field_protection_survives_marks_style_cache_reuse_and_resize() {
        let mut t = Terminal::new(16, 3, 4).unwrap();
        t.enable_grapheme_support(true);
        feed(&mut t, "X\x1b[1\"q界\u{301}B\x1b[mC\x1b[0\"qD\x1b[1\"q \x1b[2\"q".as_bytes());
        let cells = &t.screen().rows[0].cells;
        assert!(cells[1..5].iter().all(|c| c.protection().dec));
        assert_eq!(cells[1].width(), 2);
        assert_eq!(cells[1].style(), cells[0].style());
        assert!(!cells[5].protection().dec);
        assert!(cells[6].protection().dec);
        assert_eq!(t.screen().rows[0].used(), 7);
        t.resize(6, 3, |_| {}).unwrap();
        t.resize(16, 3, |_| {}).unwrap();
        feed(&mut t, b"\x1b[1;3H\x1b[?K");
        assert_eq!(t.screen().rows[0].text(), "X界\u{301}BC           ");
        assert_eq!(t.screen().rows[0].used(), 7);
        assert_charges_exact(&t, "reflowed protected field");
        feed(&mut t, b"\x1b[2K");
        assert_eq!(t.screen().rows[0].used(), 0);
        feed(&mut t, b"unprotected\x1b[?2K");
        assert_eq!(t.screen().rows[0].used(), 0);
    }

    #[test]
    fn protected_rectangles_preserve_visual_attributes_but_drop_links_and_marks() {
        let mut t = Terminal::new(10, 2, 3).unwrap();
        feed(&mut t, "\x1b[1;48;2;4;5;6m\x1b]8;;https://example.org/\x1b\\\x1b[1\"q界\x1b[0\"qe\u{301}好\x1bVZ\x1bW\x1b]8;;\x1b\\\x1b[m".as_bytes());
        feed(&mut t, b"\x1b[1;2;1;4${");
        let cells = &t.screen().rows[0].cells;
        assert_eq!(cells[0].ch, '界');
        assert_eq!(cells[1].width(), 0);
        assert!(cells[0].link().is_some());
        assert_eq!(cells[5].ch, 'Z');
        for cell in &cells[2..5] {
            assert_eq!(cell.ch, ' ');
            assert_eq!(cell.width(), 1);
            assert_eq!(cell.style(), cells[0].style());
            assert!(cell.link().is_none());
            assert_eq!(cell.combining_len(), 0);
        }
        feed(&mut t, b"\x1b[1;1;1;6${");
        assert_eq!(t.screen().rows[0].cells[5].ch, ' ');
        assert_charges_exact(&t, "selective rectangle");
        feed(&mut t, b"\x1b[$z");
        assert_eq!(t.screen().rows[0].used(), 0);
    }

    #[test]
    fn soft_reset_leaves_the_page_intact_but_releases_old_fields_for_erasure() {
        for reset in ["!p", "65;1\"p"] {
            for erase in ["2J", "?2J", "2K", "?2K", "4X", "1;1;1;4${"] {
                let mut t = Terminal::new(4, 2, 3).unwrap();
                feed(&mut t, "old\r\n\x1bV界\x1bW\x1b[1\"qDX\r\n\x1b[H".as_bytes());
                assert_eq!(t.screen().history.len(), 1);
                feed(&mut t, format!("\x1b[{reset}").as_bytes());
                assert_eq!(t.screen().rows[0].text(), "界DX");
                assert_eq!(t.screen().history.len(), 1);
                feed(&mut t, format!("\x1b[{erase}").as_bytes());
                assert_eq!(t.screen().rows[0].text(), "    ", "{reset} {erase}");
                assert_eq!(t.screen().history[0].text(), "old ");
                assert_charges_exact(&t, "fields after reset");
            }
        }
    }

    #[test]
    fn selective_erase_treats_a_split_wide_character_as_a_single_field() {
        for op in ["?K", "?1K", "?J", "?1J", "1;2;1;2${", "1;1;1;1${"] {
            for dec in [false, true] {
                let mut t = Terminal::new(4, 2, 0).unwrap();
                if dec { feed(&mut t, b"\x1b[1\"q"); }
                feed(&mut t, format!("界\x1b[0\"q\x1b[1;2H\x1b[{op}").as_bytes());
                let cells = &t.screen().rows[0].cells;
                let widths = [cells[0].width(), cells[1].width()];
                assert_eq!(widths, if dec { [2, 0] } else { [1, 1] }, "{op}");
                assert_eq!(cells[0].protection(), cells[1].protection());
                assert_eq!(cells[1].protection().dec, dec);
            }
        }
    }

    #[test]
    fn selective_rectangle_breaks_a_wrap_only_when_it_erases_the_line_ending() {
        for (end, expected) in [("d", ""), ("\x1b[1\"qd\x1b[0\"q", "   de")] {
            let mut t = Terminal::new(4, 3, 0).unwrap();
            feed(&mut t, format!("abc{end}e\x1b[1;1;1;4${{").as_bytes());
            assert_eq!(t.screen().rows[0].wrapped, !expected.is_empty());
            t.resize(8, 3, |_| {}).unwrap();
            assert_eq!(t.screen().rows[0].text().trim_end(), expected);
            if expected.is_empty() { assert_eq!(t.screen().rows[1].text().trim_end(), "e"); }
        }
    }

    #[test]
    fn clearing_a_line_or_display_cancels_wrap_even_on_a_protected_cell() {
        for op in ["K", "J", "?K", "?J", "X"] {
            let mut t = Terminal::new(4, 2, 0).unwrap();
            feed(&mut t, format!("abc\x1bVd\x1bW\x1b[{op}").as_bytes());
            assert_eq!(t.screen().rows[0].text(), "abcd");
            feed(&mut t, b"X");
            assert_eq!(t.screen().rows[0].text(), "abcX");
            assert_eq!(t.screen().rows[1].used(), 0);
        }
    }

    #[test]
    fn protected_fills_stay_with_the_active_screen_across_edits_and_resets() {
        let mut t = Terminal::new(8, 2, 2).unwrap();
        feed(&mut t, b"\x1bV\x1b[88;1;1;1;2$x\x1bW\x1b[1\"q\x1b[89;1;3;1;6$x\x1b[0\"q");
        feed(&mut t, b"\x1b[?1049habc");
        let events = feed(&mut t, b"\x1b[2J");
        assert!(events.contains(&Event::ClearVisible { alternate: true, rows: 2 }));
        feed(&mut t, b"\x1b[?1049l\x1b[?2J");
        assert_eq!(t.screen().rows[0].text(), "XXYYYY  ");
        feed(&mut t, b"\x1b[2K");
        assert_eq!(t.screen().rows[0].text(), "XX      ");
        feed(&mut t, b"\x1b[1;1;1;2${");
        assert_eq!(t.screen().rows[0].used(), 0);
        assert_eq!(t.screen().rows[0].cells[0].protection(), Protection::default());
        assert_charges_exact(&t, "filled fields");
    }

    #[test]
    fn protection_modes_do_not_leak_between_cells_or_clear_history() {
        let mut t = Terminal::new(8, 2, 4).unwrap();
        feed(&mut t, b"history\r\nx\r\n\x1bVI\x1bW\x1b[1\"qD\x1b[0\"qT");
        let history = t.screen().history.len();
        for op in [b"\x1b[?3J".as_slice(), b"\x1b[?2;0J", b"\x1b[?2:0K"] {
            assert!(feed(&mut t, op).is_empty());
            assert_eq!(t.screen().rows[1].text(), "IDT     ");
        }
        assert!(feed(&mut t, b"\x1b[?2J").is_empty());
        assert_eq!(t.screen().rows[1].text(), "ID      ");
        assert!(feed(&mut t, b"\x1b[2J").is_empty());
        assert_eq!(t.screen().rows[1].text(), "I       ");
        assert_eq!(t.screen().history.len(), history);
        feed(&mut t, b"\x1b[2;1H_\x1b[2J");
        assert_eq!(t.screen().rows[1].used(), 0);
        assert!(t.screen().history.len() > history);
        feed(&mut t, b"\x1bV\x1b[1\"q\x1bcA\x1b[?2J");
        assert_eq!(t.screen().rows[0].used(), 0);
        assert_eq!(t.erase_protection, Protection::default());
    }

    #[test]
    fn rectangle_copy_overlaps_in_all_directions_without_overwriting_its_source() {
        for top in 1..=3 {
            for left in 1..=4 {
                for dest_y in 1..=4 {
                    for dest_x in 1..=6 {
                        let mut t = Terminal::new(6, 4, 3).unwrap();
                        feed(&mut t, b"ABCDEF\r\nGHIJKL\r\nMNOPQR\r\nSTUVWX");
                        let cells = |term: &Terminal| term.screen().rows.iter()
                            .map(|r| r.cells.iter().map(|c| c.ch).collect::<Vec<_>>()).collect::<Vec<_>>();
                        let original = cells(&t);
                        let mut expected = original.clone();
                        for y in 0..2.min(5 - dest_y) {
                            for x in 0..3.min(7 - dest_x) {
                                expected[dest_y - 1 + y][dest_x - 1 + x] = original[top - 1 + y][left - 1 + x];
                            }
                        }
                        let copy = format!("\x1b[{top};{left};{};{};1;{dest_y};{dest_x};1$v", top + 1, left + 2);
                        feed(&mut t, copy.as_bytes());
                        assert_eq!(cells(&t), expected, "{copy:?}");
                        assert!(t.screen().cursor.pending_wrap);
                        assert!(t.screen().history.is_empty());
                    }
                }
            }
        }
    }

    #[test]
    fn restyling_keeps_links_combining_marks_and_protection_on_both_columns() {
        let mut t = Terminal::new(6, 3, 3).unwrap();
        t.enable_grapheme_support(true);
        feed(&mut t, "\x1b[48;2;3;5;7m\x1b]8;;https://example.org/\x1b\\\x1b[1\"q界\u{301}e\u{301}R\x1b[0\"q\x1b]8;;\x1b\\\x1bV好\x1bW".as_bytes());
        let before = t.screen().rows[0].cells.clone();
        let generation = t.screen().rows[0].generation;
        feed(&mut t, b"\x1b[2*x\x1b[1;2;1;5;1;4$r");
        let row = &t.screen().rows[0];
        assert_eq!(row.text(), "界\u{301}e\u{301}R好");
        assert_ne!(row.generation, generation);
        for (old, cell) in before.iter().zip(&row.cells) {
            assert_eq!(cell.protection(), old.protection());
            assert_eq!(cell.link_id(), old.link_id());
            assert_eq!((cell.width(), cell.written()), (old.width(), old.written()));
            assert_eq!(cell.combining(), old.combining());
            assert_eq!(cell.style(), Style { attrs: cell::BOLD, underline: 1, ..old.style() });
        }
        assert!(t.screen().cursor.pending_wrap);
        feed(&mut t, b"Y");
        assert!(t.screen().rows[0].wrapped);
        assert_eq!(t.screen().rows[1].cells[0].style(), before[0].style());
        assert_eq!(t.screen().rows[1].cells[0].link_id(), 0);
        t.resize(8, 3, |_| {}).unwrap();
        assert_eq!(t.screen().rows[0].text(), "界\u{301}e\u{301}R好Y ");
        feed(&mut t, b"\x1b[?2J");
        assert_eq!(t.screen().rows[0].text(), "界\u{301}e\u{301}R好  ");
        feed(&mut t, b"\x1b[2J");
        assert_eq!(t.screen().rows[0].text(), "    好  ");
        assert_charges_exact(&t, "protected attributes after reflow");
    }

    #[test]
    fn restyling_inline_rgb_promotes_the_row_before_it_reaches_history() {
        let mut t = Terminal::new(5, 2, 3).unwrap();
        feed(&mut t, b"\x1b[38;2;3;5;7mABCDE");
        assert!(t.screen().rows[0].heap_free());
        feed(&mut t, b"\x1b[;;;;1;22;7;1;4$r\x1b[;;;;1;7;7;24$t");
        let row = &t.screen().rows[0];
        assert!(!row.heap_free());
        assert!(row.cells.iter().all(|c| c.style() == Style {
            fg: Color::rgb(3, 5, 7), attrs: cell::INVERSE, underline: 1, ..Style::default()
        }));
        feed(&mut t, b"\r\n\r\n");
        let history = t.screen().history[0].cells.clone();
        feed(&mut t, b"\x1b[2*x\x1b[$t");
        assert_eq!(t.screen().history[0].cells, history);
        assert_charges_exact(&t, "restyled rgb in history");
    }

    #[test]
    fn attribute_ranges_use_the_origin_and_limit_only_the_endpoints_of_a_stream() {
        for extent in 0..=2 {
            let mut t = Terminal::new(6, 5, 0).unwrap();
            feed(&mut t, b"\x1b[65$x\x1b[2;4r\x1b[?69h\x1b[2;5s\x1b[?6h");
            feed(&mut t, format!("\x1b[{extent}*x\x1b[1;2;3;3;1$r").as_bytes());
            for (y, row) in t.screen().rows.iter().enumerate() {
                for (x, c) in row.cells.iter().enumerate() {
                    let expected = match (extent, y) {
                        (_, 0 | 4) => false,
                        (2, _) => (2..4).contains(&x),
                        (_, 1) => x >= 2,
                        (_, 3) => x < 4,
                        _ => true,
                    };
                    assert_eq!(c.style().attrs == cell::BOLD, expected, "{extent} ({x},{y})");
                }
            }
        }
    }

    #[test]
    fn malformed_or_unsupported_attribute_changes_do_not_dirty_cells() {
        let mut t = Terminal::new(4, 2, 0).unwrap();
        feed(&mut t, b"test\x1b[2*x\x1b[!p\x1b[3*x\x1b[1;2*x\x1b[1:2*x");
        assert_eq!(t.attribute_extent, 2);
        let generation = t.screen().rows[0].generation;
        feed(&mut t, b"\x1b[?;;;;1$r\x1b[;;;;1:2$r\x1b[1;3;2;2;1$r\x1b[;;;;31$r\x1b[;;;;4;4$t");
        // Even a stream requires ordered left and right endpoints.
        feed(&mut t, b"\x1b[1*x\x1b[1;4;2;2;1$r\x1b[;;;;8;8;1;1$t");
        assert_eq!(feed(&mut t, b"\x1b[4$p"), [Event::Reply(b"\x1b[4;2$y".to_vec())]);
        feed(&mut t, b"\x1b[63;1\"p\x1b[;;;;1$r\x1b[$t");
        assert_eq!(t.screen().rows[0].generation, generation);
        assert_eq!(feed(&mut t, b"\x1bP$q*x\x1b\\"), [Event::Reply(b"\x1bP0$r\x1b\\".to_vec())]);
        feed(&mut t, b"\x1bc");
        assert_eq!(t.attribute_extent, 0);
    }

    #[test]
    fn rectangular_cells_preserve_marks_links_style_and_row_charges() {
        let mut t = Terminal::new(8, 3, 4).unwrap();
        feed(&mut t, "\x1b[48;2;5;6;7m\x1b]8;;https://example.org/\x1b\\界e\u{301}Z\x1b]8;;\x1b\\".as_bytes());
        feed(&mut t, b"\x1b[m\x1b[1;1;1;4;;2;4$v");
        let row = &t.screen().rows[1];
        assert_eq!(row.text(), "   界e\u{301}Z ");
        for cell in &row.cells[3..7] {
            assert_eq!(cell.style().bg, Color::rgb(5, 6, 7));
            assert_eq!(cell.link_uri(), Some("https://example.org/"));
        }
        assert_charges_exact(&t, "copied extras");
        feed(&mut t, b"\x1b[?1049h\x1b[1;1;1;4;2;2;4;2$v");
        assert_eq!(t.screen().rows[1].text(), "        ");
        feed(&mut t, b"\x1b[?1049l\x1b[38;2;7;8;9m\x1b(0\x1b[113;1;3;3;4$x");
        assert_eq!(t.screen().rows[1].text(), "  ── e\u{301}Z ");
        assert_eq!(t.screen().rows[2].cells[3].style().fg, Color::rgb(7, 8, 9));
        assert_charges_exact(&t, "filled extras");
        feed(&mut t, b"\x1b[48;2;3;4;5m\x1b[1;2;2;7$z");
        assert_eq!(t.screen().rows[0].text(), "        ");
        assert_eq!(t.screen().rows[1].cells[6].link_id(), 0);
        assert_eq!(t.screen().rows[1].cells[6].style().bg, Color::rgb(3, 4, 5));
        assert_charges_exact(&t, "erased extras");
        feed(&mut t, b"\x1b[3;1H\n\n\n");
        assert_eq!(t.screen().history.len(), 3);
        assert_charges_exact(&t, "rectangles in history");
    }

    #[test]
    fn rectangles_clip_both_coordinates_before_comparing_them() {
        let mut t = Terminal::new(5, 2, 1).unwrap();
        feed(&mut t, b"12345\r\nabcde\x1b[65;10;1;8;3$x\x1b[1;9;1;7$z");
        assert_eq!(t.screen().rows[0].text(), "1234 ");
        assert_eq!(t.screen().rows[1].text(), "AAAde");
        feed(&mut t, b"\x1b[5;1;3;2;1;1;1;1$v");
        assert_eq!(t.screen().rows[0].text(), "AA34 ");
        assert_eq!(feed(&mut t, b"\x1b[4$p"), [Event::Reply(b"\x1b[4;2$y".to_vec())]);
    }

    #[test]
    fn rectangle_commands_validate_shape_level_and_fill_character() {
        let mut t = Terminal::new(5, 2, 1).unwrap();
        feed(&mut t, b"abcde\r\nfghij");
        let generation = t.screen().rows[0].generation;
        for sequence in ["65;2;1;1;2$x", "65;1;4;1;3$x", "1:2$z", "1;1;1;3;1;2;1;1;3$v",
                         "?1;1;1;3$z", "1;1;1;3;4$z", "10$x", "127$x", "159$x", "256$x"] {
            feed(&mut t, format!("\x1b[{sequence}").as_bytes());
        }
        feed(&mut t, b"\x1b[63;1\"p\x1b[1;1;1;4;1;1;2;1$v\x1b[45$x\x1b[$z");
        assert_eq!(t.screen().rows[0].generation, generation);
        assert_eq!(t.screen().rows[0].text(), "abcde");
        assert_eq!(t.screen().rows[1].text(), "fghij");
        feed(&mut t, b"\x1b[64;1\"p\x1b[65;1;2;0;0$x\x1b[66;65535;65535;65535;65535$x");
        assert_eq!(t.screen().rows[0].text(), "aAAAA");
        assert_eq!(t.screen().rows[1].text(), "fAAAB");
    }

    #[test]
    fn column_edits_require_the_cursor_inside_the_region_and_a_valid_count() {
        let mut t = Terminal::new(8, 4, 2).unwrap();
        feed(&mut t, b"ABCDEFGH\r\nijklmnop\r\nqrstuvwx\r\n12345678\x1b[2;3r\x1b[?69h\x1b[2;7s");
        let rows = |vt: &Terminal| vt.screen().rows.iter().map(|r| (r.generation, r.text())).collect::<Vec<_>>();
        let initial = rows(&t);
        for location in ["1;4", "4;3", "3;8", "2;1"] {
            feed(&mut t, format!("\x1b[{location}H\x1b['}}\x1b[3'~").as_bytes());
        }
        feed(&mut t, b"\x1b[2;4H\x1b[?2'~\x1b[1;1'}\x1b[1:2'~");
        assert_eq!(rows(&t), initial);
        feed(&mut t, b"\x1b[0'}");
        assert_eq!(t.screen().rows[1].text(), "ijk lmnp");
        feed(&mut t, b"\x1b['~");
        assert_eq!(t.screen().rows[2].text(), "qrstuv x");
        feed(&mut t, b"\x1b[65535'~");
        assert_eq!(t.screen().rows[2].text(), "qrs    x");
        assert_eq!(t.cursor(), Position { row: 1, col: 3 });
        assert_eq!(rows(&t)[0], initial[0]);
        assert_eq!(rows(&t)[3], initial[3]);
        let before = rows(&t);
        feed(&mut t, b"\x1b[63;1\"p\x1b['~\x1b[2'}");
        assert_eq!(rows(&t), before);
    }

    #[test]
    fn column_edits_keep_glyph_pairs_and_row_accounting_at_every_cut() {
        for op in ['}', '~'] {
            for start in 1..=8 {
                for n in 1..=9 {
                    let mut t = Terminal::new(9, 2, 2).unwrap();
                    feed(&mut t, "\x1b[48;2;1;2;3m界語文字X\r\na界b語c字\x1b[?69h\x1b[1;8s".as_bytes());
                    feed(&mut t, format!("\x1b[1;{start}H\x1b[{n}'{op}").as_bytes());
                    for row in &t.screen().rows {
                        for (i, cell) in row.cells.iter().enumerate() {
                            match cell.width() {
                                0 => assert!(i > 0 && row.cells[i - 1].width() == 2),
                                2 => assert!(i + 1 < row.cells.len() && row.cells[i + 1].width() == 0),
                                _ if cell.ch == ' ' => assert_eq!(cell.style().bg, Color::Background),
                                _ => {}
                            }
                        }
                    }
                    assert_eq!(t.screen().rows[0].cells[8].ch, 'X');
                    assert_charges_exact(&t, "column edit");
                    assert!(t.screen().history.is_empty());
                }
            }
        }
    }

    #[test]
    fn inset_column_edits_do_not_split_wrapped_text_when_copied_or_reflowed() {
        for (op, expected) in [("3H\x1b6", "12 3467界"), ("3H\x1b['}", "12 3467界"),
                               ("5H\x1b9", "1245 67界"), ("3H\x1b['~", "1245 67界")] {
            let mut t = Terminal::new(8, 3, 2).unwrap();
            feed(&mut t, format!("1234567界\x1b[?69h\x1b[3;5s\x1b[1;{op}\x1b[?69l").as_bytes());
            t.screen_mut().select(Position { row: 0, col: 0 }, Position { row: 1, col: 1 });
            assert_eq!(t.screen().selection_text(), expected);
            t.resize(12, 3, |_| {}).unwrap();
            assert_eq!(t.screen().rows[0].text().trim_end(), expected);
        }
    }

    #[test]
    fn horizontal_index_preserves_scroll_boundaries_styles_and_history_charges() {
        let mut term = Terminal::new(5, 4, 8).unwrap();
        feed(&mut term, "\x1b[48;2;1;2;3mtop\r\n界abc\r\nxyz界\r\nend\x1b[2;3r".as_bytes());
        let first = term.screen().rows[0].generation;
        let last = term.screen().rows[3].generation;
        let before: Vec<_> = term.screen().rows.iter().map(Row::text).collect();
        feed(&mut term, b"\x1b[1;1H\x1b6\x1b[4;5H\x1b9");
        assert_eq!(term.screen().rows.iter().map(Row::text).collect::<Vec<_>>(), before);
        feed(&mut term, b"\x1b[2;5H\x1b9");
        assert_eq!(term.screen().rows[1].text(), " abc ");
        assert_eq!(term.screen().rows[1].cells[4].style().bg, Color::Background);
        assert_charges_exact(&term, "forward index");
        feed(&mut term, b"\x1b[3;1H\x1b6");
        assert_eq!(term.screen().rows[2].text(), " yz界");
        assert_eq!(term.screen().rows[0].generation, first);
        assert_eq!(term.screen().rows[3].generation, last);
        assert!(term.screen().history.is_empty());
        assert_charges_exact(&term, "back index");

        let mut narrow = Terminal::new(1, 1, 1).unwrap();
        for bytes in [b"x\x1b6", b"y\x1b9"] {
            feed(&mut narrow, bytes);
            assert_eq!(narrow.screen().rows[0].text(), " ");
            assert!(!narrow.screen().cursor.pending_wrap);
        }
    }

    #[test]
    fn scroll_margins_treat_zero_as_default_and_ignore_equal_bounds() {
        let mut term = Terminal::new(8, 4, 10).unwrap();
        feed(&mut term, b"\x1b[2;3r\x1b[0;0r");
        assert_eq!(term.screen().region, 0..4);
        feed(&mut term, b"\x1b[2;4r\x1b[3;5H\x1b[2;2r");
        assert_eq!(term.screen().region, 1..4);
        assert_eq!(term.cursor(), Position { row: 2, col: 4 });
    }

    #[test]
    fn reverse_wrap_follows_soft_continuations_without_entering_history() {
        let mut term = Terminal::new(5, 4, 12).unwrap();
        feed(&mut term, b"stub\r\n1234567890abc\x1b[?45h\x1b[9D");
        assert_eq!(term.cursor(), Position { row: 1, col: 4 });
        feed(&mut term, b"\x1b[65535D");
        assert_eq!(term.cursor(), Position { row: 1, col: 0 });
        feed(&mut term, b"\x1b[3;1H\x08");
        assert_eq!(term.cursor(), Position { row: 1, col: 4 });
        feed(&mut term, b"\x1b[?7l\x1b[3;1H\x08");
        assert_eq!(term.cursor(), Position { row: 2, col: 0 });
        feed(&mut term, b"\x1b[?7h\x1b[3;4r\x1b[3;1H\x08");
        assert_eq!(term.cursor(), Position { row: 2, col: 0 });
        assert!(term.screen().history.is_empty());
        assert_eq!(term.screen().rows[1].text(), "12345");
    }

    #[test]
    fn extended_reverse_wrap_cycles_in_the_region_and_consumes_pending_wrap() {
        let mut term = Terminal::new(4, 5, 12).unwrap();
        feed(&mut term, b"abcd\x1b[?1045h\x08");
        assert!(!term.screen().cursor.pending_wrap);
        assert_eq!(term.cursor(), Position { row: 0, col: 3 });
        feed(&mut term, b"\x1b[2;4r\x1b[2;1H\x08");
        assert_eq!(term.cursor(), Position { row: 3, col: 3 });
        feed(&mut term, b"\x1b[65535D");
        assert_eq!(term.cursor(), Position { row: 3, col: 0 });
        assert!(term.screen().history.is_empty());
        let mut one = Terminal::new(1, 1, 0).unwrap();
        feed(&mut one, b"\x1b[?1045hZ\x1b[65535D\x08");
        assert_eq!(one.cursor(), Position { row: 0, col: 0 });
        assert_eq!(one.screen().rows[0].text(), "Z");
    }

    #[test]
    fn private_mode_saves_are_individual_and_do_not_leak_across_resets() {
        let mut term = Terminal::new(5, 2, 0).unwrap();
        feed(&mut term, b"\x1b[?7;45;2004s\x1b[?7l\x1b[?45;2004h\x1b[?7;45r");
        assert_eq!(term.mode(45, false), Some(false));
        assert!(term.modes.wrap && term.modes.bracketed_paste);
        feed(&mut term, b"\x1b[?2004r\x1b[?1045;45h\x1b[?1045;45s\x1b[!p\x1b[?1045;45r");
        assert!(!term.modes.bracketed_paste);
        for mode in [45, 1045] { assert_eq!(term.mode(mode, false), Some(false)); }
        feed(&mut term, b"\x1b[?1045h\x1b[?1045s\x1bc\x1b[?1045r");
        assert_eq!(term.mode(1045, false), Some(false));
        feed(&mut term, b"\x1b[?1002h\x1b[?1000;1002;1003s\x1b[?1000h\x1b[?1000;1002;1003r");
        assert!(term.modes.mouse_drag && !term.modes.mouse_click && !term.modes.mouse_motion);
        feed(&mut term, b"\x1b[?1049;2026;9999s\x1b[?1049h\x1b[?1049;2026;9999r");
        assert!(term.modes.alternate);
        assert!(term.sync_deadline.is_none());
    }

    #[test]
    fn mouse_tracking_saves_one_protocol_whichever_selector_is_named() {
        for order in ["1000", "1002", "1003;1002;1000", "1000;1002;1003"] {
            let mut term = Terminal::new(5, 2, 0).unwrap();
            feed(&mut term, b"\x1b[?1000h\x1b[?1000s\x1b[?1002h\x1b[?1002s\x1b[?1003h");
            feed(&mut term, format!("\x1b[?{order}r").as_bytes());
            assert!(term.modes.mouse_drag && !term.modes.mouse_click && !term.modes.mouse_motion, "{order}");
            feed(&mut term, b"\x1b[?1002l\x1b[?1003s\x1b[?1000;1006h\x1b[?1000r");
            assert!(!term.modes.mouse_drag && !term.modes.mouse_click && !term.modes.mouse_motion);
            assert!(term.modes.mouse_sgr);
        }
    }

    #[test]
    fn private_switches_survive_screen_transitions_and_ignore_malformed_selectors() {
        let mut term = Terminal::new(5, 3, 0).unwrap();
        feed(&mut term, b"\x1b[?45h\x1b[?45s\x1b[?1049h\x1b[?45l\x1b[?45:1s\x1b[?1049l");
        feed(&mut term, b"\x1b[?r\x1b[?45:1r");
        assert_eq!(term.mode(45, false), Some(false));
        feed(&mut term, b"\x1b[?45r\x1b[?6;2027s\x1b[2;3H\x1b[?6;2027r");
        assert_eq!(term.mode(45, false), Some(true));
        assert_eq!(term.cursor(), Position { row: 1, col: 2 });
        assert_eq!(term.mode(2027, false), None);
    }

    #[test]
    fn x11_palette_colors_distinguish_left_aligned_hex_from_scaled_rgb() {
        for (text, expected) in [
            ("#fA3", 0xf0a030), ("#F0A030", 0xf0a030), ("#f01a0e30c", 0xf0a030),
            ("#F001a03e30ff", 0xf0a030), ("rgb:f/A/3", 0xffaa33), ("rgb:f/00/ffff", 0xff00ff),
            ("#000", 0), ("#fff", 0xf0f0f0), ("#ffffffffffff", 0xffffff), ("rgb:ffff/ffff/ffff", 0xffffff),
        ] {
            assert_eq!(parse_color(text), Some(expected), "{text}");
        }
        for invalid in ["#", "#+12", "#1234", "#1234567", "#00a+bb", "#abécdeff", "#ff00ffff00000",
                        "rgb:+f/0/1", "rgb:e/e/", "rgb:1/1/a/1", "rgb:1/2/3/", "rgb:1//1", "rgb:00000/1/1"] {
            assert_eq!(parse_color(invalid), None, "{invalid}");
        }
    }

    #[test]
    fn device_reports_are_private_single_queries_without_host_state() {
        let mut term = Terminal::new(8, 4, 0).unwrap();
        for (code, expected) in [
            (15, "?13n"), (25, "?21n"), (55, "?53n"), (56, "?57;0n"),
            (62, "0*{"), (75, "?70n"), (85, "?83n"),
        ] {
            let reply = Event::Reply(format!("\x1b[{expected}").into_bytes());
            assert_eq!(feed(&mut term, format!("\x1b[?{code}n").as_bytes()), [reply]);
            for invalid in [format!("{code}"), format!(">{code}"), format!("?{code};1"), format!("?{code}:2")] {
                assert!(feed(&mut term, format!("\x1b[{invalid}n").as_bytes()).is_empty());
            }
        }
        assert!(feed(&mut term, b"\x1b[?63n\x1b[?63;1n\x1b[?9999n").is_empty());
    }

    #[test]
    fn fixed_ansi_modes_stay_reset_and_unknown_modes_stay_unknown() {
        let mut term = Terminal::new(8, 4, 0).unwrap();
        for mode in [1, 2, 3, 5, 7, 10, 11, 13, 14, 15, 16, 17, 18] {
            for op in ["h", "l"] {
                let command = format!("\x1b[{mode}{op}\x1b[{mode}$p");
                assert_eq!(feed(&mut term, command.as_bytes()),
                           [Event::Reply(format!("\x1b[{mode};4$y").into_bytes())]);
            }
        }
        assert_eq!(feed(&mut term, b"\x1b[?1h\x1b[?1$p\x1b[4h\x1b[4$p\x1b[9999$p"), [
            Event::Reply(b"\x1b[?1;1$y".to_vec()), Event::Reply(b"\x1b[4;1$y".to_vec()),
            Event::Reply(b"\x1b[9999;0$y".to_vec()),
        ]);
    }

    #[test]
    fn unsafe_or_unbounded_state_is_rejected() {
        assert!(Terminal::new(4096, 4096, 1).is_err());
        let mut term = Terminal::new(5, 2, 1).unwrap();
        feed(&mut term, format!("a{}", "\u{301}".repeat(1000)).as_bytes());
        assert_eq!(
            term.screen().rows[0].cells[0].combining_len(),
            cell::MAX_COMBINING
        );
        let events = feed(&mut term, b"\x1b]52;c;?\x07");
        assert_eq!(events, vec![Event::Reply(b"\x1b]52;c;\x07".to_vec())]);
        let events = feed(&mut term, b"\x1b]52;c;aGVsbG8=\x07");
        assert_eq!(events, vec![Event::Clipboard("hello".into())]);
        // A query reflects only a selection name, never an arbitrary selector.
        assert_eq!(feed(&mut term, b"\x1b]52;ps0;?\x07"), vec![Event::Reply(b"\x1b]52;ps0;\x07".to_vec())]);
        assert_eq!(feed(&mut term, "\x1b]52;\u{9b}6n;?\x07".as_bytes()), vec![Event::Reply(b"\x1b]52;c;\x07".to_vec())]);
        let selector = format!("\x1b]52;{};?\x07", "x".repeat(60_000));
        assert_eq!(feed(&mut term, selector.as_bytes()), vec![Event::Reply(b"\x1b]52;c;\x07".to_vec())]);
        // Palette queries answer at most a whole palette per sequence, and sets past that still apply.
        let queries = format!("\x1b]4;{}1;#010203\x07", "0;?;".repeat(10_000));
        let events = feed(&mut term, queries.as_bytes());
        assert_eq!(events.len(), 256);
        assert!(events.iter().all(|event| matches!(event, Event::Reply(reply) if reply.starts_with(b"\x1b]4;0;rgb:"))));
        assert_eq!(term.palette.resolve(Color::Indexed(1)), 0x010203);
    }

    #[test]
    fn line_and_character_edits_reset_the_cursor_like_xterm() {
        let mut term = Terminal::new(5, 3, 10).unwrap();
        // IL and DL return to the left margin and drop a pending wrap.
        feed(&mut term, b"abcde[L");
        assert_eq!(term.cursor(), Position { row: 0, col: 0 });
        assert!(!term.screen().cursor.pending_wrap);
        feed(&mut term, b"[2;4H[M");
        assert_eq!(term.cursor(), Position { row: 1, col: 0 });
        // Edits at the last column keep the next print on the same row.
        for edit in [&b"[@"[..], b"[P", b"[X", b"[K", b"[J"] {
            let mut term = Terminal::new(5, 3, 10).unwrap();
            feed(&mut term, b"abcde");
            assert!(term.screen().cursor.pending_wrap);
            feed(&mut term, edit);
            feed(&mut term, b"Z");
            assert_eq!(term.cursor().row, 0, "{edit:?}");
            assert_eq!(term.screen().rows[0].cells[4].ch, 'Z', "{edit:?}");
        }
    }

    #[test]
    fn shrinking_rows_keeps_the_cursor_on_its_line() {
        let mut term = Terminal::new(5, 5, 10).unwrap();
        feed(&mut term, b"1\r\n2\r\n3\r\n4\r\n5\x1b[2;1H");
        term.resize(5, 3, |_| {}).unwrap();
        let pos = term.cursor();
        assert_eq!(term.screen().rows[pos.row].cells[0].ch, '2');
        feed(&mut term, b"X");
        assert_eq!(term.screen().rows[pos.row].cells[0].ch, 'X');
        assert!(term.screen().rows.iter().any(|row| row.cells[0].ch == '3'));
    }

    #[test]
    fn blank_fill_skip_still_clears_rows_written_after_a_blank() {
        let mut term = Terminal::new(20, 4, 0).unwrap();
        feed(&mut term, b"\x1b[2J");
        feed(&mut term, b"HELLO");
        feed(&mut term, b"\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "a write after a blank must invalidate the skip and be erased"
        );
    }

    #[test]
    fn full_row_erase_refills_when_the_bce_background_changes() {
        let mut term = Terminal::new(8, 3, 0).unwrap();
        feed(&mut term, b"\x1b[41m\x1b[2J");
        assert!(term.screen().rows.iter().all(|row| row
            .cells
            .iter()
            .all(|c| c.style().bg == Color::Indexed(1))));
        // A different BCE colour must refill, not reuse the red blank marker.
        feed(&mut term, b"\x1b[44m\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row
                .cells
                .iter()
                .all(|c| c.style().bg == Color::Indexed(4))),
            "erase with a new background must not skip the fill"
        );
    }

    #[test]
    fn resize_invalidates_blank_markers_before_a_later_erase() {
        let mut term = Terminal::new(10, 4, 0).unwrap();
        // Disable preserve-erased-screen so ED2 erases rows in place instead of
        // scrolling content to history first (which would mask a stale blank marker).
        term.preserve_erased_screen = false;
        feed(&mut term, b"ABCDEFGHIJKLMNOPQRST");
        // Reflow rebuilds rows via blank() and moves cells in without a generation
        // bump; a stale blank marker would let ED2 skip them and leave content.
        term.resize(5, 4, |_| {}).unwrap();
        feed(&mut term, b"\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "reflowed content must be erasable after resize"
        );
    }

    #[test]
    fn resize_then_write_then_erase_does_not_skip_the_written_row() {
        let mut term = Terminal::new(10, 4, 0).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"ABCDEFGHIJKLMNOPQRST");
        term.resize(5, 4, |_| {}).unwrap();
        // A single width-1 write bumps generation by exactly one. A `+1` blank
        // invalidation would re-alias the marker here and let ED2 skip the row,
        // leaving the 'Z' behind; a past-generation invalidation must not.
        feed(&mut term, b"\x1b[HZ");
        feed(&mut term, b"\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "a row written after resize must not be skipped by a later erase"
        );
    }

    #[test]
    fn alternate_screen_cycles_leave_no_stale_content() {
        let mut term = Terminal::new(20, 4, 100).unwrap();
        for _ in 0..3 {
            feed(&mut term, b"\x1b[?1049h\x1b[H\x1b[2JSTALE\x1b[?1049l");
        }
        feed(&mut term, b"\x1b[?1049h\x1b[H\x1b[2J");
        assert!(term.modes.alternate);
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "entering the alternate screen and clearing must leave it fully blank"
        );
    }

    #[test]
    fn alternate_reentry_clears_styled_blank_rows() {
        // An RGB-background erase leaves the alternate screen certified blank of a
        // non-default colour; leaving and re-entering must restore Color::Background
        // blanks even though the rows still hold "blank" certificates.
        let mut term = Terminal::new(20, 4, 100).unwrap();
        feed(&mut term, b"\x1b[?1049h\x1b[48;2;1;2;3m\x1b[2K");
        let styled = Color::rgb(1, 2, 3);
        assert!(term.screen().rows[0].is_blank(styled));
        feed(&mut term, b"\x1b[?1049l\x1b[?1049h");
        assert!(term.modes.alternate);
        for row in &term.screen().rows {
            assert!(row.is_blank(Color::Background));
            assert!(row.cells.iter().all(|c| c.style().bg == Color::Background));
        }
    }

    #[test]
    fn decaln_fill_then_erase_clears_every_row() {
        let mut term = Terminal::new(8, 3, 0).unwrap();
        term.preserve_erased_screen = false;
        // DECALN fills the screen with 'E' and bumps generation; the blank marker
        // must be invalidated so a following ED2 refills instead of skipping.
        feed(&mut term, b"\x1b#8");
        assert!(term.screen().rows.iter().all(|row| row.cells.iter().all(|c| c.ch == 'E')));
        feed(&mut term, b"\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "DECALN content must be erasable; the fill bump invalidates the blank marker"
        );
    }

    #[test]
    fn plain_print_over_a_wide_half_still_repairs_the_neighbour() {
        // Overwriting the spacer tail must blank the wide lead (fast path must not fire).
        let mut term = Terminal::new(6, 2, 0).unwrap();
        feed(&mut term, "中".as_bytes());
        assert_eq!(term.screen().rows[0].cells[0].width(), 2);
        assert_eq!(term.screen().rows[0].cells[1].width(), 0);
        feed(&mut term, b"\x1b[1;2HX");
        assert_eq!(term.screen().rows[0].cells[1].ch, 'X');
        assert_eq!(term.screen().rows[0].cells[0].ch, ' ', "wide lead blanked when its tail is overwritten");
        // Overwriting the wide lead must blank the spacer tail.
        let mut term = Terminal::new(6, 2, 0).unwrap();
        feed(&mut term, "中".as_bytes());
        feed(&mut term, b"\x1b[1;1HY");
        assert_eq!(term.screen().rows[0].cells[0].ch, 'Y');
        assert_eq!(term.screen().rows[0].cells[1].ch, ' ', "spacer tail blanked when its lead is overwritten");
    }

    #[test]
    fn plain_overwrite_uses_fast_path_and_bumps_generation() {
        let mut term = Terminal::new(6, 2, 0).unwrap();
        feed(&mut term, b"ABC");
        let gen_before = term.screen().rows[0].generation;
        feed(&mut term, b"\x1b[1;2HX");
        assert_eq!(term.screen().rows[0].cells[0].ch, 'A');
        assert_eq!(term.screen().rows[0].cells[1].ch, 'X');
        assert_eq!(term.screen().rows[0].cells[2].ch, 'C');
        assert!(term.screen().rows[0].generation > gen_before, "fast path must bump generation");
    }

    #[test]
    fn fast_path_print_invalidates_the_blank_marker() {
        let mut term = Terminal::new(6, 2, 0).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[2J");
        feed(&mut term, b"Z");
        feed(&mut term, b"\x1b[2J");
        assert!(
            term.screen().rows.iter().all(|row| row.used() == 0),
            "a fast-path write must invalidate the blank marker so ED2 clears it"
        );
    }

    fn history_base(term: &Terminal) -> usize {
        term.screen().history.len() * term.cols() * std::mem::size_of::<Cell>()
    }

    #[test]
    fn repeated_runs_reuse_the_prepared_style_template() {
        let mut term = Terminal::new(20, 4, 10).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, b"plain text\r\n");
        let plain = term.template_builds_for_test();
        assert_eq!(plain, 1, "the first write prepares one template");
        for _ in 0..8 {
            feed(&mut term, b"plain text\r\n");
        }
        assert_eq!(
            term.template_builds_for_test(),
            plain,
            "an unchanged style and hyperlink must reuse the template"
        );
        feed(&mut term, b"\x1b[38;2;80;180;240m");
        for _ in 0..8 {
            feed(&mut term, b"truecolor text\r\n");
        }
        let rgb = term.template_builds_for_test();
        assert_eq!(rgb, plain + 1, "one rebuild for the RGB style, none per run");
        feed(&mut term, b"\x1b]8;;https://example.test\x1b\\");
        for _ in 0..8 {
            feed(&mut term, b"linked text\r\n");
        }
        assert_eq!(
            term.template_builds_for_test(),
            rgb + 1,
            "one rebuild for the hyperlink, none per run"
        );
        // A combining mark shares the cached record without rebuilding it.
        feed(&mut term, "e\u{301}".as_bytes());
        feed(&mut term, b"more");
        assert_eq!(term.template_builds_for_test(), rgb + 1);
    }

    #[test]
    fn alternating_styles_reuse_the_bounded_slot_set() {
        let mut term = Terminal::new(12, 3, 10).unwrap();
        term.enable_grapheme_support(true);
        // The shape that used to rebuild (and reallocate) once per line: a truecolor
        // accent followed by the reset style, over and over.
        for _ in 0..12 {
            feed(&mut term, b"\x1b[38;2;80;180;240maccent\x1b[0m plain\r\n");
        }
        assert_eq!(
            term.template_builds_for_test(),
            2,
            "two alternating styles keep both templates without a per-line rebuild"
        );
        // The slot set is bounded: more distinct styles than slots still builds once each
        // and never grows the retained set.
        for index in 0..8 {
            let escape = format!("\x1b[38;2;{index};0;0mX");
            feed(&mut term, escape.as_bytes());
        }
        assert_eq!(term.template_builds_for_test(), 2 + 8, "each new style builds once");
        // The most recently used style is still resident, so it costs nothing again.
        let settled = term.template_builds_for_test();
        feed(&mut term, b"\x1b[38;2;7;0;0mY");
        assert_eq!(
            term.template_builds_for_test(),
            settled,
            "the newest style stays warm"
        );
        // A style pushed out of the bounded set rebuilds exactly once when it returns.
        feed(&mut term, b"\x1b[38;2;80;180;240maccent");
        assert_eq!(term.template_builds_for_test(), settled + 1);
        assert_eq!(
            term.screen().rows.back().unwrap().cells[0].style().fg,
            Color::rgb(80, 180, 240)
        );
    }

    #[test]
    fn every_style_change_rebuilds_the_template_and_reaches_the_cells() {
        let cases: &[(&str, Style)] = &[
            ("", Style::default()),
            ("\x1b[1m", Style { attrs: cell::BOLD, ..Style::default() }),
            ("\x1b[2m", Style { attrs: cell::FAINT, ..Style::default() }),
            ("\x1b[3m", Style { attrs: cell::ITALIC, ..Style::default() }),
            ("\x1b[5m", Style { attrs: cell::BLINK, ..Style::default() }),
            ("\x1b[7m", Style { attrs: cell::INVERSE, ..Style::default() }),
            ("\x1b[8m", Style { attrs: cell::INVISIBLE, ..Style::default() }),
            ("\x1b[9m", Style { attrs: cell::STRIKE, ..Style::default() }),
            ("\x1b[4m", Style { underline: 1, ..Style::default() }),
            ("\x1b[4:3m", Style { underline: 3, ..Style::default() }),
            ("\x1b[21m", Style { underline: 2, ..Style::default() }),
            ("\x1b[31m", Style { fg: Color::Indexed(1), ..Style::default() }),
            ("\x1b[91m", Style { fg: Color::Indexed(9), ..Style::default() }),
            ("\x1b[38;5;200m", Style { fg: Color::Indexed(200), ..Style::default() }),
            ("\x1b[38;2;1;2;3m", Style { fg: Color::rgb(1, 2, 3), ..Style::default() }),
            ("\x1b[41m", Style { bg: Color::Indexed(1), ..Style::default() }),
            ("\x1b[48;5;17m", Style { bg: Color::Indexed(17), ..Style::default() }),
            ("\x1b[48;2;4;5;6m", Style { bg: Color::rgb(4, 5, 6), ..Style::default() }),
            (
                "\x1b[58;2;7;8;9;4:4m",
                Style {
                    underline: 4,
                    underline_color: Some(Color::rgb(7, 8, 9)),
                    ..Style::default()
                },
            ),
            (
                "\x1b[58;5;42m",
                Style { underline_color: Some(Color::Indexed(42)), ..Style::default() },
            ),
            ("\x1b[38;2;1;2;3m\x1b[39m", Style::default()),
            ("\x1b[48;2;1;2;3m\x1b[49m", Style::default()),
            ("\x1b[58;2;7;8;9m\x1b[59m", Style::default()),
            ("\x1b[1;3;31;4:2m\x1b[0m", Style::default()),
            (
                "\x1b[1;3;31;4:2;58;2;9;9;9m",
                Style {
                    attrs: cell::BOLD | cell::ITALIC,
                    fg: Color::Indexed(1),
                    underline: 2,
                    underline_color: Some(Color::rgb(9, 9, 9)),
                    ..Style::default()
                },
            ),
        ];
        for (escape, expected) in cases {
            let mut term = Terminal::new(8, 2, 4).unwrap();
            feed(&mut term, escape.as_bytes());
            let prepared = term.template_builds_for_test();
            feed(&mut term, b"X");
            assert_eq!(
                term.screen().rows[0].cells[0].style(),
                *expected,
                "{escape:?} must reach the cell"
            );
            assert_eq!(
                term.template_builds_for_test(),
                prepared + 1,
                "{escape:?} must rebuild exactly once"
            );
            // Repeating the write must not rebuild again.
            feed(&mut term, b"Y");
            assert_eq!(term.template_builds_for_test(), prepared + 1, "{escape:?} reused");
        }
    }

    #[test]
    fn hyperlink_changes_update_cells_without_stale_links() {
        let mut term = Terminal::new(8, 2, 4).unwrap();
        feed(&mut term, b"\x1b]8;;https://a.test\x1b\\");
        feed(&mut term, b"A");
        let opened = term.template_builds_for_test();
        feed(&mut term, b"\x1b]8;;https://b.test\x1b\\");
        feed(&mut term, b"B");
        feed(&mut term, b"\x1b]8;;\x1b\\");
        feed(&mut term, b"C");
        feed(&mut term, b"D");
        let row = &term.screen().rows[0];
        assert_eq!(row.cells[0].link_uri(), Some("https://a.test"));
        assert_eq!(row.cells[1].link_uri(), Some("https://b.test"));
        assert_eq!(row.cells[2].link_uri(), None, "closing OSC 8 must not keep the link");
        assert_eq!(row.cells[3].link_uri(), None);
        assert_eq!(
            term.template_builds_for_test(),
            opened + 2,
            "one rebuild per hyperlink change, none for repeated writes"
        );
        // A different hyperlink Arc always rebuilds, even with an equal target text.
        feed(&mut term, b"\x1b]8;;https://b.test\x1b\\");
        feed(&mut term, b"E");
        assert_eq!(term.screen().rows[0].cells[4].link_uri(), Some("https://b.test"));
    }

    #[test]
    fn soft_reset_and_cursor_restore_reach_the_next_run() {
        // Styled text, then a style change that is not an SGR, then more text: the
        // second run must take the new presentation, not the cached template.
        let plain = {
            let mut term = Terminal::new(10, 2, 0).unwrap();
            feed(&mut term, b"ab");
            term.screen().rows[0].cells[1].clone()
        };
        for change in [&b"\x1b[!p"[..], b"\x1b8", b"\x1bc"] {
            let mut term = Terminal::new(10, 2, 0).unwrap();
            feed(&mut term, b"\x1b7\x1b[31;1mxa");
            feed(&mut term, change);
            feed(&mut term, b"\rab");
            let cell = &term.screen().rows[0].cells[1];
            assert_eq!(format!("{cell:?}"), format!("{plain:?}"), "{change:?}");
        }
    }

    #[test]
    fn alternate_screen_switch_and_reset_keep_the_template_honest() {
        let mut term = Terminal::new(8, 2, 4).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[31mM");
        feed(&mut term, b"\x1b[?1049h\x1b[32mA");
        assert_eq!(term.screen().rows[0].cells[0].style().fg, Color::Indexed(2));
        feed(&mut term, b"\x1b[?1049l");
        let main = &term.screen().rows[0];
        assert_eq!(main.cells[0].ch, 'M');
        assert_eq!(main.cells[0].style().fg, Color::Indexed(1), "main keeps its own style");
        feed(&mut term, b"\x1b[1;2HN");
        assert_eq!(
            term.screen().rows[0].cells[1].style().fg,
            Color::Indexed(1),
            "the red style survives an alternate-screen round trip"
        );
        // RIS restores defaults, so later writes must not reuse the old presentation.
        feed(&mut term, b"\x1bc");
        feed(&mut term, b"R");
        assert_eq!(term.screen().rows[0].cells[0].style(), Style::default());
    }

    #[test]
    fn cached_template_never_absorbs_combining_marks() {
        let mut term = Terminal::new(8, 2, 4).unwrap();
        feed(&mut term, b"\x1b[38;2;1;2;3m");
        feed(&mut term, "e\u{301}".as_bytes());
        let prepared = term.template_builds_for_test();
        feed(&mut term, b"xyz");
        let row = &term.screen().rows[0];
        assert_eq!(row.cells[0].combining().len(), 1, "the mark stays on its own cell");
        assert!(row.cells[1].combining().is_empty(), "the shared record stays combining-free");
        assert!(row.cells[2].combining().is_empty());
        assert_eq!(row.cells[1].style().fg, Color::rgb(1, 2, 3), "same prepared presentation");
        assert_eq!(term.template_builds_for_test(), prepared, "no rebuild after a mark");
    }

    #[test]
    fn stateful_grapheme_sequences_match_scalar_clustering_through_runs() {
        // Clusters whose membership depends on more than the last written character:
        // ZWJ pictographs, regional indicator runs of every length, keycaps, skin tone
        // modifiers, tag sequences, and the same sequences mixed with plain text.
        let corpus = [
            "\u{1f469}\u{1f3fd}\u{200d}\u{1f4bb}",
            "\u{1f469}\u{200d}\u{1f4bb}\u{1f468}\u{200d}\u{1f4bb}",
            "\u{1f3f3}\u{fe0f}\u{200d}\u{1f308}",
            "\u{2764}\u{fe0f}\u{200d}\u{1f525}",
            "\u{1f1ef}\u{1f1f5}",
            "\u{1f1ef}\u{1f1f5}\u{1f1fa}\u{1f1f8}",
            "\u{1f1fa}\u{1f1f8}\u{1f1ec}\u{1f1e7}\u{1f1eb}\u{1f1f7}",
            "\u{1f1ef}",
            "\u{1f1ef}\u{1f1f5}\u{1f1fa}",
            "a\u{1f1ef}\u{1f1f5}b",
            "中\u{1f469}\u{200d}\u{1f4bb}中",
            "1\u{fe0f}\u{20e3}2\u{fe0f}\u{20e3}",
            "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}",
            "e\u{301}\u{302}x \u{915}\u{94d}\u{937}",
            "\u{1f1ef}\u{1f1f5}\u{1f1fa}\u{1f1f8}\u{1f1ec}\u{1f1e7}\u{1f1eb}\u{1f1f7}",
        ];
        for cols in [1usize, 2, 3, 4, 5, 9, 20] {
            for graphemes in [false, true] {
                for chunk in [1usize, 2, 3, 5, 64] {
                    assert_corpus_matches_scalar(cols, 3, 10, graphemes, &corpus, chunk);
                }
            }
        }
    }

    #[test]
    fn cluster_shaped_runs_match_scalar_prints_in_full_state() {
        // Every cluster shape a batched run now writes itself: CJK, a lone pictograph, a
        // skin tone modifier, the ZWJ family, regional indicator flags, conjoining and
        // precomposed Hangul, combining marks, and plain text between them.
        let corpus = [
            "中文字元漢字",
            "😀 😀 😀",
            "😀🏽✌🏽👍🏿",
            "👩🏽\u{200d}💻👨\u{200d}👩\u{200d}👧\u{200d}👦🏳️\u{200d}🌈",
            "🇯🇵🇺🇸🇬🇧🇫🇷🇯",
            "\u{1100}\u{1161}\u{11a8} 한 국 \u{ac00}\u{11a8}",
            "e\u{301}\u{302}\u{303} a\u{308} 중\u{301}",
            "中👩\u{200d}💻🇯🇵한e\u{301}plain ascii tail",
            "\x1b[1;1H中\u{301}\x1b[1;2H👩\u{200d}💻wide repair",
        ];
        for cols in [1usize, 2, 3, 5, 9, 20] {
            for graphemes in [false, true] {
                for chunk in [1usize, 2, 3, 6, 64] {
                    assert_corpus_matches_scalar(cols, 3, 12, graphemes, &corpus, chunk);
                }
            }
        }
        // The run must actually take these lead characters instead of handing every one
        // of them to the scalar printer.
        fn run(text: &str) -> usize {
            let mut term = Terminal::new(20, 2, 0).unwrap();
            term.enable_grapheme_support(true);
            let template = term.style_template();
            term.write_run(text, false, &template).bytes
        }
        assert_eq!(run("中文字"), 9, "CJK is written as one run");
        assert_eq!(run("😀😀"), 8, "lone pictographs are written as a run");
        assert_eq!(run("🇯🇵"), 8, "a flag joins inside the run");
        assert_eq!(run("🇯🇵🇺🇸 x"), 18, "flags in a row each join inside the run");
        assert_eq!(run("🇯🇵\u{301}"), 8, "a mark after a joined flag breaks to print");
        assert_eq!(run("\u{1100}\u{1161}"), 3, "jamo break before composing");
    }

    #[test]
    fn cluster_analysis_cache_hits_breaks_and_bounded_eviction() {
        let mut term = Terminal::new(20, 3, 10).unwrap();
        term.enable_grapheme_support(true);
        // One character per feed takes `print` for each, not `join_tail`.
        for ch in "👩🏽\u{200d}💻".chars() {
            feed(&mut term, ch.to_string().as_bytes());
        }
        assert_eq!(term.cluster_analysis("👩🏽"), Some((true, 2)));
        assert_eq!(term.cluster_analysis("👩🏽\u{200d}💻"), Some((true, 2)));
        // Every continuation of the second family reads the entries written above.
        for ch in "👩🏽\u{200d}💻".chars() {
            feed(&mut term, ch.to_string().as_bytes());
        }
        assert_eq!(term.screen().rows[0].cells[0].text(), "👩🏽\u{200d}💻");
        assert_eq!(term.screen().rows[0].cells[2].text(), "👩🏽\u{200d}💻");

        let mut unknown = Terminal::new(20, 3, 10).unwrap();
        unknown.enable_grapheme_support(true);
        feed(&mut unknown, "中\u{915}".as_bytes());
        assert_eq!(unknown.cluster_analysis("中\u{915}").map(|entry| entry.0), Some(false));
        feed(&mut unknown, "中\u{915}".as_bytes());
        assert_eq!(unknown.screen().rows[0].cells[3].ch, '中');
        assert_eq!(unknown.screen().rows[0].cells[5].ch, '\u{915}');

        for index in 0..CLUSTER_SLOTS * 2 {
            term.remember_cluster(&format!("cluster{index}"), true, 1);
        }
        assert_eq!(term.cluster_cache.iter().flatten().count(), CLUSTER_SLOTS);
        assert_eq!(term.cluster_analysis("cluster0"), None);
        assert_eq!(term.cluster_analysis("cluster19"), Some((true, 1)));
        let slot = term.cluster_slot;
        term.remember_cluster(&"x".repeat(CLUSTER_KEY_BYTES + 1), true, 1);
        assert_eq!(term.cluster_slot, slot, "an oversized key is not retained");

        let corpus = [
            "👩🏽\u{200d}💻👩🏽\u{200d}💻 🇯🇵🇺🇸🇬🇧🇫🇷",
            "👨\u{200d}👩\u{200d}👧\u{200d}👦👨\u{200d}👩\u{200d}👧\u{200d}👦",
            "中\u{915}中\u{915} e\u{301}\u{302}e\u{301}\u{302}",
            "🏳️\u{200d}🌈🏳️\u{200d}🌈 ❤\u{fe0f}❤\u{fe0f}",
        ];
        for cols in [2usize, 9, 20] {
            for chunk in [1usize, 3, 64] {
                assert_corpus_matches_scalar(cols, 3, 12, true, &corpus, chunk);
            }
        }
    }

    #[test]
    fn classified_pair_runs_match_the_scalar_printer() {
        // The run writer classifies each character once and carries that class into the
        // next pair decision. The corpus covers ordinary text, the unmodelled scripts
        // that must defer (`Unknown`), regional indicator runs of both parities, ZWJ
        // sequences and the same shapes mixed together.
        let corpus = [
            "ordinary ascii text 0123456789",
            "中文字元漢字 한국어",
            "\u{915}\u{94d}\u{937} \u{928}\u{92e}\u{938}\u{94d}\u{924}\u{947}",
            "\u{627}\u{644}\u{639}\u{631}\u{628}\u{64a}\u{629} \u{5d0}\u{5d1}\u{5d2}",
            "\u{e01}\u{e33}\u{e49}\u{e32}\u{e19} \u{1780}\u{17d2}\u{1799}\u{17b6}",
            "🇯🇵 🇺🇸🇬🇧\u{1f1eb}\u{1f1f7}\u{1f1ef} 🇩",
            "🇯🇵🇺🇸🇬🇧🇫🇷🇯🇩🇪🇮🇹",
            "👩🏽\u{200d}💻 👨\u{200d}👩\u{200d}👧 🏳️\u{200d}🌈 ❤\u{fe0f}\u{200d}🔥",
            "a🇯🇵b👩\u{200d}💻c\u{915}\u{94d}\u{937}d",
            "e\u{301}\u{302} 중\u{301} 1\u{fe0f}\u{20e3}",
            "\u{600}abc\u{604}xyz",
            "\u{1100}\u{1161}\u{11a8}\u{ac00}\u{11a8}",
            "mix 中👩\u{200d}💻🇯🇵한\u{301} tail",
        ];
        for cols in [1usize, 2, 3, 5, 9, 20] {
            for graphemes in [false, true] {
                for chunk in [1usize, 2, 3, 7, 64] {
                    assert_corpus_matches_scalar(cols, 3, 12, graphemes, &corpus, chunk);
                }
            }
        }
    }

    #[test]
    fn long_ascii_after_a_non_ascii_character_returns_to_the_packed_path() {
        fn run(text: &str) -> usize {
            let mut term = Terminal::new(80, 2, 0).unwrap();
            term.enable_grapheme_support(true);
            let template = term.style_template();
            term.write_run(text, false, &template).bytes
        }
        let long = "a".repeat(ASCII_HANDOFF);
        let short = "a".repeat(ASCII_HANDOFF - 1);
        assert_eq!(run(&format!("中{long}")), 3, "the cell path stops before a long ASCII stretch");
        assert_eq!(run(&format!("中{short}")), 3 + short.len(), "a short stretch stays");
        assert_eq!(run(&format!("中{short}é{long}")), 3 + short.len() + 2);
        // The packed path then writes the stretch whole, ending where the scalar path does.
        for text in [format!("中{long}中{short}"), format!("é{long}{long}")] {
            let mut fast = Terminal::new(40, 3, 0).unwrap();
            let mut scalar = Terminal::new(40, 3, 0).unwrap();
            for term in [&mut fast, &mut scalar] { term.enable_grapheme_support(true); }
            feed(&mut fast, text.as_bytes());
            feed_scalar(&mut scalar, text.as_bytes(), 0);
            assert_eq!(state(&fast), state(&scalar), "{text:?}");
        }
    }

    #[test]
    fn runs_classify_each_character_once() {
        // The carried class is the whole point of this path: a run must never ask for a
        // character's class twice (once as `next`, once as the tail of the next pair).
        fn run(text: &str) -> (usize, usize) {
            let mut term = Terminal::new(20, 2, 0).unwrap();
            term.enable_grapheme_support(true);
            let template = term.style_template();
            grapheme::reset_classifications_for_test();
            let written = term.write_run(text, false, &template);
            (written.bytes, grapheme::classifications_for_test())
        }
        // Simple characters (CJK, kana, Hangul syllables, Latin) need no lookup at all.
        assert_eq!(run("中文字"), (9, 0));
        assert_eq!(run("한국어"), (9, 0));
        assert_eq!(run("中a中é"), (9, 0));
        // Any other character is classified once, as `next` and then as the tail.
        assert_eq!(run("😀😀😀"), (12, 3), "one class per pictograph written");
        assert_eq!(run("中😀中"), (10, 3), "a simple neighbour is classified once when needed");
        // The packed ASCII prefix is batched before any pair decision is taken.
        assert_eq!(run("e\u{301}"), (1, 0));
        // Pure ASCII pairs are decided by the character test alone.
        assert_eq!(run("abc"), (3, 0));
        // The pair itself, plus the exact look-behind that counts the regional run; the
        // flag joins inside the run.
        assert_eq!(run("🇯🇵"), (8, 3));
        // Unmodelled scripts still classify each side once before deferring.
        let (bytes, classes) = run("\u{915}\u{94d}\u{937}");
        assert_eq!(bytes, 3, "only the base character is written by the run");
        assert!(classes <= 3, "{classes} classifications for two deferred pairs");
    }

    #[test]
    fn complete_feeds_reuse_the_boundary_verdict_across_scalar_fallback() {
        fn classifications(text: &str, chunk: usize) -> usize {
            let mut term = Terminal::new(20, 2, 0).unwrap();
            term.enable_grapheme_support(true);
            grapheme::reset_classifications_for_test();
            for bytes in text.as_bytes().chunks(chunk) { feed(&mut term, bytes); }
            grapheme::classifications_for_test()
        }
        for chunk in [1, 2, 3, 7, 64] {
            assert_eq!(classifications("e\u{301}", chunk), 2, "one pair decision, chunk {chunk}");
            assert_eq!(
                classifications("👩🏽\u{200d}💻", chunk),
                6,
                "three pair decisions, chunk {chunk}",
            );
        }
    }

    #[test]
    fn repeated_combining_appends_keep_content_presentation_and_link() {
        let mut term = Terminal::new(10, 2, 8).unwrap();
        term.enable_grapheme_support(true);
        // A linked truecolor cell: its record carries presentation, link and marks.
        feed(&mut term, b"\x1b[38;2;7;8;9m\x1b]8;;https://example.test\x1b\\e\x1b]8;;\x1b\\");
        let style = term.screen().rows[0].cells[0].style();
        assert_eq!(style.fg, Color::rgb(7, 8, 9));
        for step in 1..=cell::MAX_COMBINING {
            feed(&mut term, "\u{301}".as_bytes());
            let cell = &term.screen().rows[0].cells[0];
            assert_eq!(cell.ch, 'e');
            assert_eq!(cell.width(), 1);
            assert_eq!(cell.combining_len(), step, "append {step}");
            assert!(cell.combining().iter().all(|&mark| mark == '\u{301}'));
            assert_eq!(cell.style(), style, "presentation survives append {step}");
            assert_eq!(cell.link_uri(), Some("https://example.test"), "link survives append {step}");
            assert_row_charge_matches_records(&term, 0);
        }
        assert_charges_exact(&term, "combining appends");
        // The per-cell bound is exact: one more mark is dropped, not appended.
        feed(&mut term, "\u{301}".as_bytes());
        assert_eq!(term.screen().rows[0].cells[0].combining_len(), cell::MAX_COMBINING);
        // The marks travel with the row when it scrolls, and history charges them once.
        feed(&mut term, b"\r\nscrolled\r\n");
        assert_charges_exact(&term, "after the marked row scrolls");
        assert!(
            term.screen().history.iter().any(|row| row.cells[0].combining_len() == cell::MAX_COMBINING),
            "the marks stay with the row that scrolled away"
        );
        let summed: usize = term.screen().history.iter().map(|row| row.bytes_for_test()).sum();
        assert_eq!(term.screen().history_bytes_for_test(), summed, "history keeps the exact charge");
    }

    /// A row's charge must be its cell storage plus each distinct side record once.
    fn assert_row_charge_matches_records(term: &Terminal, row: usize) {
        let row = &term.screen().rows[row];
        let base = row.cells.capacity() * std::mem::size_of::<Cell>();
        let mut distinct: Vec<&Cell> = Vec::new();
        for cell in &row.cells {
            if cell.side_bytes() == 0 {
                continue;
            }
            if distinct.iter().any(|seen| seen.shares_side_record(cell)) {
                continue;
            }
            distinct.push(cell);
        }
        let expected = base + distinct.iter().map(|cell| cell.side_bytes()).sum::<usize>();
        assert_eq!(row.bytes_for_test(), expected, "row {row_index} charge", row_index = row.id);
        assert_eq!(row.bytes_for_test(), expected);
    }

    /// Every row's cached charge must equal an independent full recomputation.
    fn assert_charges_exact(term: &Terminal, context: &str) {
        for screen in [&term.main, &term.alternate] {
            for row in screen.rows.iter().chain(&screen.history) {
                assert_eq!(
                    row.bytes_for_test(),
                    row.recount_for_test(),
                    "row {} charge after {context}",
                    row.id
                );
            }
        }
    }

    #[test]
    fn overwrites_edits_and_blank_fills_keep_the_charge_exact() {
        let mut term = Terminal::new(16, 3, 100).unwrap();
        term.enable_grapheme_support(true);
        let steps: &[&[u8]] = &[
            b"\x1b[38;2;1;2;3mtruecolor run",
            b"\x1b[0m plain overwrite",
            b"\x1b[1;1Hback",
            b"\x1b[48;2;9;8;7m\x1b[2K",
            b"\x1b[49m\x1b[1;1H\x1b[2P",
            b"\x1b[1;1H\x1b[3@",
            b"\x1b[1;1H\x1b[4X",
            b"\x1b[1;1H\x1b[0K",
            b"\x1b]8;;https://example.test\x1b\\linked\x1b]8;;\x1b\\",
            "\u{1b}[1;1H中中中".as_bytes(),
            "\u{1b}[1;2He\u{301}".as_bytes(),
            b"\x1b[2;1H\x1b[L\x1b[M",
            b"\x1b[#8",
        ];
        for (index, step) in steps.iter().enumerate() {
            feed(&mut term, step);
            assert_charges_exact(&term, &format!("step {index}"));
        }
    }

    #[test]
    fn reflow_rebuilds_charges_that_match_a_recount() {
        let mut term = Terminal::new(17, 3, 100).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, b"\x1b[38;2;4;5;6mabcdefghijklmnopq");
        feed(&mut term, "\u{1b}]8;;https://example.test\u{1b}\\linked text\u{1b}]8;;\u{1b}\\".as_bytes());
        feed(&mut term, b"\x1b[1;1Habcdefghijklmnopqrstuvwxyz0123456789");
        assert_charges_exact(&term, "before resize");
        for (cols, rows) in [(9usize, 4usize), (4, 3), (23, 2), (2, 6), (17, 3)] {
            term.resize(cols, rows, |_| {}).unwrap();
            assert_charges_exact(&term, &format!("resize to {cols}x{rows}"));
            for row in term.main.rows.iter().chain(&term.main.history) {
                let base = row.cells.capacity() * std::mem::size_of::<Cell>();
                assert!(row.bytes_for_test() >= base, "base storage is always charged");
            }
        }
    }

    #[test]
    fn recycled_and_pruned_rows_start_with_an_exact_charge() {
        // A tight history limit forces remember/recycle, reusing row storage that held
        // styled records. A recycled row must not inherit the previous charge.
        let mut term = Terminal::new(12, 2, 3).unwrap();
        for line in 0..24 {
            let styled = format!("\x1b[38;2;{line};0;0mline {line} text\x1b[0m\r\n");
            feed(&mut term, styled.as_bytes());
            assert_charges_exact(&term, &format!("line {line}"));
        }
        assert!(term.screen().history.len() <= 3, "history pruning keeps the bound");
        // Plain rows after styled rows must charge base only, never a stale record.
        for _ in 0..6 {
            feed(&mut term, b"plain rows only\r\n");
        }
        assert_charges_exact(&term, "plain after styled");
        for row in term.screen().history.iter().chain(term.screen().rows.iter()) {
            if row.cells.iter().all(|cell| cell.side_bytes() == 0) {
                let base = row.cells.capacity() * std::mem::size_of::<Cell>();
                assert_eq!(row.bytes_for_test(), base, "a heap-free row is charged base only");
            }
        }
    }

    #[test]
    fn shared_presentation_rows_charge_one_record_not_one_per_cell() {
        // An RGB blank fill and an RGB text run both share a single record across the
        // whole row, so a per-cell charge would bill the row `cols` times for it.
        let mut term = Terminal::new(40, 2, 100).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[48;2;1;2;3m\x1b[2J");
        let row = &term.screen().rows[0];
        let base = row.cells.capacity() * std::mem::size_of::<Cell>();
        let record = row.cells[0].side_bytes();
        assert!(record > 0, "an RGB blank owns a record");
        assert!(row.cells[0].shares_side_record(&row.cells[39]), "the fill shares one record");
        assert_eq!(row.bytes_for_test(), base + record, "one record, not one per cell");
        assert_row_charge_matches_records(&term, 0);

        // The same invariant for a truecolor text row written as one run.
        let mut term = Terminal::new(40, 2, 100).unwrap();
        feed(&mut term, b"\x1b[1;38;2;9;8;7m");
        feed(&mut term, b"truecolor text on one row");
        let row = &term.screen().rows[0];
        let base = row.cells.capacity() * std::mem::size_of::<Cell>();
        let record = row.cells[0].side_bytes();
        assert_eq!(row.bytes_for_test(), base + record, "one record for the whole run");
        assert_row_charge_matches_records(&term, 0);
    }

    #[test]
    fn distinct_side_records_are_each_charged_once() {
        // One row holding: a shared RGB run, a combining-mark cell and a linked cell.
        let mut term = Terminal::new(40, 2, 100).unwrap();
        feed(&mut term, b"\x1b[1;38;2;1;2;3mab");
        feed(&mut term, "\u{1b}[0me\u{301}".as_bytes());
        feed(&mut term, b"\x1b]8;;https://example.test\x1b\\L\x1b]8;;\x1b\\");
        feed(&mut term, b"cd");
        let row = &term.screen().rows[0];
        let base = row.cells.capacity() * std::mem::size_of::<Cell>();
        // a and b share the run's record; c and d share it again after the link closes.
        assert!(row.cells[0].shares_side_record(&row.cells[1]));
        assert_ne!(row.cells[0].side_bytes(), 0);
        let distinct: Vec<usize> = {
            let mut sizes: Vec<usize> = Vec::new();
            let mut seen: Vec<&Cell> = Vec::new();
            for cell in &row.cells {
                if cell.side_bytes() == 0 || seen.iter().any(|other| other.shares_side_record(cell)) {
                    continue;
                }
                seen.push(cell);
                sizes.push(cell.side_bytes());
            }
            sizes
        };
        assert!(distinct.len() >= 3, "the row holds at least three distinct records");
        assert_eq!(
            row.bytes_for_test(),
            base + distinct.iter().sum::<usize>(),
            "each distinct record charged once"
        );
        assert_row_charge_matches_records(&term, 0);
        // Charging per cell would have been far larger.
        let per_cell: usize = row.cells.iter().map(Cell::side_bytes).sum();
        assert!(row.bytes_for_test() < base + per_cell, "shared records are deduplicated");
    }

    #[test]
    fn styled_history_is_charged_one_record_per_row() {
        // Scrolling styled rows must not multiply their record by the row width, or the
        // history budget would evict them far earlier than plain rows.
        let mut styled = Terminal::new(60, 2, 100).unwrap();
        let mut plain = Terminal::new(60, 2, 100).unwrap();
        for line in 0..30 {
            let text = format!("\x1b[1;38;2;1;2;3mrow {line} styled text\x1b[0m\r\n");
            feed(&mut styled, text.as_bytes());
            feed(&mut plain, format!("row {line} styled text\r\n").as_bytes());
        }
        assert!(!styled.screen().history.is_empty());
        assert_eq!(styled.screen().history.len(), plain.screen().history.len());
        // Each history row is charged base + one record, and the totals stay close to
        // the plain rows instead of ~cols times the record.
        for row in &styled.screen().history {
            let base = row.cells.capacity() * std::mem::size_of::<Cell>();
            let record = row.cells[0].side_bytes();
            assert!(record > 0, "styled history rows keep their record");
            assert_eq!(row.bytes_for_test(), base + record, "one record per history row");
        }
        let styled_bytes = styled.screen().history_bytes_for_test();
        let plain_bytes = plain.screen().history_bytes_for_test();
        assert!(
            styled_bytes < plain_bytes * 2,
            "styled history ({styled_bytes}) must not be charged ~cols times the plain total ({plain_bytes})"
        );
    }

    #[test]
    fn rgb_blank_rows_count_their_heap_in_the_history_budget() {
        assert!(Cell::blank_owns_heap(Color::rgb(1, 2, 3)));
        assert!(!Cell::blank_owns_heap(Color::Indexed(4)));
        assert!(!Cell::blank_owns_heap(Color::Background));
        // A blanked row of an RGB background owns a side record per fill, so clearing
        // the heap flag would under-count the history budget and let it be bypassed.
        let mut term = Terminal::new(8, 2, 100).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[48;2;1;2;3m\x1b[2J");
        assert!(term.screen().rows.iter().all(|row| row.cells[0].style().bg == Color::rgb(1, 2, 3)));
        assert!(
            term.screen().rows.iter().all(|row| row.cells[0].side_bytes() > 0),
            "an RGB blank owns heap"
        );
        // Scroll those blank rows into history without writing text.
        feed(&mut term, b"\n\n\n\n");
        assert!(!term.screen().history.is_empty());
        assert!(
            term.screen().history_bytes_for_test() > history_base(&term),
            "RGB blank history rows must count their heap, not base only"
        );
        // The same rows of a packed background stay certifiable as heap-free.
        let mut term = Terminal::new(8, 2, 100).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[44m\x1b[2J\n\n\n\n");
        assert!(!term.screen().history.is_empty());
        assert_eq!(
            term.screen().history_bytes_for_test(),
            history_base(&term),
            "an indexed background is packed, so its blank rows own no heap"
        );
    }

    #[test]
    fn partial_rgb_erases_and_edits_keep_the_history_bound() {
        // Every path that installs a blank must keep the row's heap flag honest. Paint a
        // row with packed blanks first, so a stale `false` would be the only way the
        // RGB blank could go uncounted.
        for escape in ["\x1b[0K", "\x1b[1;3H\x1b[0K", "\x1b[1;1H\x1b[P", "\x1b[1;1H\x1b[2@"] {
            let mut term = Terminal::new(8, 2, 100).unwrap();
            term.preserve_erased_screen = false;
            feed(&mut term, b"\x1b[44m\x1b[2J");
            assert!(term.screen().rows.iter().all(|row| row.cells[0].side_bytes() == 0));
            // Switch to an RGB background and install blanks through the edit path.
            feed(&mut term, b"\x1b[48;2;3;4;5m");
            feed(&mut term, escape.as_bytes());
            // Scroll the blanked row into history without writing text over it.
            feed(&mut term, b"\x1b[1;1H\n\n\n");
            assert!(!term.screen().history.is_empty(), "{escape:?}");
            assert!(
                term.screen().history_bytes_for_test() > history_base(&term),
                "{escape:?} installs RGB blanks that must be counted"
            );
        }
    }

    #[test]
    fn blank_fills_share_one_side_record_instead_of_allocating_per_cell() {
        let mut term = Terminal::new(24, 2, 10).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b[48;2;9;8;7m\x1b[2J");
        for row in &term.screen().rows {
            assert!(row.cells[0].side_bytes() > 0, "RGB blanks own a record");
            assert!(
                row.cells[0].shares_side_record(&row.cells[23]),
                "one fill must share a single record across the row"
            );
        }
        // A full-line erase into the same background is also one fill, so the cells of
        // the rewritten row still share a single record across the whole width.
        feed(&mut term, b"\x1b[2K");
        let row = &term.screen().rows[0];
        assert!(row.cells[0].side_bytes() > 0);
        assert!(
            (1..row.cells.len()).all(|col| row.cells[0].shares_side_record(&row.cells[col])),
            "one erase fill must share a single record across the row"
        );
    }

    #[test]
    fn heap_free_history_rows_are_counted_as_base_only() {
        let mut term = Terminal::new(10, 2, 100).unwrap();
        feed(&mut term, b"abc\r\ndef\r\nghi\r\njkl\r\n");
        assert!(!term.screen().history.is_empty());
        assert_eq!(
            term.screen().history_bytes_for_test(),
            history_base(&term),
            "plain rows must skip the heap scan and count base bytes only"
        );
    }

    #[test]
    fn combining_rows_never_undercount_the_history_budget() {
        // Grapheme mode routes combining through join_grapheme.
        let mut term = Terminal::new(10, 2, 100).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, "a\u{0301}\r\nb\u{0301}\r\nc\u{0301}\r\nd\u{0301}\r\n".as_bytes());
        assert!(!term.screen().history.is_empty());
        assert!(
            term.screen().history_bytes_for_test() > history_base(&term),
            "combining heap must be counted (join_grapheme path)"
        );
        // Without grapheme mode combining goes through the width-0 print path.
        let mut term = Terminal::new(10, 2, 100).unwrap();
        feed(&mut term, "a\u{0301}\r\nb\u{0301}\r\nc\u{0301}\r\nd\u{0301}\r\n".as_bytes());
        assert!(!term.screen().history.is_empty());
        assert!(
            term.screen().history_bytes_for_test() > history_base(&term),
            "combining heap must be counted (width-0 print path)"
        );
    }

    #[test]
    fn hyperlink_rows_never_undercount_the_history_budget() {
        let mut term = Terminal::new(10, 2, 100).unwrap();
        feed(&mut term, b"\x1b]8;;https://example.com\x1b\\abc\x1b]8;;\x1b\\\r\n");
        feed(&mut term, b"x\r\ny\r\nz\r\n");
        assert!(!term.screen().history.is_empty());
        assert!(
            term.screen().history_bytes_for_test() > history_base(&term),
            "hyperlink heap must be counted (print link path)"
        );
    }

    #[test]
    fn resize_keeps_heap_rows_counted_in_history() {
        let mut term = Terminal::new(10, 2, 100).unwrap();
        term.enable_grapheme_support(true);
        feed(&mut term, "a\u{0301}b\u{0301}c\u{0301}\r\n".as_bytes());
        term.resize(5, 2, |_| {}).unwrap();
        feed(&mut term, b"x\r\ny\r\nz\r\n");
        assert!(!term.screen().history.is_empty());
        assert!(
            term.screen().history_bytes_for_test() > history_base(&term),
            "resize must not let reflowed heap rows under-count"
        );
    }

    #[test]
    fn erased_heap_row_scrolls_into_history_as_base_only() {
        let mut term = Terminal::new(10, 2, 100).unwrap();
        term.preserve_erased_screen = false;
        feed(&mut term, b"\x1b]8;;https://example.com\x1b\\abc\x1b]8;;\x1b\\\r\n");
        feed(&mut term, b"\x1b[2J");
        feed(&mut term, b"x\r\ny\r\nz\r\n");
        assert!(!term.screen().history.is_empty());
        assert_eq!(
            term.screen().history_bytes_for_test(),
            history_base(&term),
            "a fully-erased heap row must count base-only once mark_blank clears the flag"
        );
    }
}
