use serde::Serialize;
use serde_json::{Value, json};
use unicode_normalization::UnicodeNormalization;

const MAX_QUERY_BYTES: usize = 512;
const MAX_QUERY_CHARS: usize = 128;

#[derive(Serialize)]
struct Command {
    id: &'static str,
    title: &'static str,
    shortcut: &'static str,
    keywords: &'static [&'static str],
}

const COMMANDS: &[Command] = &[
    Command { id: "new-window", title: "New Window", shortcut: "⌘N", keywords: &["terminal", "shell"] },
    Command { id: "new-tab", title: "New Tab", shortcut: "⌘T", keywords: &["terminal", "shell"] },
    Command { id: "split", title: "Split Pane", shortcut: "⌘D", keywords: &["vertical", "side by side"] },
    Command { id: "close-pane", title: "Close Pane", shortcut: "⌘W", keywords: &["close", "shell"] },
    Command { id: "copy", title: "Copy Selection", shortcut: "⌘C", keywords: &["clipboard", "shell"] },
    Command { id: "paste", title: "Paste Text", shortcut: "⌘V", keywords: &["clipboard"] },
    Command { id: "find", title: "Find in Scrollback", shortcut: "⌘F", keywords: &["search", "history"] },
    Command { id: "find-next", title: "Find Next", shortcut: "⌘G", keywords: &["search", "next"] },
    Command { id: "find-previous", title: "Find Previous", shortcut: "⌘⇧G", keywords: &["search", "previous"] },
    Command { id: "find-all", title: "Find in All Terminals", shortcut: "⌥⌘F", keywords: &["search", "all", "tabs", "windows"] },
    Command { id: "font-increase", title: "Increase Font Size", shortcut: "⌘+", keywords: &["zoom", "larger"] },
    Command { id: "font-decrease", title: "Decrease Font Size", shortcut: "⌘−", keywords: &["zoom", "smaller"] },
    Command { id: "font-reset", title: "Reset Font Size", shortcut: "⌘0", keywords: &["zoom", "default"] },
    Command { id: "agent-overview", title: "Agent Overview", shortcut: "⌥⌘A", keywords: &["agents", "control", "reclaim", "sessions"] },
    Command { id: "next-tab", title: "Show Next Tab", shortcut: "⇧⌘]", keywords: &["tab", "switch", "right"] },
    Command { id: "previous-tab", title: "Show Previous Tab", shortcut: "⇧⌘[", keywords: &["tab", "switch", "left"] },
    Command { id: "move-tab-left", title: "Move Tab Left", shortcut: "", keywords: &["tab", "reorder", "earlier"] },
    Command { id: "move-tab-right", title: "Move Tab Right", shortcut: "", keywords: &["tab", "reorder", "later"] },
    Command { id: "next-pane", title: "Focus Next Pane", shortcut: "⌥⌘→", keywords: &["split", "pane", "switch", "right"] },
    Command { id: "previous-pane", title: "Focus Previous Pane", shortcut: "⌥⌘←", keywords: &["split", "pane", "switch", "left"] },
    Command { id: "restart-terminal", title: "Restart Terminal", shortcut: "⇧⌘R", keywords: &["reset", "relaunch", "shell"] },
    Command { id: "quick-terminal", title: "Toggle Quick Terminal", shortcut: "", keywords: &["dropdown", "hotkey", "global"] },
    Command { id: "settings", title: "Settings…", shortcut: "⌘,", keywords: &["preferences", "font", "theme", "colours", "colors", "profiles"] },
    Command { id: "sound-settings", title: "Sound Settings…", shortcut: "", keywords: &["bell", "beep", "alert", "audio", "mute", "silent", "quiet"] },
    Command { id: "save-layout", title: "Save Windows as Layout…", shortcut: "", keywords: &["workspace", "session", "restore"] },
    Command { id: "reclaim-control", title: "Reclaim Terminal Control", shortcut: "", keywords: &["agent", "lease", "input", "control"] },
    Command { id: "resume-agent", title: "Resume Agent Conversation", shortcut: "", keywords: &["agent", "conversation", "continue"] },
    Command { id: "agent-integrations", title: "Agent Integrations…", shortcut: "", keywords: &["agent", "hooks", "mcp", "setup", "install"] },
    Command { id: "agent-timeline", title: "Agent Event Timeline…", shortcut: "", keywords: &["agent", "events", "log", "history"] },
    Command { id: "check-updates", title: "Check for Updates…", shortcut: "", keywords: &["update", "version", "upgrade"] },
    Command { id: "toggle-full-screen", title: "Toggle Full Screen", shortcut: "⌃⌘F", keywords: &["fullscreen", "window", "maximize"] },
    Command { id: "remote-control", title: "Remote Control…", shortcut: "", keywords: &["phone", "mobile", "qr", "share", "tunnel", "share pane to remote control", "cloudflare"] },
    Command { id: "add-to-phone-share", title: "Add Pane to Remote Control", shortcut: "", keywords: &["phone", "share", "remote", "pane", "add pane to phone share"] },
    Command { id: "share-to-another-phone", title: "Share Pane to New Remote Control Session…", shortcut: "", keywords: &["phone", "share", "remote", "second", "qr", "share pane to another phone"] },
];

