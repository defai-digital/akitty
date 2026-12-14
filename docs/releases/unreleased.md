# Unreleased

- Review commands and Claude Code or Codex permission prompts individually in
  an opt-in [local workspace](../USER_GUIDE.md#review-requests-in-a-local-workspace).
  Agent Overview shows the workspace, input owner and pending requests. Detach
  revokes pending approvals while the shell keeps running. Reattach with
  requests off by default. SSH workspaces keep their existing terminal access.
- Allow the local workspace helper to maintain 32 simultaneous workspaces when
  launched with the Mac's low default file descriptor limit.
- Speed up scrolling logs, RGB text, repeated cursor and color changes, and
  synchronized screen updates in the shared terminal engine.
- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
