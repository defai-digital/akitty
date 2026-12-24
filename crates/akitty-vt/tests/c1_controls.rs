//! Repros for C1 controls swallowed by the UTF-8 continuation heuristic.
//! These assert the behavior the parser already implements for a bare C1 ST / CSI
//! and for a valid UTF-8 scalar that happens to contain the byte 0x9C.

use akitty_vt::parser::{Action, Csi, Parser, StringKind, Terminator};
use akitty_vt::{Event, Terminal};

fn parse(parts: &[&[u8]]) -> Vec<Action> {
    let mut parser = Parser::default();
    let mut actions = Vec::new();
    for bytes in parts {
        parser.feed(bytes, |action| actions.push(action));
    }
    actions
}

fn prints(actions: &[Action]) -> String {
    actions.iter().filter_map(|action| match action {
        Action::Print(ch) => Some(*ch),
        _ => None,
    }).collect()
}

fn strings(actions: &[Action]) -> Vec<(StringKind, Vec<u8>, Terminator)> {
    actions.iter().filter_map(|action| match action {
        Action::String { kind, payload, terminator } => Some((*kind, payload.clone(), *terminator)),
        _ => None,
    }).collect()
}

#[test]
fn valid_utf8_whose_last_byte_is_st_stays_inside_the_string() {
    // U+261C is E2 98 9C. The 0x9C is a real continuation, so BEL is the terminator.
    let actions = parse(&[b"\x1b]2;\xe2\x98\x9c\x07NEXT"]);
    let found = strings(&actions);
    assert_eq!(found.len(), 1, "{actions:?}");
    assert_eq!(found[0].0, StringKind::Osc);
    assert_eq!(found[0].1, b"2;\xe2\x98\x9c");
    assert_eq!(found[0].2, Terminator::Bell);
    assert_eq!(prints(&actions), "NEXT");

    // C2 9C is U+009C, a well-formed two-byte scalar. 0x9C must not end the string.
    let actions = parse(&[b"\x1b]2;\xc2\x9c\x07NEXT"]);
    let found = strings(&actions);
    assert_eq!(found[0].1, b"2;\xc2\x9c");
    assert_eq!(found[0].2, Terminator::Bell);
    assert_eq!(prints(&actions), "NEXT");

    // ED 9C 80 is U+D700. 0x9C is a legal second byte of that scalar.
    let actions = parse(&[b"\x1b]2;\xed\x9c\x80\x07NEXT"]);
    let found = strings(&actions);
    assert_eq!(found[0].1, b"2;\xed\x9c\x80");
    assert_eq!(found[0].2, Terminator::Bell);

    // A bare C1 ST still ends the string. This is the control the bug below breaks.
    let actions = parse(&[b"\x1b]2;title\x9cVISIBLE"]);
    let found = strings(&actions);
    assert_eq!(found.len(), 1, "{actions:?}");
    assert_eq!(found[0].1, b"2;title");
    assert_eq!(found[0].2, Terminator::St);
    assert_eq!(prints(&actions), "VISIBLE");
}