pub fn search(input: &str) -> Result<Value, String> {
    if input.len() > MAX_QUERY_BYTES { return Err("palette query exceeds 512 bytes".into()); }
    let needle = normalize(input).chars().take(MAX_QUERY_CHARS).collect::<Vec<_>>();
    if needle.is_empty() { return Ok(envelope(COMMANDS.iter().collect())); }
    let contiguous = needle.iter().collect::<String>();

    let mut ranked = Vec::new();
    for (index, command) in COMMANDS.iter().enumerate() {
        let searchable = format!("{} {} {}", command.title, command.id, command.keywords.join(" "));
        let haystack = normalize(&searchable);
        let (sparse, distance) = if let Some(offset) = haystack.find(&contiguous) {
            (false, offset)
        } else {
            let fields = std::iter::once(command.title)
                .chain(std::iter::once(command.id))
                .chain(command.keywords.iter().copied());
            let mut skipped = fields.filter_map(|field| {
                let field = normalize(field).chars().collect::<Vec<_>>();
                alignment_score(&needle, &field)
            }).min();
            let terms = contiguous.split_whitespace().collect::<Vec<_>>();
            if skipped.is_none() && terms.len() > 1 && terms.iter().all(|term| haystack.contains(term)) {
                skipped = alignment_score(&needle, &haystack.chars().collect::<Vec<_>>());
            }
            let Some(skipped) = skipped else { continue; };
            (true, skipped)
        };
        ranked.push(((sparse, distance, index), command));
    }
    ranked.sort_by_key(|(rank, _)| *rank);
    Ok(envelope(ranked.into_iter().map(|(_, command)| command).collect()))
}

fn envelope(commands: Vec<&Command>) -> Value {
    json!({"version": 1, "commands": commands})
}

fn normalize(input: &str) -> String {
    let line = input.chars().map(|character| match character {
        '\u{0000}'..='\u{001f}' | '\u{007f}'..='\u{009f}' | '\u{2028}' | '\u{2029}' => ' ',
        character => character,
    }).collect::<String>();
    line.trim().nfkc().flat_map(char::to_lowercase).collect()
}

