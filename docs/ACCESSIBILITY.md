# Accessibility in AkiTTY

AkiTTY exposes terminal text, selected text and ranges,
UTF-16 character counts, line and index queries, range reads and the cursor's row
through AppKit accessibility. Tabs have accessible labels and selection actions.
Agent Overview lists panes across windows, tabs, splits and the quick terminal,
including when hidden. **VoiceOver user validation remains in progress.**

To copy a Siri phrase using the keyboard, choose **Help → Set Up Siri…**.
In **Settings → Siri**, each Copy button names its phrase and reports “Copied”
after a successful copy. **Help → Siri and Shortcuts Guide…** lists all 16 actions.

## Agent Overview

Open **Agent → Agent Overview (⌥⌘A)**. Focus starts in the table. Use arrow keys
to select a terminal and Return or **Show Terminal** to focus it. Tab moves to
available actions; macOS Keyboard Navigation settings may affect standard Tab
behavior. When a pane disappears, its selection clears and actions are disabled
until another pane is selected. Status updates preserve existing cell objects.

**Local Workspaces…** opens a list on this Mac. The selected row explains
when another client has the workspace attached. In that case **Attach**
is disabled. **Show Window** returns to a workspace already open in this
app. For an exited workspace you can still attach to read its output.

For a persistent pane on a current helper, use **Shell → Current Workspace →
Label Workspace Pane…**. The text field explains invalid labels and **Save
Label** stays disabled until the text is valid. The label appears in the tab's
accessible name, the workspace bar's pane description and the Terminal column of
Agent Overview. Search by label or by the actual pane number. The **Remember
this label on this Mac** checkbox starts off for new labels. Its help explains
storage and expiry. **Shell → Current Workspace → Clear Saved Pane Labels…**
defaults to **Cancel**. Workspace creation and the search fields in Find, Agent
Overview and Request History expose their names while the text editor is active.
The **Starting layout** pop-up announces the shell and tab counts. It defaults
to one shell. Changing layouts clears the separate review checkbox. A helper
compatibility error returns focus to the pop-up.

In a persistent workspace, **Shell → Current Workspace → Split Workspace Pane
Below** adds a shell directly below the focused pane. Next Pane reads down a
column and then moves to the top of the next column. Previous Pane reverses that
order. If you switch tabs or start typing in Find while waiting for the new
shell, the new pane opens without taking keyboard focus.

The **Control (host)** column describes enforced input ownership. **Program reports
(unverified)** and **Shell directory (unverified)** are information supplied by terminal
programs. They do not authenticate an agent or prove that work succeeded.
**Attention** shows a reported waiting, failed, or finished turn, including whether
that report is unread.

The **Attention filter** limits the table to **All Panes**, **Needs Input**,
**Failed**, or **Completed**. **Unread Only** keeps unread reports.
**Next Needing Attention** moves to the next approval, waiting agent, or unread
result. **⌥⇧⌘A** does the same from a terminal window.

**Approvals (host)** shows the waiting count and either the open sheet's
remaining time or the oldest queue wait. **Last agent report (unverified)**
gives the reported agent, activity and elapsed time. **Reply or interrupt**
shows an accepted reply or interrupt separately. Reread the cell to hear
the current time. Timer ticks alone do not request announcements.
**Agent session (reported)** shows the reported conversation or the state of
an offered resume. **Resume Conversation** applies to the selected pane.
**Review Task** opens the selected pane's agent-task review when that pane
belongs to one.

**Reclaim Control** returns terminal input to you and revokes unused approvals.
It does not stop a running process. You can then interrupt that process normally.

## Command approval

The native command approval sheet exposes the source, target pane, exact
command and shell-reported directory as text. **Deny** is the default and
receives initial keyboard focus. **Run Command** requires deliberate activation.
Supported Bash permission prompts from Claude Code and Codex identify the agent
that will run the command. The sheet offers **Allow Once**, **Deny**, and
**Always Allow** when the request can be saved. **Deny** keeps initial keyboard focus.

In a persistent workspace the bottom bar identifies the host, workspace,
pane, update state and any pending requests. A failed refresh marks the
screen stale. Agent Overview keeps the host queue visible and reports
input ownership as unknown until the next successful refresh. **Reclaim
Control** remains available on a connected local review channel.

After a disconnect, focus the pane and choose **Text…** in the bottom
bar. Its accessibility label names the workspace and pane. The sheet
offers a read-only, selectable text field with the last visible rows.
**Done** closes it. **Copy All** copies the rows. When the 256 KiB limit
applies the button says **Copy Shown Text**.

**Reattach…** names the original workspace and machine. Its sheets stay
with the disconnected window so other windows remain usable. Confirm the
machine before AkiTTY checks for the same workspace. **Cancel** stops a
pending check. **Attach…** opens the general picker on older sessions
without an ID. The **Workspace** pop-up has initial focus in the list
dialog. With multiple entries, choose an available workspace to enable
**Attach**. The local review checkbox resets when the selection changes.

From **Request History**, select a request in the table. After its ID,
the actions in keyboard order are **Check Receipt**, **Cancel Request**
and **Show Approval**. The available actions depend on the current
selection. Only a waiting local workspace request can be cancelled here.
The live approval sheet keeps its own **Deny** button.

## Agents settings

Open **Agent → Agent Integrations…** to find CLI status, integration controls
and the **Turn on when AkiTTY starts** switch. The switch has an explicit
accessible name and defaults to off. **Quick Start** names its agent picker
**Agent**.

## Pane status and focus

