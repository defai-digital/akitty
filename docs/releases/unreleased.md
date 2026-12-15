# Unreleased

- Open **Agent Overview → Request History** to find pending commands and
  permission prompts, see remaining review time and return to the exact
  approval sheet. Check an uncertain local workspace dispatch without
  resending it. The history stays in memory for this launch.
- Closing a workspace while its daemon sends a snapshot now releases the
  socket promptly even when the closed view remains in memory. This fixes
  a delay before another window could reattach.
- Mixed Unicode output, including CJK text with combining marks, writes
  directly into fresh blank cells when grapheme clustering is off. Scrollback
  accounting skips untouched blanks that cannot own extra data.
- Background terminal panes now group output notifications while waiting
  for their next refresh. Typing, resizing and returning to a pane restore
  immediate notifications.
- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
