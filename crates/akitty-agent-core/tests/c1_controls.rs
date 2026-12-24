//! Repros for the chrome OSC filter ignoring C1 ST (0x9C).
//! The VT parser treats 0x9C as a string terminator. This filter runs first.

use akitty_agent_core::chrome::{Filter, Segment};

fn describe(segments: Vec<Segment>) -> Vec<(u8, Vec<u8>)> {
    segments.into_iter().map(|segment| match segment {
        Segment::Pass(bytes) => (0, bytes),
        Segment::Document(bytes) => (1, bytes),
        Segment::Shell(bytes) => (2, bytes),
        Segment::ProgramStatus(bytes) => (3, bytes),
    }).collect()
}

fn passed(segments: Vec<Segment>) -> Vec<u8> {
    segments.into_iter().flat_map(|segment| match segment {
        Segment::Pass(bytes) => bytes,
        _ => Vec::new(),
    }).collect()
}

#[test]
fn bel_still_ends_an_intercepted_osc() {
    let mut filter = Filter::default();
    let segments = describe(filter.feed(b"\x1b]133;A\x07PROMPT"));
    assert_eq!(segments, vec![(2, b"133;A".to_vec()), (0, b"PROMPT".to_vec())]);
    assert!(filter.is_ground());
}

#[test]
fn c1_st_ends_an_intercepted_osc_and_releases_the_following_text() {
    // OSC 133 is shell integration. 0x9C is C1 ST, the same terminator the VT
    // parser accepts. PROMPT must not stay inside the OSC body.
    let mut filter = Filter::default();
    let segments = describe(filter.feed(b"\x1b]133;A\x9cPROMPT"));
    assert_eq!(
        segments,
        vec![(2, b"133;A".to_vec()), (0, b"PROMPT".to_vec())],
        "C1 ST did not end the intercepted OSC"
    );
    assert!(filter.is_ground(), "filter stayed inside the OSC after C1 ST");

    // The same split across chunks.
    let mut filter = Filter::default();
    let mut segments = describe(filter.feed(b"\x1b]133;A\x9c"));
    segments.extend(describe(filter.feed(b"PROMPT")));
    let mut merged: Vec<(u8, Vec<u8>)> = Vec::new();
    for (kind, bytes) in segments {
        if kind == 0 && merged.last().is_some_and(|(prev, _)| *prev == 0) {
            merged.last_mut().unwrap().1.extend(bytes);
        } else {
            merged.push((kind, bytes));
        }
    }
    assert_eq!(merged, vec![(2, b"133;A".to_vec()), (0, b"PROMPT".to_vec())]);
    assert!(filter.is_ground());
}

#[test]
fn c1_st_ends_a_forwarded_osc_so_later_output_is_not_discarded() {
    // OSC 2 is forwarded to the parser, which honors bare 0x9C. The filter must
    // leave the OSC too. Otherwise it stays in Forward, and after
    // MAX_FORWARDED_OSC body bytes it injects CAN and drops everything until BEL.
    let mut filter = Filter::default();
    let head = passed(filter.feed(b"\x1b]2;title\x9c"));
    assert_eq!(head, b"\x1b]2;title\x9c");
    assert!(filter.is_ground(), "forwarded OSC stayed open after C1 ST");

    let mut body = vec![b'A'; 131_072];
    body.extend_from_slice(b"TAIL");
    let rest = passed(filter.feed(&body));
    assert!(
        rest.windows(4).any(|window| window == b"TAIL"),
        "text after a C1-ST-terminated OSC was discarded, tail {:?}",
        &rest[rest.len().saturating_sub(16)..]
    );
    assert!(!rest.contains(&0x18), "CAN was injected into output after C1 ST");
}


#[test]
fn utf8_continuation_bytes_do_not_end_an_intercepted_osc() {
    let mut filter = Filter::default();
    let segments = describe(filter.feed("\x1b]133;A☜\x07PROMPT".as_bytes()));
    assert_eq!(segments, vec![(2, "133;A☜".as_bytes().to_vec()), (0, b"PROMPT".to_vec())]);
    assert!(filter.is_ground());

    let mut filter = Filter::default();
    let segments = describe(filter.feed(b"\x1b]133;A\xe2\x98\x9c\x9cPROMPT"));
    assert_eq!(segments, vec![(2, "133;A☜".as_bytes().to_vec()), (0, b"PROMPT".to_vec())]);
    assert!(filter.is_ground());
}