/// Counts candidate characters skipped before an ordered query match. Characters
/// after the final matched character are free, so unrelated suffixes do not affect rank.
fn alignment_score(needle: &[char], haystack: &[char]) -> Option<usize> {
    const UNMATCHED: usize = usize::MAX;
    let mut previous = vec![0; haystack.len() + 1];
    for wanted in needle {
        let mut current = vec![UNMATCHED; haystack.len() + 1];
        for column in 1..=haystack.len() {
            if current[column - 1] != UNMATCHED { current[column] = current[column - 1] + 1; }
            if haystack[column - 1] == *wanted { current[column] = current[column].min(previous[column - 1]); }
        }
        previous = current;
    }
    previous.into_iter().min().filter(|score| *score != UNMATCHED)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(input: &str) -> Vec<String> {
        search(input).unwrap()["commands"].as_array().unwrap().iter()
            .map(|command| command["id"].as_str().unwrap().to_owned()).collect()
    }

    #[test]
    fn empty_query_returns_the_complete_catalog_in_declaration_order() {
        let result = search("").unwrap();
        assert_eq!(result["version"], 1);
        assert_eq!(result["commands"].as_array().unwrap().len(), 34);
        assert_eq!(ids("").first().map(String::as_str), Some("new-window"));
        assert_eq!(result["commands"][7]["shortcut"], "⌘G");
        assert_eq!(result["commands"][8]["shortcut"], "⌘⇧G");
        assert_eq!(result["commands"][9]["shortcut"], "⌥⌘F");
        assert_eq!(ids(""), ids(""));
    }

    #[test]
    fn contiguous_matches_outrank_ordered_character_alignment() {
        assert_eq!(ids("split").first().map(String::as_str), Some("split"));
        assert_eq!(ids("side").first().map(String::as_str), Some("split"));
        assert_eq!(ids("next").first().map(String::as_str), Some("find-next"));
        assert_eq!(ids("previous").first().map(String::as_str), Some("find-previous"));
        assert_eq!(ids("agent").first().map(String::as_str), Some("agent-overview"));
        assert_eq!(ids("reclaim").first().map(String::as_str), Some("reclaim-control"));
        assert!(ids("reclaim").contains(&"agent-overview".to_owned()));
        assert_eq!(ids("settings").first().map(String::as_str), Some("settings"));
        assert_eq!(ids("theme").first().map(String::as_str), Some("settings"));
        for query in ["sound", "bell", "beep", "alert", "mute", "silent"] {
            assert_eq!(ids(query).first().map(String::as_str), Some("sound-settings"), "{query}");
        }
        assert_eq!(ids("next pane").first().map(String::as_str), Some("next-pane"));
        assert_eq!(ids("bell"), ["sound-settings"]);
        assert_eq!(ids("side"), ["split"]);
        assert_eq!(ids("reorder"), ["move-tab-left", "move-tab-right"]);
        assert_eq!(ids("move tab right")[0], "move-tab-right");
        assert_eq!(ids("quick").first().map(String::as_str), Some("quick-terminal"));
        for (query, id) in [("sound mute", "sound-settings"), ("settings profiles", "settings")] {
            assert_eq!(ids(query).first().map(String::as_str), Some(id), "{query}");
        }
        for (query, id) in [("remote qr", "remote-control"), ("qt", "quick-terminal"), ("cp", "close-pane"), ("rc", "remote-control")] {
            assert!(ids(query).contains(&id.to_owned()), "{query}");
        }
    }

    #[test]
    fn remote_commands_are_searchable_by_feature_and_device() {
        assert_eq!(ids("share pane to remote control")[0], "remote-control");
        assert_eq!(ids("phone")[..3], ["remote-control", "add-to-phone-share", "share-to-another-phone"]);
        assert_eq!(ids("remote").first().map(String::as_str), Some("remote-control"));
        assert_eq!(ids("cloudflare").first().map(String::as_str), Some("remote-control"));
        assert_eq!(ids("add pane").first().map(String::as_str), Some("add-to-phone-share"));
        assert_eq!(ids("another phone").first().map(String::as_str), Some("share-to-another-phone"));
    }

    #[test]
    fn share_to_another_phone_follows_add_to_phone_share_with_expected_descriptor() {
        let commands = search("").unwrap()["commands"].as_array().unwrap().clone();
        let add = commands.iter().position(|command| command["id"] == "add-to-phone-share").unwrap();
        assert_eq!(commands[add]["title"], "Add Pane to Remote Control");
        assert_eq!(commands[add + 1]["id"], "share-to-another-phone");
        assert_eq!(commands[add + 1]["title"], "Share Pane to New Remote Control Session…");
        assert_eq!(commands[add + 1]["keywords"], json!(["phone", "share", "remote", "second", "qr", "share pane to another phone"]));
    }

    #[test]
    fn every_descriptor_stays_inside_the_host_validation_bounds() {
        let mut seen = std::collections::HashSet::new();
        assert!(COMMANDS.len() <= 64);
        for command in COMMANDS {
            assert!(seen.insert(command.id), "duplicate id {}", command.id);
            assert!(!command.title.is_empty() && command.title.chars().count() <= 80);
            assert!(command.shortcut.chars().count() <= 32 && command.keywords.len() <= 16);
            assert!(command.keywords.iter().all(|keyword| keyword.chars().count() <= 64));
        }
    }

    #[test]
    fn unicode_normalization_and_sparse_queries_are_supported() {
        assert_eq!(ids("ｓｐｌｉｔ").first().map(String::as_str), Some("split"));
        assert_eq!(ids("nwtab").first().map(String::as_str), Some("new-tab"));
        assert!(ids("🚀unknown").is_empty());
        assert_eq!(ids("\u{0} split \u{2028}"), ids("split"));
    }

    #[test]
    fn alignment_chooses_the_least_sparse_match() {
        assert_eq!(alignment_score(&['a', 'b'], &['a', 'x', 'x', 'b']), Some(2));
        assert_eq!(alignment_score(&['a', 'b'], &['a', 'b', 'x', 'x']), Some(0));
        assert_eq!(alignment_score(&['z'], &['a', 'b']), None);
    }

    #[test]
    fn query_input_is_bounded_and_truncated_deterministically() {
        assert!(search(&"x".repeat(513)).is_err());
        assert_eq!(ids(&"x".repeat(128)), ids(&"x".repeat(129)));
        assert_eq!(ids(&"ｓ".repeat(128)), ids(&"ｓ".repeat(129)));
    }
}
