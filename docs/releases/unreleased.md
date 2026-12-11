# Unreleased

- Agent Overview filters input requests, failed turns, completed turns, and
  unread reports. Use Option-Shift-Command-A to jump to the next pane that needs attention.
- Open a local Git worktree as an agent task with Agent, Tests, and Logs panes.
  Review tracked changes, untracked file names and observed test output, then
  copy selected feedback and return to the agent.
- Agent Integrations adds Quick Start for setting up and opening a supported CLI,
  with install links and connection status.
- Delayed agent reports no longer overwrite an active conversation's attention
  state. Agent Overview enables Resume for panes with a conversation to resume.
- Keep a task's panes when a saved subdirectory disappears, and verify the
  original checkout before offering or starting a task conversation.
- Task review includes index-only changes and changed submodule pointers.
  Untracked file names containing newlines or tabs are quoted.
- Keep agent prompts marked as waiting when terminal input is rejected.
  Buffer early activity from a replacement reporter until its session starts.
- Verify the source repository before creating an agent worktree, reject stale
  Git pointers after a move, and keep restarted task panes in their worktree.
- Keep browser output queued after a reset when the earlier write fails.
- Keep native mouse drags and releases paired with a press accepted by the PTY.
- Release SDK animation timers when a custom scheduler stops or replaces playback
  before setup returns. Clear accepted title or chrome updates when the writer
  closes the SDK client during a write.
- Keep browser wheel distance when a scroll listener dispatches another wheel
  event, and stop delivering outdated render events after a reset or resize.
- Dismiss pending agent approvals as soon as their terminal window closes.
