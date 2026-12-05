# Unreleased

- Desktop assistants and other shell-capable agents can copy the bundled
  companion's path in **Settings → Agents** and request a fresh terminal with
  `akitty-agent new-pane` or the MCP `new_pane` tool. Opening a terminal and
  running a command each require approval.
- Approval sheets show the time remaining. The first approval brings its
  target forward, and the Dock's **Show Pending Approval** item returns to the
  oldest open sheet. Local replies distinguish a person's denial from expiry,
  cancellation, and host rejection.
- The pane's **Agent controls input** capsule stays visible during software
  rendering and returns typing focus when you click **Reclaim Input**.
