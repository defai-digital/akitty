# Unreleased

- Desktop assistants and other shell-capable agents can copy the bundled
  companion's path in **Settings → Agents** and request a fresh terminal with
  `akitty-agent new-pane` or the MCP `new_pane` tool. Opening a terminal
  requires human approval, and command approval is separate.
- **Settings → Agents → Trusted agents** can issue a launch-scoped token for
  a named CLI or stdio MCP client after explicit confirmation. The pane shows
  who has control, Agent Overview and the timeline mark auto-approved commands,
  and **Revoke** cancels that client's queued requests.
- Approval sheets show the time remaining. The first approval brings its
  target forward, and the Dock's **Show Pending Approval** item returns to the
  oldest open sheet. Local replies distinguish a person's denial from expiry,
  cancellation, and host rejection.
- The pane's **Agent controls input** capsule stays visible during software
  rendering and returns typing focus when you click **Reclaim Input**.
- Terminal bells are quiet by default. Turn on **Play terminal bell sound** in
  **Settings → Sessions → Alerts** to hear them. Out-of-view tab indicators remain visible.
- Drag a tab just beyond its window's title-bar row to preview a tear-off and
  release it into a new window.
