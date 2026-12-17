//! Test-only esctest2 driver. Its only screen is a new, private VT instance.
//! This example is never linked into the app, native ABI or Web engine.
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
}

impl Probe {
    fn new() -> Self {
        Self {
            vt: Terminal::new(80, 25, 0).expect("test dimensions"),
            parser: Parser::default(),
            answered: 0,
            unsupported: 0,
        }
    }

    fn feed(&mut self, input: &[u8], now_ms: u64) -> io::Result<Vec<u8>> {
        let mut replies = Vec::new();
        let mut overflow = false;
        // A query sees the screen at its final byte, even if another edit arrived
        // in the same read. The parser handles framing and split control strings.
        for segment in input.split_inclusive(|&b| b == b'y') {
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
                if let Action::Csi(csi) = action
                    && csi.prefix.is_none() && csi.intermediates == b"*" && csi.final_byte == b'y'
                {
                    if let Some(sum) = checksum(&self.vt, &csi) {
                        let id = csi.value(0, 0);
                        write!(replies, "\x1bP{id}!~{sum:04X}\x1b\\").expect("writing to a vector");
                        self.answered += 1;
                    } else {
                        self.unsupported += 1;
                    }
                }
            });
            if overflow || replies.len() > REPLY_LIMIT {
                return Err(io::Error::other("test reply budget exceeded"));
            }
        }
        Ok(replies)
    }
}

// The suite's xterm #334 setting counts blanks as spaces and ignores
// attributes. Use the VT's actual cells, without consulting test expectations.
fn checksum(vt: &Terminal, csi: &Csi) -> Option<u16> {
    let screen = vt.screen();
    if csi.params.len() != 6 || csi.params.iter().any(|p| p.len() != 1)
        || csi.value(1, 0) > 1 || vt.sync_deadline().is_some()
    {
        return None;
    }
    let (region, columns) = vt.addressing_area();
    let [top, left, bottom, right] = [2, 3, 4, 5].map(|i| usize::from(csi.value(i, 0)));
    if top == 0 || left == 0 || top > bottom || left > right || bottom > region.len() || right > columns.len() {
        return None;
    }
    let mut sum = 0u16;
    for row in screen.rows.range(region.start + top - 1..region.start + bottom) {
        for cell in &row.cells[columns.start + left - 1..columns.start + right] {
            if cell.width() != 0 {
                for ch in std::iter::once(cell.ch).chain(cell.combining().iter().copied()).nfc() {
                    sum = sum.wrapping_add(ch as u16);
                }
            }
        }
    }
    Some(sum)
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
    eprintln!("{}", serde_json::json!({"answered": probe.answered, "unsupported": probe.unsupported}));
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
    fn production_terminal_does_not_answer_screen_checksums() {
        let mut vt = Terminal::new(80, 25, 0).unwrap();
        vt.feed(b"hello\x1b[1;1;1;1;1;5*y", 0, |event| {
            assert!(!matches!(event, Event::Reply(_)));
        });
    }
}
