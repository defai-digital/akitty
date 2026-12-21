# Unreleased

- Workspace and agent status symbols in tabs use thicker strokes so they
  are easier to see on standard-resolution displays.
- Reattaching a local workspace restores its window size when it fits on
  the current display. This helps keep a wrapped shell prompt from
  redrawing over earlier output. Older helpers and SSH workspaces use
  the usual starting size.
- Reopening a workspace waits until a pane status message is on screen
  before adding its glass effect. This avoids display updates for unused
  backgrounds after detach. Short messages now fit on first appearance.
- If an agent releases control while **Reclaim Input** has keyboard
  focus, focus returns to that terminal. A release in another pane
  leaves your current focus alone. Moving a tab while that button has
  focus now selects its pane in the destination window.
- Long status messages leave split widths intact. In narrow panes
  **Reclaim Input** shortens to **Reclaim** or a raised hand.
- Agent settings recheck a replaced CLI on refresh, even at the same
  path. Closing the panel stops its version checks. Late or timed-out
  replies no longer appear as the installed version.
- Worktree review stops if a Git settings query is interrupted by a
  signal, even when the signal number matches Git's "no match" status.
- Repeated workspace connections, Git operations and agent version
  checks release memory that could linger after a helper exited.
- Reopening workspaces keeps one Mac wake observer across all windows.
  This prevents power notifications from accumulating with each detach.
  Hidden tabs still check for new output after a wake.
- Closing a fully covered terminal window skips its animation. This
  avoids a stall seen when repeatedly detaching and reopening a project
  while the Mac was locked. Visible windows keep their usual animations.
- Busy workspaces spend less time checking the connection before
  exchanging updates. Notification frequency and frame limits stay the same.
- The SSH relay restores the original blocking mode of shared input and
  output streams on exit, including after an invalid frame.
- In New Workspace on this Mac, choose a three- or five-shell layout
  with **Labels** to start with names for agents, tests and logs.
  These names last until you quit unless you choose to keep one.
  Start each program yourself.
- Workspace text areas now identify the pane, workspace and local or SSH
  destination for screen readers. Only visible workspace panes announce
  status changes, with the pane number first. If the connection ends before
  a screen arrives, the bottom bar says **Disconnected · No screen**.
- Reading terminal text line by line with accessibility tools now includes
  the newline between adjacent rows.
- **Shell → Split Workspace Pane Below** adds a shell under the focused
  pane on a compatible local or SSH helper. Drag the dividers to change
  column widths and row heights. Both return when you reattach. Older
  apps can attach again once each column has a single pane.
- While a new workspace shell starts, you can change tabs, adjust a
  divider or start typing in Find without losing your selection.
- Restoring three or more stacked panes keeps the earlier rows at
  their saved heights when AppKit positions a later divider.
- Workspace dividers keep their proportions when you resize a window,
  switch tabs or move between displays with different scaling. This
  includes adjustments made just before the display changes.
- **Shell → Move Workspace Pane** moves a running pane to a new tab or
  the tab on either side. The shell keeps its output, label and review
  setting. The saved grouping returns when you reattach.
- Move a tab left or right from the Window menu or command palette
  without losing your selection in Find. A tab's context menu can
  reorder it in the background. Existing shortcuts stay the same.
- Workspace tabs show pending review counts, stale screens, errors,
  exits and disconnects. Hover over a tab for pane numbers. A delayed
  pane no longer hides its neighbor's activity, and an exited shell
  no longer earns a completion dot. Program status symbols also have
  better contrast in Dark Mode.
- The workspace bar warns when a screen refresh takes about two seconds.
  Input may reach the shell late. Check the result before repeating a
  command. While connecting, the pane waits for its first screen before
  accepting typing, paste or drops.
- In a split workspace, moving focus to a window control keeps Close,
  Find and pane navigation on the pane named in the bottom bar. Returning
  to an open Find field follows the last pane selected in that tab.
- A local terminal-only workspace can receive output notifications
  without an extra helper process per pane. Hidden panes using this
  connection refresh up to twice a second during sustained output and
  check the latest screen as soon as you return.
- **New Workspace** on this Mac can open 3 shells in 2 tabs or 5 shells
  in 3 tabs. A current helper checks capacity for the whole group first.
  One shell remains the default. Changing layouts clears the local review
  checkbox and sends no commands.
- Adding a workspace split keeps the existing panes' relative widths,
  including after you detach and reattach with a current helper.
- Restoring a tab with three or more panes now gives a wide pane its
  saved width even when its divider must move past another divider's
  starting position.
- Use **Shell → Label Workspace Pane…** to name a test runner, server or
  agent pane and find it in Agent Overview. Labels follow the same pane
  across detach and reattach. Optionally remember individual labels in
  plain text on this Mac for 30 days. Use **Shell → Clear Saved Pane
  Labels…** to remove saved labels. Reviews keep their original workspace
  and pane numbers.
