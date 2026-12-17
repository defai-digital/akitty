//! Authored protocol fixtures are executed against native Rust and the actual
//! browser WASM binary (scripts/test-vt-wasm.ts), including byte segmentation.
use akitty_vt::{Event, Terminal};
use serde_json::Value;

#[test]
fn shared_protocol_contracts() {
    let fixtures: Vec<Value> = serde_json::from_str(include_str!("fixtures/streams.json")).unwrap();
    for fixture in fixtures {
        let input = if let Some(bytes) = fixture["input_bytes"].as_array() {
            bytes.iter().map(|b| u8::try_from(b.as_u64().unwrap()).unwrap()).collect::<Vec<_>>()
        } else {
            fixture["input"].as_str().unwrap().as_bytes().to_vec()
        };
        for split in 0..=input.len() {
            let mut term = Terminal::new(
                fixture["cols"].as_u64().unwrap() as usize,
                fixture["rows"].as_u64().unwrap() as usize,
                fixture["history_limit"].as_u64().unwrap() as usize,
            )
            .unwrap();
            term.enable_grapheme_support(fixture["graphemes"].as_bool().unwrap_or(false));
            let mut replies = Vec::new();
            for chunk in [&input[..split], &input[split..]] {
                term.feed(chunk, 0, |event| {
                    if let Event::Reply(bytes) = event {
                        replies.extend(bytes);
                    }
                });
            }
            if let Some(expected) = fixture.get("attributes") {
                let reverse = if term.modes.reverse_video { akitty_vt::cell::INVERSE } else { 0 };
                let attributes: Vec<Vec<_>> = term.screen().rows.iter().map(|row| {
                    row.cells.iter().map(|cell| {
                        let style = cell.style();
                        u32::from(style.attrs ^ reverse) | (u32::from(style.underline) << 8)
                    }).collect()
                }).collect();
                assert_eq!(serde_json::json!(attributes), *expected, "{} split {split}", fixture["name"]);
            }
            let lines: Vec<_> = term.screen().rows.iter().map(|row| row.text()).collect();
            assert_eq!(
                serde_json::json!(lines),
                fixture["lines"],
                "{} split {split}",
                fixture["name"]
            );
            assert_eq!(
                serde_json::json!([term.cursor().col, term.cursor().row]),
                fixture["cursor"],
                "{} split {split}",
                fixture["name"]
            );
            assert_eq!(
                String::from_utf8(replies).unwrap(),
                fixture["replies"].as_str().unwrap(),
                "{} split {split}",
                fixture["name"]
            );
            assert_eq!(
                term.screen().history.len() as u64,
                fixture["history"].as_u64().unwrap(),
                "{} split {split}",
                fixture["name"]
            );
        }
    }
}

#[test]
fn random_edits_resizes_and_screen_switches_preserve_grid_invariants() {
    exercise_grid(&[]);
}

#[test]
fn column_margins_with_resizes_and_styled_wide_cells_preserve_grid_invariants() {
    exercise_grid(&[
        "\x1b[?69h\x1b[2;5s", "\x1b[?69h\x1b[3;8s", "\x1b[?69l", "\x1b[;3s",
        "\x1b[?6;69h\x1b[4;8s", "\x1b[>1;4e", "\x1b[1;4H", "\x1b[?1045h\x1b[65535D",
        "\x1b[38;5;24m界", "\x1b[48;2;9;8;7m好", "\x1b[0m", "\x1b[1;6H",
        "\x1b]8;;https://example.org/\x1b\\語", "\x1b]8;;\x1b\\", "\x1b6", "\x1b9",
        "\x1b[!p", "\x1b[2;4H\x1b[3P", "\x1b[3;4H\x1b[3@", "\x1b[?45h",
    ]);
}

#[test]
fn rectangular_edits_with_resizing_and_both_screens_preserve_grid_invariants() {
    exercise_grid(&[
        "\x1b[?69h\x1b[2;6s", "\x1b[?69l", "\x1b[1;3H", "\x1b[3;4H",
        "\x1b[48;2;9;8;7m好", "\x1b]8;;https://example.org/\x1b\\語", "\x1b[m\x1b]8;;\x1b\\",
        "\x1b['~", "\x1b[2'}", "\x1b[1;1;4;5;1;2;2;1$v", "\x1b[2;2;;;1;1;1;1$v",
        "\x1b[65;1;1;6;3$x", "\x1b[3;2;4;6$z", "\x1b[1;1;2;8;;65535;65535$v",
    ]);
}

#[test]
fn field_protection_with_mixed_erase_and_reflow_preserves_grid_invariants() {
    exercise_grid(&[
        "\x1b[1\"q", "\x1b[0\"q", "\x1bV", "\x1bW", "\x1b[?J", "\x1b[?1J", "\x1b[?2J",
        "\x1b[?K", "\x1b[?1K", "\x1b[?2K", "\x1b[?69h\x1b[3;8s", "\x1b[?69l",
        "\x1b[1;2;3;5${", "\x1b[85;1;1;2;2$x", "\x1b[1;1;4;4;1;1;2;1$v", "\x1b[1;2;4;7$z",
        "\x1b[38;2;9;8;7m好", "\x1b[48;2;9;8;7m界", "\x1b]8;;https://example.org/\x1b\\語",
        "\x1b[m\x1b]8;;\x1b\\", "\x1b['~", "\x1b[2'}", "\x1b[!p",
    ]);
}

