# Native agent workflows

AkiTTY can show your agents' reported activity, ask you to review commands, and
offer to resume a reported conversation when you reopen your workspace.
[AkiTTY user guide](USER_GUIDE.md) · [Release notes](releases/)

## Set up an agent

1. Open **Agent → Agent Integrations… → Quick Start**. Choose the CLI.
   **Enable Requests and Open** sets up that CLI's hooks or MCP server,
   enables Local Agent Requests for this launch, and opens a terminal. If the
   CLI is missing, open its install link and choose **Check Again**. A single
   row still has **Install**, **Reinstall**, and **Install Instructions…**.
2. Choose **Agent → Enable Local Agent Requests** or click **Turn On**
   in **Settings → Agents** when Quick Start has not already enabled them.
   To enable them on future launches, select **Turn on when AkiTTY starts**.
3. Start a new agent session in an AkiTTY pane. For Codex, run `/hooks`
   and trust the installed hooks first.
4. Open **Agent → Agent Overview** (**⌥⌘A**) to see the pane's reported
   conversation, its input owner, and its approval queue. Filter for
   **Needs Input**, **Failed**, **Completed**, or **Unread Only**. Select the
   pane and choose **Show Terminal** to see its output. **⌥⇧⌘A** jumps to the
   next pane that needs attention.