- Use **Choose…** in **New Workspace** to start in a project folder on
  this Mac. SSH uses a separate path field. Switching to SSH clears the
  local approval checkbox.
- The workspace picker shows attached, detached and exited states. With
  a current helper it also shows recent activity and account capacity,
  and asks you to choose again if a workspace was replaced under the same name.
- Use **Reattach…** on a disconnected screen to check the original
  machine and workspace. Cancelling or finding a replacement keeps the old
  screen. The general picker requires a choice when several workspaces are
  listed and clears the local review checkbox when you change the selection.
- A disconnected workspace keeps the last screen visible and clears live
  activity and approval badges, including those on hidden tabs. Waking the
  Mac checks the current screen again without resending input and can
  restore live updates after repeated notification connection failures.
- Choose **Text…** in a disconnected pane's bottom bar to select or copy
  the last visible rows. Disconnection cancels pending paste and clipboard
  prompts for that pane and rejects drops. Reattach to see retained history.
- When a screen refresh fails, the pane, Agent Overview, Shortcuts and
  local pane list mark the screen stale. The host queue and manual
  reclaim remain available while the review channel is connected.
- Check the focused pane, capacity, pending requests and update mode in the
  workspace bar. **Detach** keeps shells running. **End…** requires a
  separate confirmation in that window. **Shell → Export Workspace
  Diagnostics…** saves aggregate counts without workspace names or output.
  The [offline check in the source repository](../USER_GUIDE.md#check-a-local-project-after-reattaching)
  can compare the report with the pane count you expect after reattaching.
- Local workspace requests for an unselected tab wait without taking focus
  or input. Select the tab or use **Show Terminal** in Agent Overview to
  review a request before it expires. In Request History, **Cancel Request**
  removes a single waiting local workspace request before review begins.
  If a waiting request times out while its pane stays attached, the
  caller and Request History both report that it expired. Detaching
  the workspace still cancels pending requests. After sleep, the approval
  countdown and history use the shorter time left on the Mac and in the
  local workspace. A late wake cannot extend a request.
- Search Agent Overview by workspace, pane or reported agent. The
  **Next Needing Attention** button stays within the results. The global
  shortcut still reaches every pane. Request History filters by status,
  reported agent and time received.
- Choose **Save Summaries** in Request History to keep up to 1,024
  completed requests on this Mac for 30 days from receipt. Saving starts off.
  Summaries omit command text and cannot be used to authorize an action.
- The private Web terminal now compiles in browser projects without Node
  type definitions. Local packages exclude test files and browser reports.
  Run [`npm run build:standalone`](../../packages/akitty-web/README.md#build-a-standalone-browser-module)
  to get a browser module, matching WASM, manifest and local preview.
  Calling the builder directly from another folder now produces the
  same files without embedding local checkout paths in module comments.
  Hosts can check a separate build against a reviewed version and
  manifest digest with `npm run verify:standalone` before loading it.
  Web 0.6.33 includes a [repeatable Desktop source check](../../packages/akitty-web/README.md#reproduce-a-desktop-source-import)
  and opt-in browser and Electron checks for the host's terminal component.
  Hosts should subscribe to `onResize` so rapid window changes reach the
  PTY after a deferred fit. Desktop selects its own version. The Web
  package remains private.
- Web 0.6.33 measures tall glyphs and descenders when sizing rows.
  The private Web package and Desktop import exclude the Remote Control
  phone page. The Mac app still bundles the page.
- Keep up to eight panes across tabs and splits in one local or SSH
  workspace with a matching helper. Reattaching restores the same shells,
  tab order, divider positions and focus. Reopening a workspace preserves
  the original split proportions across displays. Close the window to detach, or
  confirm which panes to end. Local approvals stay separate for each shell.
- See how many panes fit when the local or SSH helper has a low open-file
  limit. The picker, workspace bar and diagnostic summary use the running
  helper's limits. A full workspace keeps its shells when a new pane is refused.
- When the system runs short of files or threads, AkiTTY can now refuse a
  new pane before launching its shell. Previously an empty pane could
  appear to be running. Try again after resources become available.
- Find a detached workspace with **⌥⌘A → Local Workspaces…**. Agent Overview
  checks this Mac only when asked. It distinguishes windows already open
  here from workspaces attached elsewhere. The picker's accessibility
  help explains which entries are available before you choose one.
  New attachments start with review off unless you explicitly enable it.
- Ending a group of panes now stops the selected shells concurrently.
  When the shell is already in a signalled group, AkiTTY avoids sending
  it a second hangup. When a shell prints its final messages in short
  bursts, AkiTTY wakes as more output arrives. This helps the exit
  handler finish within the existing 300 ms grace period.
  If that handler starts a new foreground job, forced cleanup follows it.
- On Linux, a shell that prints its final output and exits between reads
  could leave a misleading cleanup warning. The helper now checks for a
  hangup before reporting that read error.
- Switching to a restored workspace tab focuses the pane you last used
  there, even if a different pane was created last.
- Use `akitty-workspace --version` and `--capabilities` to inspect the
  installed helper without starting a service. The running daemon may still
  use an older build.
- **Preview** lets you review individual Claude Code and Codex Bash permission requests in an
  SSH pane with a matching Linux helper. Enable it for each pane after
  connecting. Both agents can start a separate Linux session for the hook.
  The remote agent runs the command. Check a lost reply in
  Request History without sending the answer again.
- Builds made with Xcode 27.2 can verify Shortcuts metadata using the
  linked app's macOS target when that Xcode omits the platform field.
- In Shortcuts, choose a workspace to attach, list its panes, check their
  last observed state or bring one forward. These four actions work with
  local and SSH windows. Attaching requires a choice in AkiTTY. The ten
  default App Shortcuts remain available. Request Command now rejects
  invalid commands before revealing a hidden terminal or changing tabs.
- Open **Help → Siri and Shortcuts…** to look up action names, find English
  voice phrases and build a shortcut that switches to a workspace pane.
- Search by the full **Pane Location** in Shortcuts to distinguish ordinary
  terminals with the same title. Terminal Status refreshes the position
  after you move a tab. Searching for a position ignores program titles.
  In workspaces, a search for **Pane 1** excludes **Pane 10**.
- List Terminals and Terminal Status in Shortcuts now distinguish a prompt
  with typed input from an idle one. A retained shell that has exited
  takes precedence over its last prompt report.
- The SDK bounds shell working directories to 4096 characters and rejects
  control and invisible formatting characters. It also bounds status text
  before sanitizing it and rejects invisible formatting characters in actor names.
- Workspace output wakes the app through a read-only connection on current
  local and SSH helpers. Older helpers continue to use the polling timer.
  Background panes now combine messages while waiting for a refresh.
  The app releases temporary objects after each notification or heartbeat
  to keep memory from growing with the number of updates.
- A workspace detects a closed relay stream even if the helper or SSH
  process has not finished exiting.
- On macOS, opening many terminals or workspaces at once serializes PTY
  allocation to avoid intermittent failures during startup.
- The screen alignment pattern resets the scrolling region and moves the
  cursor home. DEC Back Index and Forward Index now move the cursor or
  shift text at the screen edge in both the native and Web terminals.
- Backspace now follows DEC mode 67 in the native and Web terminals.
  Programs can switch between DEL and BS, and Ctrl+Backspace sends the
  other character. Forward Delete and Ctrl+H keep their usual behavior.
- Terminal programs can set left and right scrolling margins. Log output
  inside a rectangular region can now scroll without moving text on either
  side, including in the Web terminal. Programs can also insert or delete
  whole columns within the scrolling region using DECIC and DECDC.
- Terminal programs can copy, fill or erase rectangular blocks of text
  in place. Copying preserves styles and handles overlapping blocks.
  They can also highlight existing text across lines or within a
  rectangle. Both columns of a wide character change together.
- Terminal forms can preserve protected fields during selective erase.
  Mode 95 lets programs keep existing text during a column-mode request.
  Editing columns inside the screen now keeps automatic line breaks
  intact when copying text and resizing windows.
- Terminal programs can enable reverse wrapping, save and restore individual
  private switches and query more device states. OSC colors now accept
  three, six, nine and twelve hexadecimal digits using X11 conventions.
  Use `#ff0000` or `rgb:f/0/0` for full red. The short form `#f00` sets
  red to 240.
- **Remote Control** shares one ordinary terminal pane with a phone through a
  Cloudflare quick tunnel. Scan a one-use QR code, confirm the 6-digit code and
  click Allow to view and type into the pane. The QR code appears only once the
  tunnel address resolves over DNS-over-HTTPS and answers a readiness probe, so
  scanning it works immediately. The phone fits the pane to its width with
  sharp text and supports pinch zoom up to 4x and drag-to-pan, with top-bar Fit,
  History and Paste buttons. History sends up to 200 recent lines so you can
  long-press to copy or tap Copy All; Paste sends up to 16 KB using the pane's
  bracketed paste, asking for confirmation first when the text has line breaks
  or control characters. Sharing stops when the panel
  closes, the pane shuts down, the Mac sleeps or locks, or AkiTTY quits;
  Cloudflare can read the session while it is shared. When `cloudflared` is
  missing, the panel can download Cloudflare's signed 2026.12.2 build from
  GitHub after a click, verify its pinned SHA-256 and signature, and store it
  under Application Support; Homebrew installs still take precedence.
- AkiTTY Web sizes rows from the tallest ASCII glyphs instead of the capital M,
  so bars, brackets and ascenders no longer clip at the top of a row. Rows with
  the generic `monospace` font are a few pixels taller as a result.
