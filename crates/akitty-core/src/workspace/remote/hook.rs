//! A PermissionRequest hook only. An unavailable channel or an event we
//! cannot describe leaves the decision to the agent's usual prompt.
use super::{Agent, MAX_FRAME, REVIEW_LIFETIME, Review, VERSION, peer_pid};
use crate::workspace::{TimedFd, read_frame, uid, write_frame};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, Read};
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

const INPUT_LIMIT: u64 = 1 << 20;

#[derive(Deserialize)]
struct Event {
    hook_event_name: String,
    tool_name: String,
    tool_input: Tool,
    cwd: Option<String>,
    #[serde(rename = "hookEventName")]
    other_event: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Tool {
    command: String,
    description: Option<String>,
}

fn parse(agent: &str, bytes: &[u8]) -> Option<Review> {
    let agent = match agent {
        "claude-code" => Agent::ClaudeCode,
        "codex" => Agent::Codex,
        _ => return None,
    };
    let event: Event = serde_json::from_slice(bytes).ok()?;
    if event.other_event.is_some() || event.hook_event_name != "PermissionRequest" || event.tool_name != "Bash" {
        return None;
    }
    let Tool { command, description: reason } = event.tool_input;
    if matches!(agent, Agent::Codex) {
        let description = reason.as_deref().unwrap_or("").trim_start().to_ascii_lowercase();
        if description.starts_with("network-access") || description.starts_with("network access") { return None; }
    }
    let review = Review { agent, command, cwd: event.cwd, reason };
    review.valid().then_some(review)
}

fn request(directory: &Path, review: Review) -> io::Result<Option<bool>> {
    // A hook must never start a daemon, connect to the Mac, or choose a
    // destination. The daemon identifies its pane from the kernel peer.
    let meta = directory.symlink_metadata()?;
    if !meta.is_dir() || meta.uid() != uid() || meta.mode() & 0o777 != 0o700 { return Ok(None); }
    let socket = UnixStream::connect(directory.join("session.sock"))?;
    if peer_pid(&socket).is_none() { return Ok(None); }
    socket.set_nonblocking(true)?;
    let fd = socket.as_raw_fd();
    let bytes = json!({"version":VERSION, "permission":{"op":"request", "review":review}}).to_string();
    if bytes.len() > MAX_FRAME { return Ok(None); }
    write_frame(&mut TimedFd::new(fd, Duration::from_secs(3)), bytes.as_bytes())?;
    let Some(bytes) = read_frame(fd, 1024, REVIEW_LIFETIME + Duration::from_secs(3))? else { return Ok(None); };
    let result = serde_json::from_slice::<Value>(&bytes)?;
    if result["version"] != 1 || result["ok"] != true { return Ok(None); }
    Ok(match result["data"]["decision"].as_str() {
        Some("allow") => Some(true),
        Some("deny") => Some(false),
        _ => None,
    })
}

pub(crate) fn run(directory: &Path, agent: &str) -> io::Result<()> {
    if !matches!(agent, "claude-code" | "codex") {
        return Err(io::Error::other("choose claude-code or codex for the permission hook"));
    }
    let mut bytes = Vec::new();
    io::stdin().take(INPUT_LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > INPUT_LIMIT { return Ok(()); }
    let Some(review) = parse(agent, &bytes) else { return Ok(()); };
    if let Ok(Some(allowed)) = request(directory, review) {
        let behavior = if allowed { "allow" } else { "deny" };
        println!("{}", json!({"hookSpecificOutput":{
            "hookEventName":"PermissionRequest", "decision":{"behavior":behavior}
        }}));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_exact_bash_permission_requests_have_a_remote_review() {
        let mut event = json!({"hook_event_name":"PermissionRequest", "tool_name":"Bash",
                               "tool_input":{"command":"printf 'hello'", "description":"Check the output"},
                               "cwd":"/tmp", "session_id":"sample"});
        let input = |event: &Value| event.to_string().into_bytes();
        for agent in ["codex", "claude-code"] {
            let review = parse(agent, &input(&event)).unwrap();
            assert_eq!(review.command, "printf 'hello'");
            assert_eq!(review.cwd.as_deref(), Some("/tmp"));
        }
        assert!(parse("other", &input(&event)).is_none());
        event["tool_input"]["description"] = json!("Network-access example.test");
        assert!(parse("codex", &input(&event)).is_none());
        event["tool_input"] = json!({"command":"pwd","other_option":true});
        assert!(parse("claude-code", &input(&event)).is_none());
        for command in ["".to_owned(), "a".repeat(4097), "a\rb".to_owned()] {
            event["tool_input"] = json!({"command":command});
            assert!(parse("claude-code", &input(&event)).is_none());
        }
        event["tool_input"] = json!({"command":"pwd"});
        event["hook_event_name"] = json!("PostToolUse");
        assert!(parse("codex", &input(&event)).is_none());
        event["hook_event_name"] = json!("PermissionRequest");
        event["tool_name"] = json!("Edit");
        assert!(parse("codex", &input(&event)).is_none());
    }
}
