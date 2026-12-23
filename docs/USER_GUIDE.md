# AkiTTY user guide

AkiTTY is a terminal for Apple Silicon Macs running macOS 27.2 or later.
Open the app and start with your usual shell. Use **⌘T** for a tab, **⌘D**
for a split, and **⌘,** for Settings. To keep shells running after you close
the window, use **Shell → New Workspace…**. To type in the focused ordinary
pane from a phone, use **Shell → Share Pane to Phone…**.
[Install AkiTTY](../README.md#quick-start)

## Open folders and programs

- **Open a folder.** Drop it onto the AkiTTY Dock icon or run
  `open -a Akitty /path/to/project`. Passing a file to `open -a` opens its
  containing folder, including when the file is executable.
- **Open a program from Finder.** Choose **AkiTTY → Make AkiTTY the Default
  Terminal** and confirm the file associations in macOS. When Finder, the Dock,
  or a launcher opens a Unix executable or an executable `.command` or `.tool`
  file, AkiTTY offers **Run**, **Open Folder**, and **Cancel**. **Run** starts a
  shell in the file's folder and keeps the shell open so you can read the output.
  **Open Folder** starts a shell there with an empty command line.
- **Start from the Dock.** Control-click the AkiTTY icon and choose **New Window**,
  **New Tab**, **New Window with Profile**, **Toggle Quick Terminal** or
  **Agent Overview**. **New Tab** opens in the frontmost terminal window and leaves
  a hidden Quick Terminal hidden. With no terminal open, it opens a window. While
  agent requests wait for your approval, the Dock icon shows how many, and the
  Agent Overview item says so. Click the Dock icon or choose **Show Pending
  Approval** to reach the oldest open approval sheet.

AkiTTY accepts up to eight folders and programs in one open request. **Run**
supports sh, bash, zsh, dash, ksh, and fish. Integrated bash and zsh sessions
wait up to 30 seconds for a ready prompt. With integration off or unavailable,
AkiTTY sends the launch line after two seconds, so a shell startup question may
receive it. Typing or pasting into the new pane first cancels the pending launch.
[Shell startup and prompt hooks](AGENT_WORKFLOWS.md#local-shell-integration)

## Organize a project

- **Keep related tasks together.** Open a tab for each project or split a
  tab into side-by-side panes for a shell, a build, or a log. Click a pane
  or press **⌥⌘→** / **⌥⌘←** to focus it. In a split tab the focused pane has a
  thin accent outline and the others are lightly dimmed, and the tab shows the
  focused pane's title. AkiTTY removes common spinner frames from the ends
  of titles and limits rapid program-driven title changes to two per second.
  **⇧⌘]** and **⇧⌘[** move between tabs. Returning to a tab focuses the
  pane you left. **⌘W** closes the active pane.
- **Read pane status at a glance.** Tabs sit in the title bar. A pane has no
  status row; a small capsule appears at its top-right corner only when there is
  something to say: a program's progress, a copy or paste note, the new size
  while you resize, or an error. Programs' reports are neutral and fade while
  the pointer is over them so you can read the text beneath. When an agent holds
  the pane's input, the orange **Agent controls input** capsule offers **Reclaim Input**.
- **Move a running shell.** Drag a tab onto another regular AkiTTY window's
  title bar. Drop it between tabs to insert it, or on the empty space after
  them to append it. The moved tab keeps its split panes, processes, scrollback,
  and last focused pane. Drag above or below the title-bar row until a preview
  appears, then release over the desktop to open the tab in a new window. If
  the source window has multiple tabs, you can also drop it over the source
  terminal. Drag empty title-bar space to move the window itself, even when
  it is in the background.
- **Use project defaults.** In **Settings → Profiles**, click **+** and
  set the desired font, font size, colours, cursor, shell, starting directory,
  and scrollback.
  Click **Apply**, then pick the profile under **Shell → New Window with
  Profile** or **New Tab with Profile**. Tabs and splits opened from a
  profiled pane inherit its profile. An ordinary new tab uses the pane's
  reported working directory if it still exists, then falls back to the folder
  the pane started in. **New Tab with Profile** uses the selected profile's
  starting folder.

## Find and copy output

Press **⌘F** to search the focused pane's scrollback, then **⌘G** or **⇧⌘G**
to move between matches. If you remember the output but forgot which pane
printed it, press **⌥⌘F**. Pick **This Window** or **All Terminals**, enter
the text, and double-click a result or select it and press **Return** to open
its pane at that match. Search covers retained output in open ordinary
terminals. **Find in All Terminals** skips persistent workspaces. A result
can expire as old output scrolls out. **⌘F** in a workspace still searches
that pane.

While the find field has focus, **⌘C** and **⌘V** edit the query. Pane commands
such as **Close Pane**, **Restart Terminal**, and font size changes act on the
pane being searched. New tabs use that pane for profile and directory
inheritance, and new splits use its profile.

Drag to select text, double-click to select a word, or triple-click to select
a line. Hold **Option** when pressing the mouse button to select locally
while a terminal program handles mouse clicks. Use **⌘C** to copy and **⌘V**
to paste. **Command-click** a supported hyperlink to open it.

Drop local files or folders into a pane to insert shell-quoted paths at
the prompt. Review the command line and press **Return** when ready.
Use **Settings → Sessions → Clipboard** to manage confirmation for
multiline pastes and clipboard writes requested by terminal programs.

<a id="save-and-reopen-a-workspace"></a>

## Save and reopen window layouts

Named layouts restore regular windows, tabs, and splits. They start fresh
shells. To keep the same shell running after you close the window, use a
[persistent workspace](#keep-a-workspace-running) instead.

| To… | Choose this under **Window → Window Layouts** | What opens |
| --- | --- | --- |
| Save an arrangement by name | **Save Windows as Layout…**, then choose the saved name from the same menu | The saved regular windows, tabs, and splits with fresh shells and the recorded folders and profiles. You can select **Include recent scrollback** when saving to keep a short text excerpt. |
| Reopen your windows automatically | **Reopen Windows and Agent Conversations at Launch** | The last saved regular windows with fresh shells. Each pane that has a reported conversation can offer to resume it. Persistent workspaces are not included. |

To continue a reported conversation, focus its pane at an empty integrated
shell prompt and choose **Agent → Resume Agent Conversation**, or select
that pane in **Agent Overview** and choose **Resume Conversation**.
The agent starts a new process using its saved conversation ID.
AkiTTY stores at most 20 named layouts. **Remove Stored Scrollback** clears
an excerpt from a named layout. **Delete Layout** removes a saved layout and
leaves open windows alone. **Clear Saved Workspace** clears the automatic
restore and turns it off.
[Agent resume setup and states](AGENT_NATIVE.md#reopen-windows-and-resume-agent-conversations)

## Keep a workspace running

Choose **Shell → New Workspace…** and name the workspace. A name is 1–64
letters, digits, dots, hyphens, or underscores, and starts with a letter or
digit. Leave the SSH host blank to run it on this Mac. Use **Choose…** to
pick a project folder, or enter an absolute path. AkiTTY checks that the
Mac can enter the folder before starting a shell. When you enter an SSH
host, a separate field takes an absolute path on that machine. The local
folder stays on this Mac and the local review checkbox resets.
Leave the starting directory empty to use the helper's default. On this
Mac, a non-empty shell from Settings is sent. Otherwise, and on an SSH
host, the helper uses its `SHELL`, or `/bin/sh`.

**Choose a starting layout.** The default is **1 shell**. With a current
helper on this Mac, choose **3 shells in 2 tabs (2 + 1)** or **5 shells in
3 tabs (2 + 2 + 1)**. The first tab opens with its left pane focused.
All shells start in the same project folder and run their normal startup
files. AkiTTY sends no commands. Changing the layout clears the local
review checkbox. Select it separately if you want requests in all panes.
Switching to SSH resets the layout to one shell.

**Start with named panes.** In **Layout**, choose one of the entries with
**Labels** to give each shell a temporary name. The names help you find
panes in Agent Overview. Each tab shows the focused pane's name in brackets.

| Shells | Tab 1 | Tab 2 | Tab 3 |
| --- | --- | --- | --- |
| 3 | Agent and Tests | Logs | — |
| 5 | Agent 1 and Agent 2 | Agent 3 and Tests | Logs |

All panes open as shells. Start your agents, tests and logs yourself. A name
does not identify a running process or grant permission. To change or keep one
name after quitting, use **Shell → Current Workspace → Label Workspace Pane…**.
If you run out of temporary labels, you can still choose the plain layout.

The helper checks capacity for the whole layout before opening a shell.
If an older helper cannot create that layout, choose **1 shell** and
press **Create** again. If the connection drops during creation, check
**Shell → Attach Workspace…** before trying again. The group may already be
running. Even if a later shell failed to launch, the earlier shells'
startup files may have run.

**Workspace tabs and splits.** With a matching helper,
use **⌘T** for a new tab or **⌘D** for a side-by-side pane. Each starts its
own shell on the same machine, using the original workspace's shell,
starting folder and scrollback setting. You can have up to eight panes across
all tabs in a workspace and up to 32 panes per account on that machine.
If the helper can open fewer files, those limits can be lower. Check the
workspace bar for the current workspace limit and **Shell → Attach
Workspace…** for account usage. Detached panes and exited shells kept for
review still occupy slots. If there is no room, choose a smaller layout or
end a pane you no longer need. Detaching leaves its slot in use.

When you resize a local workspace window, the current Mac helper remembers
its width and height while the workspace lives. Reattaching uses that size
if it fits on your display. The window opens centred. SSH workspaces and
older helpers use the standard window size.

Moving a pane, changing the font or switching displays can change the
number of columns. If a long prompt now fits on one line, some shells
may redraw it over the previous line of output. A shorter prompt can
help when you work in narrow splits.

Reorder tabs in the same window and drag the dividers to resize the panes.
When you press **⌘D**, the new column goes on the right and the
existing columns keep their relative widths.
For example, adding a third pane to a 30% and 70% pair leaves that pair
in the same ratio and gives the new pane about a third of the row.

**Stack panes in a column.** Focus a pane and choose **Shell → Current Workspace
→ Split Workspace Pane Below**. The new shell appears just below it. Drag the
horizontal divider to change their heights. You can stack panes in any column,
for example to put tests above logs and keep an editor beside both. Next Pane
and Previous Pane travel down one column before moving to the next. Both widths
and heights return when you reattach.

This command requires a helper with stacked panes on the workspace host.
An older app cannot attach while the workspace has stacked panes.
To go back to side-by-side panes, attach with a current app and move
each extra row to a separate tab. You can then move it back to the
adjacent tab as a column. This keeps the shell running.

**Move a running pane.** Focus the pane and choose **Shell → Current Workspace →
Move Workspace Pane**. **To New Tab** takes one pane out of a split and opens it
in a tab immediately to the right. **To Tab on Left** and **To Tab on Right**
place the pane at the right edge of the adjacent tab. If the source tab becomes
empty, it disappears. The remaining columns and rows keep their relative widths
and heights.

The same shell, output, label and review setting follow the pane.
A request waiting in the destination tab may now be visible for review.
Finish any open sheet before moving a pane. If focus or tab order
changes while the menu is open, reopen the menu to select a destination.
Moves stay within the current workspace and are available at the
eight-pane limit.

**Try a three-pane project.** Use the three-shell layout or start with one
shell and press **⌘D**, then **⌘T**. Start a coding agent and tests side by side
and use the other tab for a server. Split that tab once or twice to add
logs or another agent. Each new shell starts in the original folder,
even after you change directories in a pane. Opening a pane starts no
agent and grants no approval. You can [check a new layout after
reattaching](#check-a-local-project-after-reattaching) before starting work.

**Label a pane.** With a current helper, focus the pane and choose **Shell →
Current Workspace → Label Workspace Pane…**. Enter a short label such as **API
tests** or **Server logs**. The tab shows the focused pane's label in brackets.
Hover over the tab for the full title or search in **Agent Overview**. Searching
for **Pane 1** selects the actual pane number. Use **[Pane 1]** to find a label
with that name. A label never replaces a review target.

Leave the field blank to clear a label. Labels can contain up to 24
characters (96 UTF-8 bytes) after trimming spaces. By default, up to
256 temporary labels follow the same pane across detach and reattach
until you quit. Ordinary terminals and older helpers without stable
workspace identities have no pane labels.

Check **Remember this label on this Mac** to find that pane after quitting
and reopening AkiTTY. This choice applies to one label. Its text is saved
in plain text on this Mac, so leave out secrets. AkiTTY restores it only
when you attach the same workspace instance on the same host. A replacement
workspace gets fresh labels even if it reuses the name. The app can save
up to 256 labels for local and SSH workspaces combined.

Saved labels expire 30 days after each save. Reading a label does not extend its
lifetime. Ending a pane or workspace from AkiTTY removes the corresponding
labels. Uncheck **Remember** and save to keep a temporary label instead, or
choose **Shell → Current Workspace → Clear Saved Pane Labels…** to remove every
saved label. If the label file is unavailable, this menu also lets you retry
loading it. AkiTTY waits briefly for pending edits before it quits. If an edit
stalls, AkiTTY cancels the quit and leaves the panes open.

The bottom bar identifies **Local** or **SSH**, the workspace and the
focused pane. For example, **2/8** means this workspace holds two of its
eight possible panes. Choose the pending count to see the panes awaiting
review in that window. Select **All Panes** in Agent Overview to return
to the full list.

A number on a workspace tab counts pending human reviews across its
panes. A clock indicates a stale screen, a warning triangle a terminal
error, a stop symbol an exited shell, and a crossed-out bolt a lost
connection. Hover over the tab or use VoiceOver to identify the panes
and see all their alerts. A narrow tab can show just its pane number.
On very narrow tabs a dot stands in for the alert. The keyboard shortcuts
still work when the hints are hidden.
Selecting a tab does not approve a request.

Wait for the first screen before typing, pasting or dropping text.
**Connecting · Input unavailable** means the pane is still waiting for
that screen. **Live updates** means the helper sends change notifications.
**Polling** means AkiTTY checks periodically.

**Stale screen · Input may lag** appears if a refresh fails or takes
about two seconds. A quiet shell alone does not trigger this warning.
Typing and pastes can reach the shell late. Check the result before
repeating a command. The warning clears when the helper confirms the
screen, even if the contents haven't changed.

**Disconnected** leaves the last screen visible. Focus a pane and
choose **Text…** in the bottom bar to select or copy the last visible
rows. The sheet identifies the machine, workspace and pane. It shows
plain text with a line break between screen rows, including wrapped
rows. A notice explains when the text exceeds the 256 KiB limit.
Opening the sheet leaves the clipboard unchanged.

The disconnected view accepts no input, pastes or drops. **Close**
discards the old view. To return to the same shells, choose **Reattach…**.
Check the name and machine, choose **Check Workspace**, then review the
current status and choose **Reattach**. AkiTTY keeps the old screen if
you cancel, the check fails or another workspace now uses the same name.
While waiting for the machine you can choose **Cancel** in the bottom bar.
If the original helper supplied no workspace ID, **Attach…** opens the
general picker instead.

To find local work after quitting AkiTTY, press **⌥⌘A** and choose
**Local Workspaces…** in Agent Overview. The table counts only open panes.
This button checks the existing daemon on this Mac, even if your last
workspace used SSH or your filter shows no rows. Choose **Cancel** to stop
waiting. For an SSH workspace, use **Shell → Attach Workspace…**.

Choose **Attach** for a detached workspace. Review starts off unless you
select the local review checkbox. Choose **Show Window** to return to a
workspace already open here with its current review setting. For **Attached
elsewhere**, detach the other client first and list workspaces again.
If the selected window closes, choose again to make a new attachment.

**Attach Workspace…** shows the selected machine, listed pane count,
attachment state and whether every shell exited. Current helpers also show
the account limit and the approximate time since the last pane opened or
produced output. A quiet shell can still be working. When the list contains
several workspaces, choose one to enable **Attach**. Unavailable entries
are dimmed. To choose a different workspace from the one on a disconnected
screen, use **Shell → Attach Workspace…**. A listed workspace
that was ended and recreated under the same name requires a fresh choice.
Older helpers identify terminal-only workspaces by name. Check the name
and host before attaching.

| What you want to keep | What to do |
| --- | --- |
| All shells and jobs | Choose **Detach**, close the window or quit AkiTTY. Closing the last pane or the only tab also detaches the workspace. |
| The same layout after a disconnect | Choose **Reattach…** on the last screen or **Shell → Attach Workspace…** from any window. The app restores tab order, split widths and focus. Only one client can attach at a time. |
| Only the other panes | Use **⌘W** on a pane or close a tab. If other panes remain, review the pane numbers and confirm **End Pane** or **End Panes**. This stops the selected shells and removes their output. Cancel keeps them. |
| Output from a shell that exited | Reattach and resize the pane to review it. The shell stays stopped. |
| Nothing in that workspace | Choose **End…** or **Shell → Current Workspace → End Workspace…**. Check the host, name and number of shells in the confirmation. Ending removes the workspace and its output. AkiTTY shows a warning if cleanup needs more time. |

Ending a pane asks the shell and its foreground job to stop. If the shell
doesn't exit promptly, AkiTTY forces the shell and the current foreground
job to stop. Separate services and jobs running outside those process
groups can keep running. Stop them in the shell first if needed.

The host and daemon must stay running. Restarting either ends live sessions.
Scrollback comes from **Settings → Sessions** at creation, with a default of
5,000 lines and a range of 0–20,000 per pane. Exited panes count toward the
limits until removed.

For a local troubleshooting report, choose **Shell → Current Workspace → Export
Workspace Diagnostics…**. The JSON file records local or SSH mode, tab and pane
counts, display states, software rendering fallbacks, notification and timer
counts, snapshot replies and failures, and queue rejections. Counts cover the
remaining panes since this attachment began. AkiTTY omits names, addresses, IDs,
paths, commands and terminal content. You choose where to save it. AkiTTY does
not send the file anywhere.

AkiTTY 2.7.3 and older helpers support a single pane per workspace. The
current app can still attach to these helpers. For multiple panes, update
both ends and let the updated helper start after you have finished using
the old daemon. An older app cannot attach to a multi-pane workspace.

### Check a local project after reattaching

Use AkiTTY 2.8.0 or later on this Mac. No agent or SSH host is required.

1. Choose **Shell → New Workspace…** and enter a new test name. Leave
   SSH blank and request review off. Select **3 shells in 2 tabs** or
   **5 shells in 3 tabs** and choose **Create**. Check the counts,
   adjust a divider and select one pane. In bash or zsh, run
   `printf 'Shell %s\n' "$$"` and note its process number.
2. Run `sleep 20 && printf 'Finished in shell %s\n' "$$"` in that pane
   and choose **Detach** before it finishes. Wait 25 seconds. Press
   **⌥⌘A**, choose **Local Workspaces…** and attach the same workspace.
3. Check the tabs, divider, selected pane and completion line. If the
   screen is stale or disconnected, check the connection before sending
   input. In the same pane, run the first command again. The shell number
   should be the same before detaching, in the completion line and now.
4. To check the pane states, choose **Shell → Current Workspace → Export Workspace Diagnostics…**
   after the screens appear. This example assumes you saved the file in
   Downloads. From the root of this repository, use Python 3 and replace
   the quoted path with your saved file's path. For the five-shell layout
   change `3` to `5`.

```sh
python3 -IB scripts/check-workspace-diagnostics.py "$HOME/Downloads/akitty-workspace-diagnostics.json" --expect-active 3
printf 'Exit code %s\n' "$?"
```

The [offline check](../scripts/check-workspace-diagnostics.py) reads only
the report. With `--expect-active`, exit code 0 means the exported pane
count matched and **every pane** showed live updates or polling. Code 1
means the count or states differed. Code 2 indicates a problem with the
arguments, file access or format. You need a regular JSON file, up to
4 KiB. The checker rejects symbolic links. Without the option, a valid report returns 0
even for a disconnected workspace. Earlier failures remain in the counts.
The file cannot establish current connectivity, which processes survived,
latency or approval status.

When finished, choose **End…** and confirm the test workspace's name
and shell count. For further checks see the [keyboard and VoiceOver
guide](ACCESSIBILITY.md) and [measured limits](WORKSPACE_QUALIFICATION.md#workspace-release-checks).

### Review requests in a local workspace

Starting in AkiTTY 2.7.0, you can review requests in a new workspace on this Mac.
The option is off by default.

1. Use the signed Mac app. In **Settings → Sessions**, enable shell integration
   and use bash or zsh. Choose **Agent → Enable Local Agent Requests**.
2. In **Shell → New Workspace…**, leave the host blank and select **Review
   local agent requests while attached**. The checkbox starts off. Enabling
   requests for the app alone leaves existing workspaces unchanged.
3. Start a configured agent there, or select the workspace by name and pane ID
   in `akitty-agent list`. **Agent → Agent Overview** shows current activity,
   requests waiting for a decision and who has input.
   A request for another tab waits without switching tabs or taking input.
   Choose the pending count in the workspace bar, select the pane and
   choose **Show Terminal** to review it before it expires.
4. Check the workspace name, pane number, directory and exact command.
   **Run Once** queues the command at that pane's empty shell prompt. **Allow Once** on a
   Claude Code or Codex permission prompt returns your answer to that agent,
   which runs the tool itself. **Deny** is the default. Saved approvals and
   trusted client tokens cannot authorize workspace commands.
5. Choose **Agent → Reclaim Terminal Control** to type again. Reclaiming or
   closing the window cancels pending reviews. A job already running continues.

On **Attach Workspace…** or **Reattach…**, look for **local approvals**.
Select the checkbox again to receive requests, or leave it off to use only
the terminal. Choosing a different workspace clears the checkbox. Returning
to a window that is already attached keeps its existing setting.
That choice applies to all panes in this attachment, including
new splits and tabs. Each pane has its own input lease and approval. The
visible pane number is stable, but reattachment changes the opaque request
target. List panes again before requesting a command. If a receipt was lost, inspect the terminal and
check request status. Never resend just because the reply was lost.

Starting with AkiTTY 2.7.2, you can reconnect even if an app update removed
the running helper's original executable. Use **Attach Workspace…** to return
to the same shell while the compatible local helper is still running.
Select the review checkbox again to receive new requests. Pending reviews
from the previous attachment are canceled.

Older and terminal-only workspaces cannot be upgraded in place. If the running
helper predates approvals, finish the existing jobs and end those workspaces
before restarting the Mac. The new helper starts on demand.

### Use an SSH host

Use workspace protocol 1 on Linux. Build the helper from the same
reviewed revision as the Mac app. The macOS
download does not include a signed Linux executable. If your team supplies a
Linux build, use its trusted signing key and verification procedure to check
the signature and match the binary to its signed SHA-256 manifest **before**
running it. Stop if either check fails. Otherwise build it yourself on Linux
from a trusted checkout.

For an upgrade or rollback, let work finish, then explicitly end each workspace
you intend to retire. **Detach keeps shells running.** Stop the old daemon
through your service manager or ask the host operator to stop it once all
users of that account have finished. Stopping it ends all its remaining PTYs.
Keep the previous reviewed build available for rollback.

```sh
cargo build --release --locked -p akitty-core --bin akitty-workspace
target/release/akitty-workspace --capabilities
mkdir -p ~/.local/bin
install -m 755 target/release/akitty-workspace ~/.local/bin/akitty-workspace
cmp target/release/akitty-workspace ~/.local/bin/akitty-workspace
```

Make sure `~/.local/bin` is in the host's noninteractive `PATH`. Connect normally in a terminal first to verify
the host key and set up authentication that works without an interactive
password prompt. Then enter the SSH host alias or `user@host` in AkiTTY. Store
custom ports, jump hosts, and IPv6 addresses in your OpenSSH configuration.

From the Mac, replace `my-host` with that alias. Check the exact path and
the installed build without starting a daemon.

```sh
ssh my-host 'command -v akitty-workspace && akitty-workspace --version && akitty-workspace --capabilities'
```

Look for `scope` set to `installed_helper`, `os` set to `linux` and
`capabilities.protocol` equal to `1`. The Preview below needs
`capabilities.ssh_permission_protocol` equal to `3`. Development builds may
share a version number. Older helpers may lack these options. The app checks
the **running daemon** separately on connection. Its pane limits may be
lower than the installed helper's maximums. Replacing the executable
does not upgrade an existing daemon. If the running helper lacks support,
keep using the terminal with review off until you can finish the upgrade.
Restart a managed service explicitly, then reconnect.

The helper starts the per-account daemon on demand. Hosts configured to end
user services on SSH logout need a persistent user service running
`akitty-workspace serve` under the same account. Each optional starting directory
belongs to the selected machine. **⌘F** searches the workspace pane. Agent
Overview shows SSH and terminal-only workspaces. SSH never forwards the
local agent socket. A new SSH attachment starts with reviews off. The current source
build lets [Shortcuts attach, list, inspect or focus panes](SIRI.md#use-an-attached-workspace-in-shortcuts).
The interactive attach action asks you to confirm the machine and workspace.
It starts new attachments with agent requests off. **Request Command**, **Find in All Terminals**,
clipboard escape requests, the Dock's **New Tab** and saved window layouts
remain unavailable for workspaces.

### Review a remote Bash permission request

**Preview** requires [matching versions](#use-an-ssh-host) on the Mac
and Linux host. This option is unavailable in the 2.7.3 release. Only enable
it on a trusted host and account.

1. On Linux, configure one command hook for the agent's `PermissionRequest`
   event with matcher `Bash`. For [Claude Code](https://code.claude.com/docs/en/hooks)
   use `akitty-workspace permission-hook claude-code`. For
   [Codex](https://learn.chatgpt.com/docs/hooks) use
   `akitty-workspace permission-hook codex`. Use the installed absolute path
   if the helper is outside the agent's PATH. Allow at least 60 seconds for
   the hook. The app leaves your remote configuration untouched.
2. Attach to the SSH workspace. Select the pane where the agent will run.
   Choose **Agent → Review SSH Agent Requests (Preview)…** and check the destination,
   workspace and pane number before choosing **Review This Pane**. Press
   Escape to cancel. Return alone leaves review off. Agent
   Overview shows **SSH permission review (Preview)** when the connection is ready.
3. Run the agent directly in that pane. Check the exact Bash command in each prompt.
   **Deny** is the default. **Allow Once** returns a single answer to the
   agent. AkiTTY never types the command. The agent name, directory and
   reason are reported by the remote host.
4. To stop, choose **Agent → Stop Reviewing SSH Agent Requests** or **Stop
   SSH Review** in Agent Overview. Detach, reclaim and disconnect also stop
   reviews. Start again explicitly after reconnecting.

The helper accepts one request per pane at a time for up to 45 seconds.
If the agent starts a separate Linux session for its hook, the helper
needs access to the session leader's and launcher's status under `/proc`.
Extra session layers such as a separate terminal multiplexer can prevent
the helper from identifying the pane.
If a request expires or cannot be shown, the agent follows its own
permission settings. Check its prompt. If an answer is unconfirmed, re-enable
review in the original SSH pane and choose **Check Receipt** in Request
History during this app launch. A receipt confirms only that the helper
sent the answer. Check the agent's result before taking further action.

## Keep a shell within reach

Choose **Window → Toggle Quick Terminal** to show or hide a separate terminal
window. To toggle it from any app, open **Settings → Keyboard**, turn on
**Enable global quick terminal**, select a shortcut, then click **Apply**.
The window appears on the display under the pointer. Hiding it keeps its
shells, tabs, and scrollback available next time you show it.

## Use a terminal from your phone

The [Remote Control manual](REMOTE_CONTROL.md) walks through setup, the phone
controls and troubleshooting step by step.

Choose **Shell → Share Pane to Phone…**, or **Remote Control…** in the command
palette (**⇧⌘P**), to share a terminal pane. You can share with up to
4 phones at once, each with its own QR code, code, approval, tunnel and up to 16
panes. A pane is on one phone at a time. You can share attached local and
SSH workspace panes once they have live screens. Confirm the SSH destination
on the Mac. The phone uses that connection and shows an **SSH** marker.
Detach, connection loss, a stale screen or exit removes the pane. Reattach
and share again to resume.

To work without an open terminal window, choose **Shell → Share Detached
Workspace…** on the Mac. Leave the host blank for this Mac or enter the SSH
destination. Choose an available workspace and check the panes by tab and
pane number. The Mac reserves the whole workspace for this phone share and
keeps agent requests off. Pair and approve as usual. **Stop Sharing** releases
the workspace and keeps its shells running. **Open on Mac** ends sharing
and opens the full layout in a terminal window.
[Background sharing and recovery](REMOTE_CONTROL.md#share-a-detached-workspace)

If `cloudflared` is not installed, the panel offers two choices.
Click **Download cloudflared** to fetch Cloudflare's signed cloudflared
2026.12.2 (about 20 MB) from GitHub; AkiTTY checks its pinned SHA-256 and
Cloudflare signature before installing it at `~/Library/Application
Support/Akitty/cloudflared/2026.12.2/cloudflared`, then tries again
automatically. To set it up before you share, use **Settings → Remote Control**.
Or install it with Homebrew:

```sh
brew install cloudflared
```

A Homebrew or `PATH` installation still works and takes precedence over the
app-managed copy, which is checked against its Cloudflare signature before
every launch.

The Remote Control panel shows a QR code once Cloudflare has published the
tunnel address. This usually takes seconds, but AkiTTY waits up to 30 minutes
and shows the time. Scan the code with your phone's camera; the
code works once and expires after 5 minutes. Compare the 6-digit code on your
phone with the one in the panel, then click **Allow** to let the phone see the
checked panes and their last 200 lines and type or paste into them. With
several phones shared, each panel is titled with its phone, for example
**Remote Control — Phone 2**, and its buttons read **Allow Phone 2** and **Deny
Phone 2**. **Return** does not approve while several panels are open, so a
keypress cannot approve the wrong phone. Panels open slightly offset from each
other.

Use **Shared panes** in the panel to choose up to 16 panes for that
phone. Each checkbox is labelled with the pane's current title (**Terminal**
when it has none). Ticking adds the pane; unticking removes it and revokes
access immediately. The checkbox of the only remaining shared pane is disabled,
and unchecked boxes are disabled when 16 panes are shared. With several phones
shared, panes on another phone appear unchecked and disabled with that phone's
number, for example **zsh — Phone 2**. **Shell → Share Pane to Another Phone…**
starts another phone share for the focused pane, up to 4 phones. **Add Pane to
Phone Share** adds the focused pane. With several phones, **Add**, **Show** and
**Stop** list **Phone 1** to **Phone 4**, and **Stop** also has **Stop All
Sharing**. The panel's checkboxes and the Shell menu add panes when several
phones are shared; the palette's **Add Pane to Phone Share** works with one
phone only. **Show Remote Control…** only opens the panels. Closing a panel
does not stop sharing: a phone icon stays in the menu bar, and shared panes and
their tabs are marked, until you stop that phone share. Stopping one phone
leaves the others running. The phone starts in **Single** on the first pane
added. Tap the title for **Split** (two panes) or **Grid** (three or four).
Tap to focus a pane or double-tap to expand it. The focused pane has a blue
border and receives all input, Paste and History. Other tiles refresh more slowly.

On the phone, the page fits the selected pane to the phone's width with sharp
text. Pinch with two fingers to zoom in (up to 4x) and drag to pan; while
zoomed, the view follows the cursor unless you panned in the last 3 seconds.
Tap **Fit** in the top bar to return to the fitted width. The top bar also shows
the pane's title and the **Paste** and **History** buttons.

When more than one pane is shared, the title button ends with **▾ 1/3**; a
pane without a title is shown as **Terminal 2** (its number). Tapping it opens
a pane list, and narrow **‹** and **›** buttons on either side switch to the
previous or next pane, wrapping around. Swiping left or right across the top
bar also switches panes. Each row shows the pane's title with **Agent** and
**Exited** badges when they apply; pick a different pane to switch, pick the
current pane to just close the list, or tap **Close**. Each pane remembers its
own zoom. Switching resets the pan position, closes History and any paste
sheet, cancels a clipboard read and clears **Ctrl** and **Alt**. Finish
composing text before switching. A pane change or disconnect discards
unfinished text and stops held keys. The phone accepts up to 4 switches
per second and returns to the last accepted pane if you switch too fast.

- **History** fetches up to 200 recent lines of the selected pane from the Mac
  on request, at most once every 2 seconds across all shared panes, and shows
  them as plain text without colours (at most 16 KB). Those lines are sent to
  the phone, so they also pass through Cloudflare. Long-press to select and
  copy text, or tap **Copy All**.
- **Paste** reads the phone clipboard for the selected pane; the browser may
  ask for permission or show a Paste button. If the browser does not allow it,
  a paste sheet opens: long-press in it, choose Paste, then **Send**. With a
  hardware keyboard, ⌘V or Ctrl-V also pastes. Pastes are limited to 16 KB and
  2 per second, use the pane's bracketed paste, and text with line breaks or
  control characters asks for confirmation on the phone first. Like typing,
  pasting is refused while an agent controls the pane.

The key bar above the keyboard sends **Esc**, **Tab**, **Ctrl**, **Alt**,
arrows, **^C**, **Home**, **End**, **PgUp**, **PgDn**, and `| ~ / -`, and
scrolls sideways. **Alt** prefixes the next input with ESC and can combine
with **Ctrl**. Hold the arrow keys to repeat. While an agent controls the
selected pane, a bar above the key bar says typing is paused and approvals
stay on the Mac.

After you click **Allow**, the phone reconnects by itself for up to 2
minutes if the connection drops, for example when the phone locks, you
switch apps, the network changes, or Safari reloads the page. The phone
keeps the last screen visible but dimmed, shows **Reconnecting…**, and
blocks typing, pasting, History and pane switching until it is back.
Nothing typed while disconnected is queued or sent later. The Mac panel
shows **Phone disconnected. Waiting up to 2 minutes for it to reconnect.**
while **Stop Sharing** and the shared pane list remain available. After
a successful reconnect, the phone shows the live screen again and the
panel returns to its normal live message.

**Cloudflare can read this session while it is shared.** The phone still
cannot use approvals, resize the pane, or scroll the live screen into older
scrollback beyond the 200-line History view, and typing and pasting are not
sent while an agent controls the selected pane. Choose **Stop Sharing** to end
that phone's share; stopping one phone leaves the others running. Sleeping the
Mac, locking the screen or quitting AkiTTY stops every phone share, and **Stop
Remote Control** in the Dock menu stops them all. If the phone does not
reconnect within 2 minutes, or the connection drops before you click **Allow**,
that phone's share ends immediately and the phone shows **Session ended**; scan
a new QR code on the Mac to share again. The session's 5-minute idle or
60-minute total limit also ends that share. Closing one shared pane removes it
from that phone, and sharing with that phone ends when its last shared pane
closes.

## Make the terminal work the way you want

| Setting | Where to find it |
| --- | --- |
| Default font, CJK font, size, colours, and cursor | **Settings → Appearance**. **Match System** uses AkiTTY Light or Dark to follow macOS. Use **⌘+**, **⌘−**, and **⌘0** for the current pane's zoom. |
| Shell, starting directory, and scrollback for new sessions | **Settings → Sessions → New Terminals**. Scrollback is 0–20,000 lines. |
| Shell integration and folder-aware command suggestions | **Settings → Sessions → New Terminals**. Shell integration supports bash and zsh. |
| Bell and error sounds (all off by default) | **Settings → Sound**, or type `sound`, `bell` or `beep` in the command palette |
| Clipboard prompts | **Settings → Sessions → Clipboard** |
| Option-as-Alt and status messages from programs | **Settings → Keyboard** |
| Update reminders | **Settings → Updates**, or **AkiTTY → Check for Updates…** for a manual check. |

### Sounds

AkiTTY is silent by default. Tabs that ring the bell while out of view still
show a bell indicator until you view them, and errors still appear in the status
capsule. To hear sounds, open **Settings → Sound**, then
turn on either or both:

- **Play a sound when a program rings the bell**: the terminal bell (`BEL`), at
  most once a second.
- **Play a sound for errors**: a failed terminal action, or a ⌘ shortcut that
  does nothing.

Click **Apply**. **Play Sample** plays the macOS alert sound so you can check its
volume, which follows **System Settings → Sound → Alert sound**. These settings
apply to open terminals and are saved across restarts. If you turned on
**Silent mode** in an earlier version, both sounds stay off.

### Display setup

AkiTTY is designed for Macs with ProMotion displays. On a supported MacBook Pro,
open **System Settings → Displays** and choose **ProMotion** under **Refresh Rate**
to enable adaptive refresh up to 120 Hz. [Apple display setup](https://support.apple.com/en-ie/102297)

### Folder-aware command history

For folder-aware history in an integrated zsh 5.9+ shell, type the start of
a command and press **Tab**. Matches from this folder come first. Use
**↑/↓** to preview, **Return** to place a match on the command line, and
**Return** again to run it. Toggle **Command history on Tab and Up/Down
(zsh)** or select **Clear History** in Sessions to manage these suggestions.
[History behavior and storage](ARCHITECTURE.md#zsh-command-history)

## Work with an agent

Open **Agent → Agent Integrations… → Quick Start** and choose your CLI.
**Enable Requests and Open** configures AkiTTY's hooks or MCP server, enables
Local Agent Requests across AkiTTY for this app launch, and opens a fresh terminal. If the CLI
is missing, open its install instructions and then choose **Check Again**.
Complete any sign-in or hook trust prompts in the CLI itself.

For a desktop assistant or another shell-capable agent, copy the
companion path from **Desktop Apps and Other Agents**. Enable **Local Agent
Requests**. The agent can ask to open one fresh terminal with `akitty-agent
new-pane` when your existing panes are busy. Approve opening the terminal and
review later commands in their own approval sheets by default.
Use **⌥⌘A** to open Agent Overview. Select a row and choose **Show Terminal**
to see its output. **Last agent report (unverified)** shows who reported
activity and how long ago AkiTTY received it. A quiet agent may still be
working. If you reply to a waiting agent, **Reply or interrupt** shows
whether the terminal accepted your input or interrupt. Check the pane for
the result. **Control (host)** shows who can type. **Approvals (host)** counts
down the open sheet or shows how long the oldest queued request has waited.
Search for a workspace, host, pane, terminal, reported agent or state.
For example, **Pane 1** excludes **Pane 10**. Combine this with **Needs Input**,
**Failed**, **Completed** or **Unread Only**. **Next Needing Attention** stays
within the results. **⌥⇧⌘A** cycles through approvals, waiting agents and
unread results across all panes without changing your filters. An open
approval uses its existing approval sheet.

### Find a request and check its receipt

Choose **Request History** in Agent Overview or **Agent → Agent Request
History** to find a command or a permission request by ID, terminal, pane or
workspace. Combine a status with the last hour, 24 hours or seven days
from receipt. The agent menu selects permission requests by the name
reported during this launch. The name is unverified. Command requests
and saved summaries carry no reported agent.

Pending requests come first, with their remaining time. In a local
workspace, select a waiting request and choose **Cancel Request** to
remove just that item before review. A permission hook receives no answer
when you cancel. The agent may ask again in its own interface. To deny
permission explicitly, use **Deny** on the approval sheet.

Once review begins, **Cancel Request** becomes unavailable. Choose
**Show Approval** to bring an existing sheet forward. Only that sheet can
answer the request. The list includes the last 256 finished requests from
this launch. It omits command text.

To keep a record across launches, choose **Save Summaries…** and confirm.
Saving starts off. Once enabled, AkiTTY keeps up to 1,024 completed
requests on this Mac for 30 days from receipt. If AkiTTY is closed when
a summary expires, it removes the summary on the next launch. Each summary
contains the request ID, a unique record
identifier, the time received, target and request types, decision and outcome.
Client apps can choose request IDs, so avoid putting private information in
them. The summary omits commands, paths, hostnames and workspace names.

**Earlier Summaries** shows entries with no detailed record in this launch.
They have a **Saved** label and a date. You cannot answer old requests or
check receipts from a saved summary. **Stop Saving and Delete…** removes the
summary file. This leaves the current launch's detailed requests,
[event log](AGENT_NATIVE.md#timeline-storage-and-export) and saved Bash
approvals intact. If saving pauses, restore access and choose **Reload**
to read the last saved file. Some recent entries may be missing.

**Permission allowed** means AkiTTY approved a request for the agent to run
its own tool. **Input queued** means the terminal accepted input. Check the terminal
for the actual result. If the outcome is unknown, do not resend the command.
For a local workspace, reattach to the original workspace with reviews on,
enable Local Agent Requests, filter by **Initially Unknown**, select the
request and choose **Check Receipt**.
This reads the daemon's record without typing anything. An absent receipt
cannot tell you whether the command ran. For an SSH hook, enable review in
the original pane to check whether the helper sent your answer. The decision
column records your choice, even if the status says delivery was cancelled.

### Review a command or permission prompt

When the approval sheet appears, review the command and pane. The sheet shows
how much time remains within the two-minute request lifetime. For a local
command request, **Run Command** queues the command at the target shell's
empty integrated prompt. Inspect the output and click **Reclaim Input** to type
in the pane again. A process already running keeps going. For a supported Claude Code or Codex Bash
prompt, **Allow Once** returns the decision to the agent. Where available,
**Always Allow** saves approval for the exact command from that agent in the
reported directory. To clear saved approvals, open **Settings → Agents** and
choose **Clear Saved Bash Approvals**.
[Agent setup and approvals](AGENT_NATIVE.md#set-up-an-agent)

To allow a named client to run local requests without a sheet, use **Settings
→ Agents → Trusted agents**. Confirm the warning and give the copied token to
that client's companion process through `AKITTY_AGENT_TOKEN`. The pane shows
the trusted client and **Reclaim Input**. Agent Overview marks the auto-approval.
**Revoke** cancels the client's queued requests immediately. Commands already
dispatched can still run. Trust expires when AkiTTY quits.
[Trusted client setup](AGENT_NATIVE.md#trusted-agents)

### Run and review an agent task

1. From a terminal in a local Git repository, choose **Agent → New Agent Task…**.
   Enter a new branch name and a review base such as `HEAD` or `main`, or choose
   an existing worktree in the same repository. Choose an installed CLI or
   **Shell only**, plus a profile. Select the integration checkbox to set up the
   chosen CLI and enable Local Agent Requests for the current app launch.
   Automatic CLI launch uses an integrated bash or zsh prompt.
2. AkiTTY opens **Agent**, **Tests**, and **Logs** panes in the checkout. Run your
   usual test and log commands there. New worktrees are under
   `~/Library/Application Support/Akitty/Worktrees`. Closing a task leaves its
   worktree and branch on disk.
3. Use **Agent → Review Agent Task…**, or **Review Task** in Agent Overview,
   to inspect tracked changes against the commit resolved at task creation.
   When the Git index differs from the working tree, review shows both snapshots
   against that commit. Untracked files are listed by name. **Tests** shows retained command
   output and shell-reported status from the Tests pane; choose **Refresh**
   after running another command.
4. Select the relevant diff text and optionally add a review note.
   **Copy Feedback and Show Agent** copies the feedback and focuses the task's
   Agent pane. Paste and submit when ready.

Enable **Reopen Windows and Agent Conversations at Launch** to keep task
associations when you quit. Reopened panes start fresh; resume the saved agent
conversation from its own pane.

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Settings | ⌘, |
| New window / new tab | ⌘N / ⌘T |
| Split / close pane | ⌘D / ⌘W |
| Select tab 1–8 / select last tab | ⌘1–⌘8 / ⌘9 |
| Next / previous tab | ⇧⌘] / ⇧⌘[ |
| Next / previous pane | ⌥⌘→ / ⌥⌘← |
| Enter or exit full screen | ⌃⌘F |
| Restart terminal | ⇧⌘R |
| Command palette | ⇧⌘P |
| Find in current pane | ⌘F |
| Find next / previous | ⌘G / ⇧⌘G |
| Find in All Terminals | ⌥⌘F |
| Increase / decrease / reset pane font size | ⌘+ / ⌘− / ⌘0 |
| Agent Overview | ⌥⌘A |
| Next agent needing attention | ⌥⇧⌘A |

To reorder the selected tab, press **⇧⌘P**, type `move tab`, and choose
**Move Tab Left** or **Move Tab Right**. The same commands appear in
**Window**. To move a background tab without switching to it, use that
tab's context menu. Each move goes one position and stops at the edge.
The current split keeps focus and the Find field keeps its selection.
Reattaching a persistent workspace restores the saved order.

The command palette (**⇧⌘P**) floats over the window. It lists window, tab,
pane, agent and app commands with their shortcuts; Return or a click runs one,
and Escape closes it. It searches command names and keywords. For example, type
`zoom` to find the font size commands or `theme` to open Settings. Matches on consecutive letters rank
before matches that skip letters. The accessibility guide covers keyboard and
screen-reader use in Agent Overview, approval sheets, and terminal panes.
[Accessibility](ACCESSIBILITY.md) · [Siri and Shortcuts](SIRI.md) ·
[Terminal compatibility](COMPATIBILITY.md)