**Agent → New Agent Task…**, or **New Worktree Task…** in Quick Start, opens
Agent, Tests, and Logs panes for a Git worktree. Review and feedback are in
the [user guide](USER_GUIDE.md#run-and-review-an-agent-task).

### What an approval does

| Sheet action | When it appears | What happens after you approve |
| --- | --- | --- |
| **Allow Once** | A supported Claude Code or Codex Bash permission prompt | AkiTTY sends the decision to the agent. The agent runs the command using its own sandbox and permissions. |
| **Always Allow** | An eligible Claude Code or Codex Bash permission prompt in an ordinary pane with a reported absolute directory | AkiTTY sends an allow decision and remembers it for the same agent, exact command, and reported directory across launches. |
| **Run Command** | A command request for an ordinary pane that requires human approval | AkiTTY queues the exact command at the target pane's idle, integrated bash or zsh prompt. The pane stays under agent control until you reclaim input. |
| **Run Once** | A command request for an opted-in local workspace | The local daemon rechecks the attachment, shell and directory before queuing that one command. Reclaiming input or detaching clears the input lease. |

Review the command and target in the sheet. **Deny** is the default. After
**Run Command**, check the terminal for the result and click **Reclaim Input**
in the pane's **Agent controls input** capsule. **Agent → Reclaim Terminal
Control** does the same. A command already running keeps going. Ordinary agent subprocesses and file tools use the
agent's existing permissions. [Client-specific setup](#agent-integrations) ·
[Local request scope](#local-request-protocol-and-trust-boundary)

## Responsibilities and scope

| Component | Responsibility |
| --- | --- |
| AkiTTY UI | Terminal UX, report presentation, approval and human input reclaim |
| Native trusted host | Validates the local request, acquires input control, binds and dispatches an exact one-shot authorization |
| Local event store | Bounded metadata, sources, command fingerprints, retention/gap markers and human export |
| Optional future policy provider | Policy decisions under an explicit command-operation contract |
| Optional future evidence integration | Correlates executor observations and independent validation results |

The existing ax-trust governance contract concerns `llm://` resources; it is not
an installed shell-command policy engine. AX Code evidence records its own runtime;
third-party events need an explicit integration. Neither integration is required or
claimed here. The local agent bridge works with ordinary panes and explicitly
enabled attachments to [local workspaces](USER_GUIDE.md#review-requests-in-a-local-workspace).

### Persistent workspace approvals

The signed Mac app accepts local workspace requests only while both Local
Agent Requests and the current attachment's review option are on. Agent
Overview also shows terminal-only and SSH windows. Neither appears in the
local agent socket's pane list. [Workspace App Intents](SIRI.md#use-an-attached-workspace-in-shortcuts)
can open the attachment picker, list, inspect or focus a pane independently
of this socket. An attachment opened through Shortcuts starts with reviews off.
The **Request Command** shortcut, saved window layouts and worktree task
creation still exclude workspaces.

Each workspace list entry includes `local_workspace` and reports
`execution: "request_requires_human_approval"`. Layout-capable attachments
also include `workspace_pane`, a number for display within that workspace.
After a failed screen refresh, `workspace_screen_stale: true` means the
input lease flag is the last observation. The app reports `shell_ready: false`,
withholds the directory and uses a generic title until a successful refresh.
Each shell has a separate queue, input lease, control channel and receipt
history. Closing one pane leaves the others attached. Use the opaque
`pane` ID for a request. The name can be reused after ending a workspace. Reattachment
changes the ID and starts with requests disabled. A valid trusted token
targeting a workspace returns `workspace_requires_human`. Use a client without
`AKITTY_AGENT_TOKEN`. The bridge never silently drops a supplied credential.
The workspace helper removes any inherited client token before starting a shell.

Hook callers are associated by their controlling terminal or a verified
ancestor. Claude Code and Codex Bash prompts in workspaces always require a
fresh answer. They cannot save or reuse **Always Allow** rules. Their tools
execute under the agent's permissions. The host verifies the hook still
belongs to the attached terminal before returning an allow decision. Agent
names, conversation IDs and activity remain untrusted reports.

Command requests share the ordinary per-pane queue and deadline. A request
for an unselected local workspace tab waits for the user to reveal it.
Waiting neither selects the tab nor acquires an input lease. The deadline
keeps running. **Cancel Request** in Request History applies to just one
waiting local workspace command or permission request. It stops being
available before the app reserves the window. A cancelled hook returns no
answer, leaving the agent's own prompt in place. A review already on screen
is cancelled if its target leaves the window.

For a command, the daemon acquires the lease before the sheet opens.
The sheet distinguishes the
kernel-reported shell directory from the shell's own report. The app records
the command fingerprint and approval before asking the daemon to dispatch.
Reclaim, detachment, loss of either channel or stopping requests invalidates
pending work. Previously queued PTY input may still run. No command is
retried automatically.

The app records session, attachment and request identifiers, command hashes
and queue acknowledgements. The daemon remembers up to 4,096 reviewed command
IDs per workspace lifetime and refuses more reviews once full. It retains
the last 64 outcomes in memory. For a lost reply, `status` in the same app
launch can include `workspace_receipt: "dispatched"` after reattaching with
reviews enabled to the same instance. The original state remains
`outcome_unknown`. A dispatch receipt establishes only that input was queued.
Check the terminal before deciding what to do next.

### Remote Bash permission hooks

The current Preview lets you [enable review for one SSH pane](USER_GUIDE.md#review-a-remote-bash-permission-request).
It works independently of Local Agent Requests. A remote operator configures
the matching Linux helper as a Bash `PermissionRequest` hook. The helper reads
up to 1 MiB of JSON on standard input and accepts only a command with an
optional description. Unsupported tool options and Codex network requests
stay with the agent. A missing daemon, expired review or disconnect produces
no approval. Clients retain their own permission behavior when the hook
prints nothing. The helper never queues PTY input or grants an input lease.

The native review uses the selected SSH destination, workspace and pane.
Launch the agent directly in that pane. The daemon supports a hook that
shares its shell session or starts one child session from it. A child
session needs readable Linux process records and a live launching process.
The agent label, directory and explanation come from the remote account.
The remote host and account must be trusted. Other programs running there
can report events, and the agent remains responsible for execution. This
does not provide process isolation or mandatory policy enforcement.
The Mac's local agent server, tokens and MCP bridge stay local.
[Wire contract](ABI.md#ssh-workspace-permission-protocol)

## See what each agent is doing

With an agent's integration installed and Local Agent Requests on, Claude Code,
Codex, Grok, Kimi Code and AX Code report each turn through their own hooks (AX
Code through its plugin), so you can run several agents in background tabs and
see which one needs you:

| Tab mark | Reported when |
| --- | --- |
| Working (dot) | You submit a prompt (AX Code: its conversation is busy). |
| Waiting for you | The agent shows a permission prompt or question: Claude Code `permission_prompt` or `elicitation_dialog` notifications, Grok and Kimi Code `permission_prompt`, AX Code `permission.asked` or `question.asked`. AkiTTY bounces the Dock once when it is in the background. |
| Finished (dot) | The turn ends (`Stop`; AX Code `session.idle`) while the tab is out of view. Showing the tab clears it. |
| Error | The turn failed (Grok and Kimi Code `StopFailure`; AX Code `session.error`). Showing the tab clears it. |

Agent Overview keeps the conversation ID and the **Last agent report
(unverified)** in separate columns. For example, **Grok · waiting for you ·
2m ago** means AkiTTY received that activity two minutes ago. A repeated
activity report updates the age. Typing, a session start and a late report
from a retired reporter cannot refresh it. An agent can work quietly or
disappear while its shell remains open. Silence alone cannot distinguish them.

When you respond to a waiting agent, **Reply or interrupt** shows **Input sent**
once the terminal accepts your input. Escape or Ctrl-C can show **Interrupt
sent**. The tab mark can change immediately. Only a new activity report tells
you what the agent reported next. The pane keeps these hints in memory and
clears them on a new activity report, a conversation change or end, a shell
exit or a workspace disconnect. Sub-agent turns are not reported. Reports are unverified,
like every program report: they change only the tab, the Dock and Agent
Overview. Codex has no notification hook; its Bash permission prompts already
appear as AkiTTY sheets. Muse Code and AGY report conversations only.

Integrations installed by an earlier version show **Reinstall**. After
reinstalling the Codex hooks, run `/hooks` in Codex and trust the changed hooks.

## Observe programs

AkiTTY accepts [OSC 7501 revision 0.4](https://www.superlogical.com/rex/docs/build/program-status)
independently of OSC 771. A program can report `idle`, `working`, `blocked`, `done`
or `error`, with hierarchy, app identifier, description and progress. `clear` removes
a record subtree. Reports are not authenticated identities or verified results.

The pane status capsule prioritizes OSC 7501 reports, then falls back to OSC 771 text.
Program reports always use the capsule's neutral style; only the host's own input
lease shows the orange, opaque **Agent controls input** capsule with a
**Reclaim Input** button. It stays available when the pane uses software rendering.
Tabs show reported waiting, failure, completion or work. OSC 771 sprites remain
available while work is reported. Agent Overview separates program reports,
host input ownership, the execution-request entry and the shell's state. Its
execution column does not imply interception of ordinary program operations.

The existing **Allow programs to set the status bar** preference gates new OSC
7501 reports and capability replies as well as OSC 771 updates. Existing records
retain their normal lifecycle. Protocol details are in [ABI.md](ABI.md).

To see a report yourself, enable **Settings → Keyboard → Allow programs to
set the status bar**, open **Agent Overview**, and run the following in a pane.
The pane reports work for five seconds, then reports completion.

```sh
{
  printf '\033]7501;state=working:app=demo\007'
  sleep 5
  printf '\033]7501;state=done:app=demo\007'
}
```

## Request a command from a local agent

1. In the running native app, choose **Agent → Enable Local Agent Requests**.
   This is off at every app launch unless you choose **Turn on when AkiTTY
   starts** in **Settings → Agents** (off by default).
2. Use the bundled companion to list panes:

   ```sh
   "$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent" list
   ```

3. Choose an idle pane with `shell_ready: true` and `input_agent_controlled: false`.
   If you need a fresh shell, ask AkiTTY to open one:

   ```sh
   "$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent" new-pane
   ```

   Approve **Open Terminal** in Agent Overview. AkiTTY opens one window using
   your default shell and starting folder, waits up to five seconds for an
   integrated prompt, and returns its `pane` and `shell_ready`. If the shell is
   still starting, check `list` before submitting a command. A shell without
   bash/zsh integration may remain unready. Pane creation accepts no arguments
   and may report `busy` while another approval is showing. If the reply is
   lost, check the window list before another creation request.
4. Copy the opaque `pane` value (`<launch-id>/<number>`) from `list` or
   `new-pane`, then request the complete shell command:

   ```sh
   "$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent" request '<pane-id>' 'git status'
   ```

5. With the default approval policy, review the exact command, target terminal and unverified shell directory in the
   native sheet. Deny is default. Long commands have selectable, scrollable text.
   Requests require an integrated, unedited local bash/zsh prompt; a pane occupied
   by a TUI, password prompt or other foreground work is not a supported target.
6. An accepted receipt confirms that AkiTTY queued the input once. Review the
   terminal, then click **Reclaim Input**. Input remains
   leased until human reclaim or an explicit trusted-host release. Reclaim does
   not stop the command; interrupt or close the pane separately when necessary.

Any agent able to run the companion can use this opt-in path without changing its
core. For example, ask an agent to list AkiTTY panes, select an idle integrated
shell and submit a command through `akitty-agent request`. This is an adapter
example, not automatic interception or a claim of vendor-certified integration.
The same agent's normal subprocesses and file tools remain outside this path.

### Trusted agents

**Settings → Agents → Trusted agents** starts off. To enroll a client such as
Grok Bot, enter a name, click **Trust Client…**, read the warning, then select
**Trust and Copy Token**. The copied token lets its holder run commands in any
eligible AkiTTY pane without a per-command sheet while Local Agent Requests is
on. The shell runs the command with your account's permissions. AkiTTY clears
the copied value after one minute if the clipboard still holds that entry.

Pass the token to that client's companion process as `AKITTY_AGENT_TOKEN`.
For example, after copying the token, run the following from zsh in a dedicated
test shell. The read hides the token and keeps it out of the command history.

```zsh
read -rs 'token?Paste the trusted agent token and press Return: '
AKITTY_AGENT_TOKEN="$token" "$HOME/Applications/Akitty.app/Contents/MacOS/akitty-agent" request '<pane-id>' 'printf trusted-agent-check'
unset token
```

A direct socket client can send `trust_token` on `request` for an ordinary pane. A dedicated MCP
bridge can receive the same environment variable at launch. Claude Code and
Codex Bash permission hooks use their own approval rules. New pane creation,
Siri and Shortcuts require human approval. A missing token uses the default
human approval flow. A supplied invalid token, including an empty value, returns
`invalid_trust_token`.

The same one-line command validation, pane readiness and input lease apply.
Agent Overview shows accepted trust decisions under **Execution entry** and the
timeline records the client label and auto-approval. The pane displays **Trusted
agent** with the client name and **Reclaim Input**. Reclaim gives you typing
control. A running command continues. Trusted clients can have up to four
requests pending each and can admit up to 12 requests in a rolling minute, in
addition to the shared queue limits.

Click **Revoke** beside the client to invalidate the token immediately, cancel
its queued requests with `trust_revoked`, and prevent further dispatch under
that enrollment. A command already dispatched can still run and retains its
input lease until you reclaim. To rotate a token, revoke the entry and enroll
the client again. Trust and tokens expire when AkiTTY quits.

### Several agents at once

Requests for different panes wait in one approval queue. Each pane keeps its own
first-in, first-out list of at most 8 requests, and AkiTTY holds at most 64 in
total; a request beyond either limit is refused with that reason and nothing is
queued. Only a pane's oldest request is shown. One window shows one sheet at a
time, so split panes in the same window take turns. A queued request holds no
input lease: the pane stays usable until its sheet appears, and the shell must be
an idle integrated prompt at that moment. After an approved command, the pane
stays leased until you reclaim it; its next request waits for that (still within
its 120 seconds) instead of failing.

A request may name another pane than the one its program runs in, for example an
agent in one pane asking for a command in an idle shell pane. It queues on the
pane it names, and the sheet says where it came from and where it runs:
**Requested by a program started in this pane** (and that it runs there),
**… started in another pane, Terminal N** (and that it runs in the named pane, not
the requesting one), or **Requested by a program outside every AkiTTY pane**.
Program-set titles are not shown there, since any program can set one. The
source is the pane whose terminal the caller, or its nearest ancestor with a
terminal (up to 16 levels), uses, as for hooks, never what the request says, so
a server an agent started counts as that agent's pane. The event timeline records
`source_pane_session_id`, or `source: outside_panes`.

The first visible approval selects its target tab, brings its window forward,
and focuses the sheet. Later approvals can attach to other visible windows
without taking focus. The Dock badge shows how many requests are pending. Click
the Dock icon or choose **Show Pending Approval** from its menu to reach the
oldest open sheet. **Agent Overview** lists each pane's human approval count and the
oldest wait in **Approvals (host)** while requests are queued. When a sheet
opens, the column shows its remaining time instead. A permission prompt can
open ahead of an older command waiting for input control. **Show Terminal**
opens the pane with that sheet. Every request expires 120 seconds after it was queued. Waiting does not
extend that time; when less than 10 seconds would remain for review, the request
expires as `expired` instead of showing a sheet.

Pass `--id <request-id>` (1–64 letters, digits, `.`, `_`, `:` or `-`) to choose
the request's ID; otherwise AkiTTY assigns one. Replies to a request carry
`request_id` once it is known: the assigned ID, or a valid ID the caller supplied. Reusing an ID in the same launch never queues or dispatches again,
even after the first request finished. `akitty-agent status <request-id>` reports
`queued`, `awaiting_approval`, `dispatched`, `denied`, `expired`, `cancelled`,
`failed` or `outcome_unknown` (a permission decision ends as `allowed` or `denied`), with the pane and queue position; it never
returns the command or its fingerprint. `dispatched` means input was queued, not that the command succeeded.
For errors returned by the request service, `error_code` distinguishes a
person's `denied` decision from `expired`, `cancelled`, `busy`,
`shell_not_ready`, `duplicate_request`, `failed`, `outcome_unknown`,
`invalid_trust_token`, `trust_revoked`, `rate_limited`, and other rejections.
Command receipts and status show `approval: "human"` or `"trusted"` and
`approval_decision: "allowed"` or `"denied"` after an actual decision.
Authenticated requests include `trusted_client` in status, even while queued.
`busy` can mean another approval is being shown or the queue
is full. A command rejected with `shell_not_ready` has status `failed`.
If the reply is lost, use the command's request ID to check `status`.
The status API retains the most recent 256 finished requests in memory for
this launch. Caller-chosen IDs stay reserved for the whole launch even after their status
is gone. IDs are not secrets: any same-user process can query or reuse a
guessable ID such as `job-1`, so prefer a random one such as a UUID.

**Agent Overview → Request History** shows the same in-memory records for
admitted commands and permission requests. Opening a pane has its own
approval and does not create a command record. Pending entries appear oldest
first. **Show Approval** requires the original request, pane and sheet to
still be live. It never advances to a replacement. The displayed ID and
workspace name identify the record without granting authority.

The native window also offers [Save Summaries](USER_GUIDE.md#find-a-request-and-check-its-receipt).
Saving is off by default and starts with requests that finish after confirmation.
It retains up to 1,024 completions for 30 days from receipt in
`request-summaries.json` in the private event directory. A record contains
a generation UUID, the request ID,
time received, target category, request type, decision source, answer and
outcome. Treat caller-supplied IDs as local data visible to your account.
The snapshot is separate from event exports and omits command text and
hashes, paths, host and workspace names, client details, tokens and tickets.
The file has no IPC, MCP or Shortcuts interface. Deleting it turns saving off.
A crash can lose the most recent updates. A saving error pauses the archive
and appears in the history window. The required approval journal continues
to follow its own rules.

The [isolated App Intents test](SIRI.md#test-app-intents-in-a-private-app)
reopens saved summaries in a second process. A new request for the same
command still requires a fresh decision. Deleting the old summaries leaves
that new request in the current launch's history.

**Initially Unknown** keeps the original dispatches visible even when a
later check confirms queued input. **Check Receipt** reads the daemon's
last 64 outcomes through the current review connection to the original
local workspace instance. An attachment change during the read invalidates
that check. The user can check again. Neither the window nor the status
operation retries a command. A missing receipt proves nothing about execution.

List pages contain at most 16 panes. If `next_offset` is an integer, use
`akitty-agent list <offset>` to fetch the next page. Long titles and directories
are shortened to fit the local response frame. Pane identifiers are scoped
to the running app instance and become invalid after restart. A request for a
closed pane, or an identifier from an earlier launch, fails with a message to run
`list` again; older builds printed `\/` inside identifiers, which is still accepted. `--socket <path>`
before the subcommand selects a different local test/instance endpoint.

## Agent integrations

**Settings → Agents** (**Agent → Agent Integrations…**) lists Claude Code,
Codex, AX Code, Grok, Muse Code, Kimi Code and AGY. For each it shows where the
CLI was found (the inherited PATH, then the usual install folders such as
`~/.local/bin` and `/opt/homebrew/bin`), the version when available, and the
workflows available for that agent. A missing CLI links to its install
instructions.

AkiTTY runs each detected CLI with `--version` when its row appears.
It reads up to 4 KiB, shows the first line and gives up after five
seconds. If the check fails or times out, the row still shows the path.
Refreshing the list checks for a replaced executable, including a changed
symlink target. Closing the panel cancels outstanding version checks.

**Desktop Apps and Other Agents** shows the bundled companion's absolute path.
Desktop assistants with shell access, such as Grok Bot, can use that path for
`list`, `new-pane`, `request`, and `status` from outside AkiTTY. For agents
with stdio MCP support, use the companion as the server command and pass
`mcp` as its sole argument. This route works without registering a
vendor-specific hook or configuration file. [Manual MCP setup](MCP.md#setup)

- **Install**, **Reinstall** and **Remove** change AkiTTY's entries and apply at once.
  **Connected** shows the newest conversation that agent reported from an open pane.
- **Turn on when AkiTTY starts** (off by default) turns Local Agent Requests on at
  launch, so integrations work without the menu each time. **Turn On** / **Turn
  Off** changes it for the running app. The default is a separate human approval
  for each command.
- Each installer is idempotent, preserves unrelated settings, recognizes its own
  entries after the app moves, and refuses to replace a conflicting user-owned MCP
  server or AGY hook. Grok, Muse and Kimi lifecycle entries are merged with other
  hooks; Remove deletes only AkiTTY's entries. JSON settings are reformatted with
  sorted keys, while managed TOML blocks preserve text outside their markers.
- On the CLI, use `status` to inspect a row, or `uninstall` to remove it.
  `--config` selects the main settings file; `--hooks` selects the separate
  lifecycle file for Grok, Kimi Code or AGY, which is useful for isolated
  validation. Restart the client to load configuration changes.

### AX Code

**Install** (`akitty-agent ax-code-mcp install`) adds AkiTTY's MCP server (`akitty`,
running `akitty-agent mcp`) to `~/.config/ax-code/ax-code.json`
(`$XDG_CONFIG_HOME/ax-code`). AX Code merges that plain-JSON file with the
commented `ax-code.jsonc` people edit, so AkiTTY never rewrites the commented
file; a server named `akitty` that AkiTTY did not add is never replaced or
removed. AX Code then asks for commands through the MCP `request_command` tool,
and each waits in the approval queue.

**Install** also writes a small AX Code plugin, `~/.config/ax-code/plugin/akitty.js`, whose
`event` hook starts `akitty-agent ax-code-report start|end <id>` with a reporter
ID, AkiTTY-issued epoch and sequence when a conversation is created, becomes
busy or is deleted, and when the plugin is disposed or AX Code exits. Disposed
hooks discard pending events, and AkiTTY ignores older reports that would
reopen a conversation. If activity arrives before its corresponding start,
AkiTTY holds the newest pending activity per pane until that start arrives.
An ownership change clears the old report even when the conversation ID
stays the same. The plugin reports continued forks and skips sub-agent
sessions while their parent is busy. The companion finds the pane from its terminal, as
for hooks. The same plugin reports the conversation's turn activity: busy is working,
a permission or question request (including a sub-agent's) is waiting, and idle
after work is finished. A `plugin/akitty.js` AkiTTY did not write is never replaced or
removed. AX Code has no permission hook, so its own approval prompts stay in
AX Code. AX Code 7.31.2 connects to the server (`ax-code mcp list` shows `akitty
connected`) and loads the plugin, which reported start and end for a real
`ax-code run`.

### Grok, Muse Code, Kimi Code, and AGY

These four rows install the same MCP request workflow plus client-specific
lifecycle reporting, without granting AkiTTY control of the client's own prompts:

- **Grok**: `akitty-agent grok-mcp install` adds a managed
  `[mcp_servers.akitty]` block with a 150-second tool timeout to
  `$GROK_HOME/config.toml` (default `~/.grok/config.toml`) and SessionStart /
  SessionEnd hooks to `hooks/akitty.json` beside it, with turn hooks
  (UserPromptSubmit, Stop, StopFailure, StopCancelled, and Notification matching
  `permission_prompt`), each with a 5-second timeout. `grok inspect` lists them. The hook file is separate
  from Grok's Claude-compatible discovery so a Grok conversation is never
  deliberately installed as a Claude Code conversation. The reporting adapter
  also recognizes Grok's extra payload fields if Grok invokes AkiTTY's Claude
  hook through compatibility discovery, preventing the wrong resume command.
- **Muse Code**: `akitty-agent muse-mcp install` updates
  `$XDG_CONFIG_HOME/muse/settings.json` (default `~/.config/muse/settings.json`)
  with a newline-framed stdio server, a 150-second tool timeout, and SessionStart
  / SessionEnd hooks. Existing settings require `schema_version: 1`; AkiTTY
  refuses to rewrite a settings file that lacks it.
- **Kimi Code**: `akitty-agent kimi-mcp install` updates
  `$KIMI_CODE_HOME/mcp.json` (default `~/.kimi-code/mcp.json`) with
  `toolTimeoutMs: 150000` and appends marked SessionStart / SessionEnd and turn
  (UserPromptSubmit, Notification, Stop, StopFailure, Interrupt) hook entries to
  `config.toml`, preserving unrelated TOML text. `kimi doctor` validates it. Kimi Code's
  PermissionRequest event is observation-only, so its own approval UI remains
  authoritative.
- **AGY**: `akitty-agent agy-mcp install` updates
  `~/.gemini/config/mcp_config.json` and installs a SessionStart hook in
  `hooks.json` beside it. AGY reports `conversationId`; its Stop event is not
  treated as SessionEnd because AGY documents no SessionEnd hook.

## Claude Code permission prompts

AkiTTY can answer Claude Code's own Bash permission prompts in its approval
queue. Claude Code still runs every command itself, under its own sandbox and
permission rules; AkiTTY returns only allow or deny and never types into the pane
or takes its input lease. This uses Claude Code's documented `PermissionRequest`,
`SessionStart` and `SessionEnd` hooks.

1. In **Settings → Agents** (**Agent → Agent Integrations…**), choose
   **Install** under Claude Code, or run
   `akitty-agent claude-hooks install`. This adds hooks that run
   `akitty-agent claude-hook` to `~/.claude/settings.json`: PermissionRequest,
   SessionStart and SessionEnd, plus UserPromptSubmit, Stop and Notification for
   [turn activity](#see-what-each-agent-is-doing). The activity hooks print
   nothing and give up after half a second, so they never change or delay a prompt. Enabling twice keeps
   one copy; other settings and hooks stay. The file must be a JSON object whose
   `hooks` entries are lists; anything else is reported and left unchanged. A
   symlinked file is written through, and its permissions are kept. The file is
   reformatted with sorted keys, and the edit is not locked against another
   program writing it at the same moment. The first change saves the original as
   `settings.json.akitty-backup`. **Remove** (`claude-hooks uninstall`) deletes only
   AkiTTY's entries; `claude-hooks status` reports `installed`, `partial` or
   `notInstalled`. `--settings <path>` selects another file. Restart running
   Claude Code sessions to load the change.
2. Enable Local Agent Requests. Start Claude Code in an AkiTTY pane.
3. A Bash permission prompt appears on that pane, queued with the pane's other
   requests. **Deny** is the default. The command may span lines. The directory
   and reason are what Claude Code reported.

**Always Allow** is available for Bash requests that include an absolute directory
of up to 512 UTF-8 bytes and only the command and optional description in the tool
input. The rule matches the agent, exact command bytes, and exact reported directory.
AkiTTY stores up to 256 fingerprints in local preferences across launches and app updates. Use
**Settings → Agents → Clear Saved Bash Approvals** to resume prompting. This also
applies to Codex Bash requests that reach AkiTTY through its permission hook.

The pane is found from the hook process's controlling terminal, which it inherits
from the pane's PTY; the request cannot name a pane. A hook started in a new
session has no terminal (Codex starts hooks that way), so AkiTTY uses the nearest
ancestor process that has one: the agent running in the pane. Each ancestor must
have started no later than its child, so a reused PID is never followed. A
process outside every pane is refused. When AkiTTY cannot answer (requests disabled, AkiTTY not running, a
non-Bash tool, an empty command, one over 4096 bytes or with control characters
other than line breaks and tabs, unreadable hook input, a full queue, the
120-second lifetime expired, or the pane, its window or the caller went away),
the hook prints nothing and Claude Code shows its own
prompt. A human **Deny** is final: it is returned to Claude Code as a denial, not
retried another way. The hook's 150-second timeout exceeds AkiTTY's deadlines.

`SessionStart` reports the conversation ID, which **Agent Overview** shows under
**Agent session (reported)**, marked ended after `SessionEnd`. Any program in the
pane could send such a report, so it is labeled unverified. The event timeline
records `permission_requested`, `permission_allowed` and `permission_denied`.
The request records a command fingerprint. An approval applied from a saved
rule records `approval: saved_rule`.

| Request | Fields |
| --- | --- |
| Decide | `{"version":1,"op":"decide","agent":"claude-code","tool":"Bash","command":"…","cwd":"…","reason":"…","can_remember":true}`. `cwd`, `reason`, `request_id`, and `can_remember` are optional. The hook sets `can_remember` for tool input containing only the command and optional description. Returns `{decision, request_id, executor, akitty_sent_input: false}` with `decision` `allow` or `deny`. |
| Report | `{"version":1,"op":"report","agent":"claude-code","event":"session_start","session_id":"…"}`; `event` is `session_start` or `session_end`, or the turn activity `working`, `waiting`, `done`, `error` or `idle` |

Activity reports never touch the conversation or resume state. `done` and
`idle` for a different conversation than the pane's open turn are ignored.
`decide` accepts only `claude-code` and `codex`. `report` also accepts `ax-code`,
`grok`, `muse`, `kimi` and `agy`; the reporting-only clients never gain permission
authority merely because they have a lifecycle hook.

## Codex permission prompts

Codex uses the same hook contract, so the same queue answers its Bash
permission prompts, such as a command that asks to run outside Codex's sandbox.
Codex still runs the command under its own sandbox and approval policy, and
AkiTTY never types into the pane. `apply_patch`, MCP tools and network approvals
stay with Codex's own prompt.

1. In **Settings → Agents**, choose **Install** under Codex, or run
   `akitty-agent codex-hooks install`. This adds the same hooks except
   Notification, running `akitty-agent codex-hook`, to `$CODEX_HOME/hooks.json` (default
   `~/.codex/hooks.json`), with the installer behavior described above; the
   first change saves `hooks.json.akitty-backup`. `SessionEnd` uses Codex's
   3-second maximum, and session reports wait at most 1.5 seconds for AkiTTY.
   Apps opened from the Finder do not see a `CODEX_HOME` set in your shell; if
   you set one, run the command from that shell. A relative `CODEX_HOME` is
   ignored with a warning.
2. In Codex, run `/hooks` and trust the new hooks. Codex skips new or changed
   hooks until they are trusted, so until then it shows its own prompts.
3. Enable Local Agent Requests and start Codex in an AkiTTY pane.

The sheet shows the command, its folder and Codex's reason
(`tool_input.description`) when Codex gives one. Agent Overview shows the
conversation ID Codex reports, and a restored workspace resumes it with
`codex resume <id>` (Codex 0.170.0 keeps the ID when resuming). The hook
contract follows Codex's published hooks documentation. The opt-in `AgentLiveTests`
exercises it end to end with trusted hooks isolated to that test run.

## Reopen windows and resume agent conversations

**Window → Window Layouts → Reopen Windows and Agent Conversations at Launch**
(off by default) saves the open windows, tabs, splits and each pane's folder,
plus the last conversation ID an agent reported in that pane. AkiTTY saves when
an agent reports a conversation, every 30 seconds, and when you quit, so a crash
or forced quit keeps the most recent save. No terminal text, command, prompt or
approval is saved. Closing the last window while AkiTTY keeps running keeps the
previous save. **Clear Saved Workspace** removes the save and turns the option
off, so the next autosave cannot write it back.

At the next launch the windows reopen with fresh shells. Each pane that had a
conversation shows a line naming it, and Agent Overview marks it
**(can resume)**. Nothing starts on its own. Choose **Agent → Resume Agent
Conversation** for the focused pane, or **Resume Conversation** in Agent
Overview, and AkiTTY clears the line (Ctrl-U) and types the agent's resume command
with that ID at the pane's prompt. The shell must be at an empty, idle integrated prompt
(nothing typed since it was drawn), and its input under your control. The Shell
menu item acts only on the pane with keyboard focus.
Each pane resumes its own ID, so several conversations in the same folder never
swap, and AkiTTY never picks "the most recent" one.

The resume is shown as **(resumed)** only when the agent reports the same
conversation ID from that pane (Claude Code 2.1.327 keeps the ID when resuming).
That report needs the agent's integration and Local Agent Requests on. Otherwise,
or if the CLI is missing, the conversation was deleted or the folder moved, Agent
Overview shows **(resume not confirmed)** after 30 seconds, or as soon as a
different conversation starts in that pane. The CLI's own output in the pane
says why, and you can choose Resume again; a later report of the same ID still
confirms it. Once resumed or never started, a different conversation in the pane
replaces the offer. Approvals that were waiting, earlier approvals and input
leases end with the app and are never replayed. Conversations can be resumed with each client's own command: Claude Code with
`claude --resume <id>`, Codex with `codex resume <id>`, AX Code with
`ax-code --session <id>`, Grok with `grok --resume <id>`, Muse Code with
`muse resume <id>`, Kimi Code with `kimi --session <id>`, and AGY with
`agy --conversation <id>`.

## Local request protocol and trust boundary

The optional [local MCP bridge](MCP.md) exposes list, request and status operations
through `akitty-agent mcp`. It adds no native authority, output access, or automatic
retry. Pending approval is abandoned when the MCP call is canceled or stdin closes.

`AgentIPC` is a separate native transport library, not the core ABI. The socket is
`~/Library/Application Support/Akitty/agent/requests.sock`. Its directory is 0700,
the socket and ownership lock are 0600, and the server checks kernel peer UID and
PID. One server instance holds the ownership lock. The agent IPC service creates
no TCP/HTTP listener; Remote Control's loopback listener is separate and runs
only while a pane is shared (see [ARCHITECTURE.md](ARCHITECTURE.md#remote-control)).

Same-user local processes can ask for commands. Auto-approval requires a token
issued by a person in Settings. A display name, executable path, PID, or
program-reported agent label carries no authority. The socket's PID identifies
the process that opened the connection and describes its origin. AkiTTY uses
32 random bytes from the system generator for each token and checks a
fixed-size HMAC with CryptoKit's constant-time verifier. AkiTTY keeps the verifier
only in the host's memory for this launch.

The token is a bearer credential. A process that reads or receives it can use
the same authority until revocation or app exit. Pass it only to the intended
process. Keep it out of shell arguments, history, logs, prompts, shared config
and broadly inherited environments. Clipboard readers, peer processes with
access to another process's startup environment or memory, and a compromised agent
can obtain it. Connect only to the intended AkiTTY socket and protect any custom
endpoint path. AkiTTY omits the token from
receipts and event records. These controls assume the operating system and user
account are trusted. Programs already able to control AkiTTY or its PTY, such
as through Accessibility, are outside this boundary.

Each connection carries one length-prefixed UTF-8 JSON request and response: a
4-byte unsigned big-endian length, then 1..16384 bytes. A full incoming frame has
a 3-second deadline. Keep both directions open until the reply; half-closed writes
are deliberately treated as canceled requests. Pending approval expires 120 seconds
after it was queued and is canceled on disconnect, pane removal or disabling the
service. Up to 72 connections are handled at once. A request beyond the 64-request
queue limit is refused at once and does not keep its connection, so at least 8
remain for list and status. Extra connections get a busy rejection
after their bounded frame is consumed, so closing cannot reset a client still writing.
An extra connection that supplies an invalid frame or stalls beyond one second is
closed without dispatch or a reply. After a sheet closes, its window waits
3 seconds before showing the next one, so a click meant for one approval cannot
land on the next. Failure is
reported; no request is automatically retried.

| Request | Fields |
| --- | --- |
| List | `{"version":1,"op":"list","offset":0}` with an optional offset from 0 to 96 |
| New pane | `{"version":1,"op":"new_pane"}`; asks for permission to open one default terminal window and returns `{pane, shell_ready}` |
| Request | `{"version":1,"op":"request","pane":"<opaque-id>","command":"git status","request_id":"job-1"}`; `request_id` and `trust_token` optional |
| Status | `{"version":1,"op":"status","request_id":"job-1"}` |

Unknown fields/operations and boolean versions are rejected. Commands are at most
4096 UTF-8 bytes, one nonempty line without control or Unicode format characters.
Shell syntax is permitted: approval concerns the entire string, not a command-name
allowlist. A response is `{version:1,ok:true,data:...}` or
`{version:1,ok:false,error:...}`. Native request failures can include
`error_code` and, for command and permission requests, `request_id`. No core lease/grant, raw input, reclaim, screen,
history or audit-read endpoint is exposed. The CLI exits zero only for `ok:true`.

The host uses existing exact-command/lease/directory binding and issues the
30-second grant only after approval. A transport failure after dispatch may mean
the command ran. Missing or invalid execution receipts require human
inspection. An ordinary pane keeps input leased. A workspace disconnects
on a broken reply and releases its attachment. Never blindly resubmit.

Shell readiness, directory and completion signals can be forged by PTY programs.
They do not establish the foreground process or a verified execution result. The
receipt is specifically an input-dispatch receipt, not execution attestation.

## Timeline, storage and export

Choose **Agent → Agent Event Timeline** to inspect retained local events, or
**Export Agent Events** for JSONL. Recording runs locally while the app runs, even
when local requests are disabled. It never makes the PTY session persistent.

The private `~/Library/Application Support/Akitty/agent-events/` directory uses
0700 permissions and 0600 regular, non-symlink, single-link files. A writer lock
prevents multiple app instances from rotating the same store. Two segments retain
at most 4 MiB each; older segments are discarded with a retention marker. Individual
events are at most 8 KiB. An incomplete final line is removed before the next append
with a loss marker. Core-ring eviction is recorded as a source gap. Polling can
miss intermediate program reports, so this is not a complete activity transcript.

Records include schema version, recorder instance, sequence, timestamp, a durable
session UUID, event, source and bounded fields. Sources are `host`,
`program_untrusted` or `shell_untrusted`. Core event sequence/time are retained.
Command contents, raw terminal output, status messages and directories are not
persisted; command text is replaced with SHA-256 and byte length. These unsalted
fingerprints permit correlation and dictionary guesses; they are not strong
secret anonymization. The existing in-memory core audit still contains commands.

The store survives app exit but is locally editable, bounded and incomplete. It
does not establish tamper resistance, non-repudiation, complete observation, or
semantic success. AX Code replay integration and independent result validation
remain separate work. Exports contain the same fingerprinted metadata, not a
re-executable command stream. Treat exported actor labels as descriptive host data.

If recording fails, the Timeline menu shows a warning and subsequent managed
requests fail closed. Restore storage and restart AkiTTY; failure remains latched
for that app run because prior observations may be missing. An accepted command
followed by recording failure is reported as uncertain rather than retried.

## Acceptance and remaining qualification

The canonical `scripts/verify.sh` includes parser/ABI conformance, native socket,
actual zsh PTY approval and denial, input reclaim, record rotation and file-safety
regressions. `AgentAcceptanceTests` covers the multi-agent release cases: 8 panes
each sending 8 requests (each admitted to its pane's queue, which Agent Overview
counts, with a p95 of about 30 ms from submission on the development Mac; the
automated check allows 1 s so a loaded CI runner does not fail that result; the
65th refused as full; an unanswered pane never holds up the
others), three panes answered out of order with a real
zsh dispatch that runs exactly once, and a request from one pane for another.
`AgentLiveTests` (opt-in: `AKITTY_LIVE_AGENTS=1 AKITTY_LIVE_AXCODE_MODEL=<model>`)
runs the installed Claude Code, Codex and AX Code at once in real panes: Claude
Code's and Codex's permission prompts (Codex with AkiTTY's hooks, trusted for
that run only) and AX Code's MCP request are answered through AkiTTY, each
command runs, and all three report their conversations. It changes no global
all seven resume commands, and Muse/Kimi/Grok/AGY settings. Isolated real-CLI
smoke checks validate the generated Grok, Muse, Kimi and AGY configuration without
requiring a model call. `AgentAccessibilityAuditTests` walks the accessibility tree
of the approval sheets (names of every control, the source and target panes, the
whole command, Deny as default) and, when the app running the tests has the
Accessibility permission, reads Settings → Agents through the system
accessibility API as VoiceOver does; it is skipped otherwise. A VoiceOver user
session is still outstanding. `scripts/build-app.sh` bundles and audits both native executables.
Tests establish bounded behavior and observed effects, not complete terminal
conformance, multi-day stability, vendor hook compatibility or VoiceOver user
qualification. Native and Web share the Rust VT engine, while their rendering,
input and host integrations remain separate. Web and AX Code Desktop hosts do not
inherit this native request/approval service.