#[test]
fn attribute_changes_keep_wide_glyphs_in_sync_through_edits_and_resizes() {
    exercise_grid(&[
        "\x1b[?69h\x1b[2;6s", "\x1b[?69l", "\x1b[1;3H", "\x1b[3;4H",
        "\x1b[2*x", "\x1b[1*x", "\x1b[*x", "\x1b[1;3;4;7;1;4;5;7;8$r",
        "\x1b[2;1;4;5$t", "\x1b[;;;;25;22;24;27;28$r", "\x1b[2;4;2;4;1;7$t",
        "\x1b[38;2;9;8;7m好", "\x1b[48;2;9;8;7m界", "\x1b]8;;https://example.org/\x1b\\語",
        "\x1b[m\x1b]8;;\x1b\\", "\x1b[1\"q", "\x1b[2\"q", "\x1b[?K", "\x1b[!p",
    ]);
}

fn exercise_grid(extra: &[&str]) {
    let commands = [
        "x",
        "中",
        "😀",
        "e\u{301}",
        "\x1b[?2027h",
        "\x1b[?2027l",
        "👩🏽‍💻",
        "🇯🇵",
        "❤️",
        "\r",
        "\n",
        "\x08",
        "\t",
        "\x1b[2@",
        "\x1b[2P",
        "\x1b[2X",
        "\x1b[2J",
        "\x1b[3J",
        "\x1b[2K",
        "\x1b[2L",
        "\x1b[2M",
        "\x1b[3S",
        "\x1b[3T",
        "\x1b[H",
        "\x1b[99;99H",
        "\x1b[2;4r",
        "\x1b[r",
        "\x1b[?1049h",
        "\x1b[?1049l",
        "\x1b[?6h",
        "\x1b[?6l",
        "\x1b[?7h",
        "\x1b[?7l",
        "\x1b7",
        "\x1b8",
        "\x1b[4h",
        "\x1b[4l",
        "\x1b[0;0r",
        "\x1b[3;3r",
        "\x1bc",
    ];
    let commands = [commands.as_slice(), extra].concat();
    for seed in [
        0x5a17_c301_u32,
        1,
        42,
        0xdead_beef,
        0x1234_5678,
        0xffff_ffff,
    ] {
        let mut term = Terminal::new(12, 6, 10).unwrap();
        term.enable_grapheme_support(true);
        let mut random = seed;
        for index in 0..10_000 {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            if random.is_multiple_of(19) {
                term.resize(
                    1 + random as usize % 25,
                    1 + (random >> 8) as usize % 10,
                    |_| {},
                )
                .unwrap();
            } else {
                term.feed(
                    commands[random as usize % commands.len()].as_bytes(),
                    index,
                    |_| {},
                );
            }
            assert!(
                term.cursor().row < term.rows() && term.cursor().col < term.cols(),
                "step {index}"
            );
            for alternate in [false, true] {
                let screen = term.screen_for(alternate);
                assert!(
                    screen.cursor.position.row < term.rows()
                        && screen.cursor.position.col < term.cols()
                );
                assert!(
                    screen.saved_cursor.position.row < term.rows()
                        && screen.saved_cursor.position.col < term.cols()
                );
                assert!(screen.offset <= screen.history.len());
                assert!(
                    screen.region.start < screen.region.end && screen.region.end <= term.rows(),
                    "step {index}"
                );
                assert!(screen.history.len() <= 10);
                let mut identities = std::collections::HashSet::new();
                for row in screen.history.iter().chain(&screen.rows) {
                    assert!(identities.insert(row.id));
                    assert_eq!(row.cells.len(), term.cols(), "step {index}");
                    for (col, cell) in row.cells.iter().enumerate() {
                        if cell.width() == 0 {
                            assert!(
                                col > 0 && row.cells[col - 1].width() == 2,
                                "orphan trail step {index} col {col}"
                            );
                            // `Cell::spacer` promises the trailing column shares its lead's presentation
                            // and hyperlink. A shift that adopts a foreign spacer keeps valid widths, so
                            // only these checks can see it.
                            let lead = &row.cells[col - 1];
                            assert_eq!(cell.style(), lead.style(), "trail presentation step {index} col {col}");
                            assert_eq!(cell.link_id(), lead.link_id(), "trail link step {index} col {col}");
                            assert!(!cell.written(), "trail must not be written step {index} col {col}");
                            assert_eq!(cell.combining_len(), 0, "trail must carry no marks step {index} col {col}");
                        }
                        if cell.width() == 2 {
                            assert!(
                                col + 1 < term.cols() && row.cells[col + 1].width() == 0,
                                "orphan lead step {index} col {col}"
                            );
                        }
                        assert!(cell.combining_len() <= akitty_vt::cell::MAX_COMBINING);
                    }
                }
            }
        }
    }
}
