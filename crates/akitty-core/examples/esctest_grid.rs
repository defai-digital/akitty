//! Test-only esctest2 driver. Its only screen is a new, private VT instance.
//! This example is never linked into the app, native ABI or Web engine.
use akitty_vt::cell::{self, Cell, Color};
use akitty_vt::parser::{Action, Csi, Parser};
use akitty_vt::{Event, Terminal};
use std::io::{self, Read, Write};
use std::time::Instant;
use unicode_normalization::UnicodeNormalization;

const REPLY_LIMIT: usize = 64 * 1024;

struct Probe {
    vt: Terminal,
    parser: Parser,
    answered: u64,
    unsupported: u64,
    style_answered: u64,
    style_unsupported: u64,
}

impl Probe {
    fn new() -> Self {
        Self {
            vt: Terminal::new(80, 25, 0).expect("test dimensions"),
            parser: Parser::default(),
            answered: 0,
            unsupported: 0,
            style_answered: 0,
            style_unsupported: 0,
        }
    }

    fn feed(&mut self, input: &[u8], now_ms: u64) -> io::Result<Vec<u8>> {
        let mut replies = Vec::new();
        let mut overflow = false;
        // A query sees the screen at its final byte, even if another edit arrived
        // in the same read. The parser handles framing and split control strings.
        for segment in input.split_inclusive(|&b| matches!(b, b'y' | b'|')) {
            self.vt.feed(segment, now_ms, |event| {
                if let Event::Reply(reply) = event {
                    if replies.len() + reply.len() > REPLY_LIMIT {
                        overflow = true;
                    } else {
                        replies.extend_from_slice(&reply);
                    }
                }
            });
            self.parser.feed(segment, |action| {
                let Action::Csi(csi) = action else { return };
                if csi.prefix.is_some() { return; }
                match (csi.intermediates.as_slice(), csi.final_byte) {
                    (b"*", b'y') => {
                        if let Some(sum) = checksum(&self.vt, &csi) {
                            let id = csi.value(0, 0);
                            write!(replies, "\x1bP{id}!~{sum:04X}\x1b\\").expect("writing to a vector");
                            self.answered += 1;
                        } else {
                            self.unsupported += 1;
                        }
                    }
                    (b"#", b'|') => {
                        if let Some(style) = common_style(&self.vt, &csi) {
                            replies.extend_from_slice(style.as_bytes());
                            self.style_answered += 1;
                        } else {
                            self.style_unsupported += 1;
                        }
                    }
                    _ => {}
                }
            });
            if overflow || replies.len() > REPLY_LIMIT {
                return Err(io::Error::other("test reply budget exceeded"));
            }
        }
        Ok(replies)
    }
}

fn rectangle<'a>(vt: &'a Terminal, csi: &Csi, offset: usize) -> Option<impl Iterator<Item = &'a Cell>> {
    if csi.params.len() != offset + 4 || csi.params.iter().any(|p| p.len() != 1) || vt.sync_deadline().is_some() {
        return None;
    }
    let (region, columns) = vt.addressing_area();
    let [top, left, bottom, right] = [0, 1, 2, 3].map(|i| usize::from(csi.value(offset + i, 0)));
    if top == 0 || left == 0 || top > bottom || left > right || bottom > region.len() || right > columns.len() {
        return None;
    }
    Some(vt.screen().rows.range(region.start + top - 1..region.start + bottom)
        .flat_map(move |row| &row.cells[columns.start + left - 1..columns.start + right]))
}

// The suite's xterm #334 setting counts blanks as spaces and ignores
// attributes. Use the VT's actual cells, without consulting test expectations.
fn checksum(vt: &Terminal, csi: &Csi) -> Option<u16> {
    if csi.value(1, 0) > 1 { return None; }
    let mut sum = 0u16;
    for cell in rectangle(vt, csi, 2)? {
        if cell.width() != 0 {
            for ch in std::iter::once(cell.ch).chain(cell.combining().iter().copied()).nfc() {
                sum = sum.wrapping_add(ch as u16);
            }
        }
    }
    Some(sum)
}

// XTREPORTSGR describes the intersection of the selected cells' graphic
// rendition. Query stored values, without applying a renderer's theme.
fn common_style(vt: &Terminal, csi: &Csi) -> Option<String> {
    let mut cells = rectangle(vt, csi, 0)?;
    let mut common = cells.next()?.style();
    for cell in cells {
        let style = cell.style();
        common.attrs &= style.attrs;
        if common.underline != style.underline { common.underline = 0; }
        if common.fg != style.fg { common.fg = Color::Foreground; }
        if common.bg != style.bg { common.bg = Color::Background; }
    }
    let mut codes = vec!["0".to_owned()];
    for (flag, code) in [(cell::BOLD, 1), (0, 4), (cell::BLINK, 5), (cell::INVERSE, 7),
                         (cell::INVISIBLE, 8), (cell::FAINT, 2), (cell::ITALIC, 3), (cell::STRIKE, 9)] {
        if common.attrs & flag != 0 || (code == 4 && common.underline == 1) { codes.push(code.to_string()); }
    }
    if common.underline == 2 { codes.push("21".to_owned()); }
    for (color, base) in [(common.fg, 30u16), (common.bg, 40)] {
        match color {
            Color::Indexed(n @ 0..=7) => codes.push((base + u16::from(n)).to_string()),
            Color::Indexed(n @ 8..=15) => codes.push((base + 60 + u16::from(n - 8)).to_string()),
            Color::Indexed(n) => codes.push(format!("{}:5:{n}", base + 8)),
            Color::Rgb([r, g, b]) => codes.push(format!("{}:2::{r}:{g}:{b}", base + 8)),
            _ => {}
        }
    }
    Some(format!("\x1b[{}m", codes.join(";")))
}