#[test]
fn illegal_utf8_lead_does_not_swallow_c1_string_terminator() {
    // E0 must be followed by A0–BF. 0x9C is not a continuation of E0, and it is C1 ST.
    // F4 must be followed by 80–8F. 0x9C is not a continuation of F4 either.
    for lead in [0xe0u8, 0xf4] {
        let mut bytes = b"\x1b]2;title".to_vec();
        bytes.push(lead);
        bytes.extend_from_slice(b"\x9cVISIBLE");
        let actions = parse(&[&bytes]);
        let found = strings(&actions);
        assert_eq!(found.len(), 1, "lead {lead:#x}: {actions:?}");
        assert_eq!(found[0].0, StringKind::Osc);
        assert_eq!(found[0].2, Terminator::St, "lead {lead:#x}: {actions:?}");
        assert!(
            found[0].1.starts_with(b"2;title") && !found[0].1.windows(7).any(|window| window == b"VISIBLE"),
            "lead {lead:#x} payload swallowed the text after ST: {:?}",
            found[0].1
        );
        assert_eq!(prints(&actions), "VISIBLE", "lead {lead:#x}: {actions:?}");
    }

    // The same sequence split after the illegal lead. Remaining-count must not
    // survive the chunk boundary as a reason to eat ST.
    let actions = parse(&[b"\x1b]2;title\xe0", b"\x9cVISIBLE"]);
    let found = strings(&actions);
    assert_eq!(found.len(), 1, "{actions:?}");
    assert_eq!(found[0].2, Terminator::St, "{actions:?}");
    assert!(!found[0].1.windows(7).any(|window| window == b"VISIBLE"), "{:?}", found[0].1);
    assert_eq!(prints(&actions), "VISIBLE");

    // A later BEL must not be what finally closes a string that already contained
    // the following text. ST should have closed it first.
    let actions = parse(&[b"\x1b]2;title\xe0\x9cVISIBLE\x07"]);
    let found = strings(&actions);
    assert!(
        found.iter().any(|(_, payload, terminator)| {
            *terminator == Terminator::St && !payload.windows(7).any(|window| window == b"VISIBLE")
        }),
        "{actions:?}"
    );
    assert_eq!(prints(&actions), "VISIBLE");
}

#[test]
fn illegal_utf8_lead_does_not_put_the_following_text_in_the_window_title() {
    // End-to-end: OSC 2 closed by an illegal E0 + C1 ST, then a BEL that would
    // close the string only if ST was eaten.
    let mut term = Terminal::new(80, 24, 0).unwrap();
    term.feed(b"\x1b]2;title\xe0\x9cVISIBLE\x07", 0, |_| {});
    assert!(
        !term.title.contains("VISIBLE"),
        "title absorbed text after C1 ST: {:?}",
        term.title
    );
    let row = term.screen().rows[0].text();
    assert!(row.contains("VISIBLE"), "screen missed text after C1 ST: {row:?}");

    // The same title terminated by a bare C1 ST (no illegal lead) is the control.
    let mut term = Terminal::new(80, 24, 0).unwrap();
    term.feed(b"\x1b]2;title\x9cVISIBLE", 0, |_| {});
    assert_eq!(term.title, "title");
    assert!(term.screen().rows[0].text().contains("VISIBLE"));
}

#[test]
fn illegal_utf8_lead_does_not_swallow_c1_csi() {
    // E0 requires a second byte in A0–BF. 0x9B is C1 CSI and is not that byte.
    // Bare C1 CSI must answer a cursor report; the illegal lead must not eat it.
    // `\xf0\x80\x80\x80` can stay a single U+FFFD: 0x80 is a no-op C1, so
    // rejecting it and reprocessing still prints one replacement.
    let mut parser = Parser::default();
    let mut actions = Vec::new();
    parser.feed(b"\xe0\x9b6n", |action| actions.push(action));
    assert!(
        actions.iter().any(|action| matches!(
            action,
            Action::Csi(Csi { prefix: None, final_byte: b'n', .. })
        )),
        "C1 CSI was eaten: {actions:?}"
    );
    assert!(prints(&actions).contains('\u{fffd}'), "{actions:?}");
    assert!(!prints(&actions).contains('['), "CSI bytes were printed: {actions:?}");

    let mut term = Terminal::new(80, 24, 0).unwrap();
    let mut replies = Vec::new();
    term.feed(b"\xe0\x9b6n", 0, |event| {
        if let Event::Reply(bytes) = event {
            replies.push(bytes);
        }
    });
    assert_eq!(replies, vec![b"\x1b[1;2R".to_vec()], "no cursor report after U+FFFD: {replies:?}");

    let mut term = Terminal::new(80, 24, 0).unwrap();
    let mut replies = Vec::new();
    term.feed(b"\x9b6n", 0, |event| {
        if let Event::Reply(bytes) = event {
            replies.push(bytes);
        }
    });
    assert_eq!(replies, vec![b"\x1b[1;1R".to_vec()]);
}