Press **⇧⌘P** and search for `move tab` to move the selected tab by
one position. The palette lists the directions available at that position.
The Window menu and each tab's context menu offer the same commands.
AkiTTY sends an accessibility announcement with the old and new positions
and the number of tabs. A background tab can move without receiving focus.

Navigating back to a split tab restores its last focused pane. The tab's
accessible label follows that pane's displayed title. Moving a tab to another
window keeps its remembered pane, including when the moved tab was in the
background.

In a persistent workspace, the bottom bar names the pane targeted by
Find, pane navigation and the Close command. Moving the keyboard to a
window control keeps that target. If you leave Find open, select another
pane and return to the field, the next search uses the newly selected
pane. A confirmation for ending a pane names its workspace and pane
number. Return selects **Cancel** by default.

A pane's status capsule names its source to assistive technology: program reports
are read as "Program reports, unverified", and AkiTTY's own input-lease and error
states as "AkiTTY". **Reclaim Input** in the capsule is a button with the same effect as
**Agent → Reclaim Terminal Control**. In narrow panes the button shows
**Reclaim** or a raised hand. Its accessibility label stays **Reclaim
terminal control**. Widening the pane keeps keyboard focus on the same
button. If the agent gives up control while the button has focus, focus
returns to that terminal. With Reduce Transparency or Increase Contrast
on, the capsule and the command palette use opaque backgrounds instead of glass.
In a split tab the focused pane has an accent outline; Increase Contrast
thickens it and removes the dimming of other panes, which would lower their text
contrast. Reduce Motion turns off the dimming fade and shows the first frame of
animated tab status icons. Changing Reduce Motion updates open tabs immediately.

## Terminal reading

Each visible workspace text area starts with its pane number, followed by
the workspace name and whether it runs locally or on an SSH host. The SSH
name includes the configured destination. Moving a pane preserves its
number. Shell titles and optional pane labels cannot replace this identity.
Only the selected tab exposes terminal text areas. In a split tab, read
down each column before moving right.

The name also identifies a connecting, stale, disconnected, failed or
exited pane. Ask for help on a stale pane to hear the delayed input warning.
If the connection ended before the first screen arrived, the pane and
workspace bar say **Disconnected · No screen**. The **Text…** button is
unavailable in that case.

The terminal exposes line and index queries using UTF-16 offsets,
including CJK, emoji and combining text. Each line range includes the
separator before the next row. It exposes the currently displayed grid;
this is not a complete scrollback document. Accessible selection remains available.

Text-change notifications are coalesced over 250 ms rather than posted for every
rendered frame. The app does not submit terminal output as a spoken announcement. In the key
terminal window, concise announcements describe input ownership changes, shell exit,
and program-reported transitions from busy to idle or into error. In a workspace
these announcements come from visible panes and start with the pane number.
Progress and animation frames do
not generate announcements. Assistive technology controls how notifications are spoken.

## Workspace walkthrough

Use test data and a disposable project. Complete the steps with the
keyboard, then with VoiceOver. Record the app build, macOS version,
Keyboard Navigation and VoiceOver settings, and the outcome of each
step. Keep any real commands, output or project paths out of the report.

1. [Create a three-shell workspace and reattach](USER_GUIDE.md#check-a-local-project-after-reattaching).
   Listen for the machine, workspace and selected pane. Follow focus
   through both tabs, the split, Find and Agent Overview. Confirm that
   returning from Overview restores the selected terminal.
2. Open **End Workspace…**. Check the name, host, pane count and default
   **Cancel** action. Cancel and confirm that typing returns to the same pane.
3. In a separate [local review workspace](USER_GUIDE.md#review-requests-in-a-local-workspace),
   use a trusted test client to request harmless output in two different
   panes. Check both targets, directories and exact commands by ear.
   Deny one and confirm the other still awaits a decision. Use **Run Once**
   only on the intended request. In Request History distinguish the receipt
   from the command's result.
4. While the client controls input, focus **Reclaim terminal control**.
   Narrow the split until only the hand appears. Check the same label and
   activate it. Verify that input returns to the right pane. Detach and
   confirm the next attachment starts with request review off.

Record any unexpected focus change, missing announcement, inaccessible
action or ambiguity between the two targets. Mark a skipped step untested.
End only the test workspaces when finished.

## Validation status

Automated checks cover [keyboard focus and accessibility labels after workspace
reattachment](../macos/Tests/AkittyKitTests/WorkspaceFocusTests.swift),
Overview membership and selection, accessible cell identity,
Unicode line reads and invalid indices, state-transition messages, and command and
permission sheet labels. With macOS Accessibility permission, the
[workspace audit](../macos/Tests/AkittyKitTests/WorkspaceAccessibilityTests.swift)
and the Agents settings audit read the system accessibility tree. The
workspace audit checks the local picker, pending requests and the change
from a stale screen to a disconnected one. It reads both local and SSH
permission dialogs with a multiline command and checks the available
buttons without submitting a decision. The [pane reading test](../macos/Tests/AkittyKitTests/WorkspacePaneReadingTests.swift)
checks which text areas the system exposes after a tab switch, their
order in a stacked split and the keyboard target after the query. These
tests do not exercise a screen reader.

Keyboard/VoiceOver sessions still need to validate reading order, focus restoration,
tabs and split panes, Settings, exact command pronunciation, selection, scrollback,
and behavior during sustained output. Full range geometry and scrollback/cursor
navigation remain follow-up work. Report the app version, macOS version, VoiceOver
settings and the steps that failed when filing an accessibility issue.