fn main() -> io::Result<()> {
    if std::env::args().nth(1).as_deref() != Some("--private-pty") {
        return Err(io::Error::other("use scripts/qualify-esctest.py --grid"));
    }
    let mut probe = Probe::new();
    let start = Instant::now();
    let mut master = io::stdin().lock();
    let mut writer = io::stdout().lock();
    let mut bytes = [0; 4096];
    loop {
        let n = match master.read(&mut bytes) {
            Ok(0) => break,
            Ok(n) => n,
            Err(err) if err.raw_os_error() == Some(libc::EIO) => break,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        };
        let replies = probe.feed(&bytes[..n], start.elapsed().as_millis() as u64)?;
        writer.write_all(&replies)?;
        writer.flush()?;
    }
    eprintln!("{}", serde_json::json!({
        "answered": probe.answered, "unsupported": probe.unsupported,
        "style_answered": probe.style_answered, "style_unsupported": probe.style_unsupported,
    }));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn independent_of_fragments_and_later_edits() {
        let input = b"\x1b[2G\x1b[1mAB\x1b[5;1;1;1;1;3*y\x1b[6n\r\x1b[2K\x1b[8;0;1;2;1;2*y";
        for n in 1..=input.len() {
            let mut probe = Probe::new();
            let mut replies = Vec::new();
            for part in input.chunks(n) {
                replies.extend(probe.feed(part, 0).unwrap());
            }
            assert_eq!(replies, b"\x1bP5!~00A3\x1b\\\x1b[1;4R\x1bP8!~0020\x1b\\");
            assert_eq!((probe.answered, probe.unsupported), (2, 0));
        }
    }

    #[test]
    fn only_reads_real_cells_on_the_active_screen() {
        let mut probe = Probe::new();
        let input = "界e\u{301}\x1b[1;1;1;1;1;1*y\x1b[2;1;1;2;1;2*y\x1b[3;1;1;3;1;3*y";
        assert_eq!(probe.feed(input.as_bytes(), 0).unwrap(),
                   b"\x1bP1!~754C\x1b\\\x1bP2!~0000\x1b\\\x1bP3!~00E9\x1b\\");
        let input = b"\x1b[?1049h\x1b[4;13r\x1b[?6h+\x1b[1;1;1;1;1;1*y\x1b[?6l\x1b[2;1;1;1;1;1*y";
        assert_eq!(probe.feed(input, 0).unwrap(), b"\x1bP1!~002B\x1b\\\x1bP2!~0020\x1b\\");
    }

    #[test]
    fn skips_unavailable_cells_and_unrelated_controls() {
        let mut probe = Probe::new();
        let ignored = b"\x1b]2;[1;1;1;1;1;1*y\x07\x1b[?1;1;1;1;1;1*y\x1b[1;1;1;1;1;1y";
        assert!(probe.feed(ignored, 0).unwrap().is_empty());
        assert_eq!((probe.answered, probe.unsupported), (0, 0));
        for params in ["1;2;1;1;1;1", "1;1;0;1;1;1", "1;1;1;1;26;1", "1;1;1;1;1;81",
                       "1;1;2;1;1;1", "1;1;1;2;1;1", "1;1;1:1;1;1;1", "1;1"] {
            assert!(probe.feed(format!("\x1b[{params}*y").as_bytes(), 0).unwrap().is_empty());
        }
        let lr = b"\x1b[?69h\x1b[2;9s\x1b[?6h*\x1b[1;1;1;1;1;9*y";
        assert!(probe.feed(lr, 0).unwrap().is_empty());
        assert_eq!(probe.feed(b"\x1b[1;1;1;1;1;1*y", 0).unwrap(), b"\x1bP1!~002A\x1b\\");
        assert_eq!((probe.answered, probe.unsupported), (1, 9));
    }

    #[test]
    fn reports_intersected_style_and_color_before_later_edits() {
        let input = b"\x1b[1;4;38;2;1;2;3;48;5;155mA\x1b[22;49mB\x1b[1;1;1;1#|\x1b[1;1;1;2#|\x1b[2J\x1b[1;1;1;1#|";
        for size in 1..=input.len() {
            let mut probe = Probe::new();
            let mut replies = Vec::new();
            for part in input.chunks(size) {
                replies.extend(probe.feed(part, 0).unwrap());
            }
            assert_eq!(replies, b"\x1b[0;1;4;38:2::1:2:3;48:5:155m\x1b[0;4;38:2::1:2:3m\x1b[0m");
            assert_eq!((probe.style_answered, probe.style_unsupported), (3, 0));
            assert!(probe.feed(b"\x1b[1;1;1;81#|\x1b[1;3;1;2#|", 0).unwrap().is_empty());
            assert_eq!(probe.style_unsupported, 2);
        }
    }

    #[test]
    fn production_terminal_does_not_answer_screen_queries() {
        let mut vt = Terminal::new(80, 25, 0).unwrap();
        vt.feed(b"hello\x1b[1;1;1;1;1;5*y\x1b[1;1;1;5#|", 0, |event| {
            assert!(!matches!(event, Event::Reply(_)));
        });
    }
}
