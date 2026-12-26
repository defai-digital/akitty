# AkiTTY roadmap

This page lists what is shipped, what is being qualified, and what may come
next. It makes no promise of a release date or version for planned work.
For how shipped features work, see the [architecture](ARCHITECTURE.md); for
what each feature is tested against, see [compatibility](COMPATIBILITY.md).

## Shipped

| Area | Since | Where it is described |
| --- | --- | --- |
| Command palette ranked in Rust | 0.6.0 | [Command palette contract](ABI.md#command-palette) |
| bash/zsh shell integration, on by default | 1.1.0 (default in 1.2.0) | [Shell integration](AGENT_WORKFLOWS.md#local-shell-integration) |
| Quick Terminal with a global shortcut | 1.1.0 | [User guide](USER_GUIDE.md#keep-a-shell-within-reach) |
| OSC 7501 program reports, local command requests, event timeline | 1.3.0 | [Agent workflows](AGENT_NATIVE.md) |
| Independently authored `akitty-vt` engine, shared by native and Web | 1.3.10 | [Architecture](ARCHITECTURE.md) · [Engine provenance](../third_party/TERMINAL_ENGINE.md) |
| Siri and Shortcuts actions | 1.3.11 | [Siri and Shortcuts](SIRI.md) |
| Named window layouts | 1.3.16 | [User guide](USER_GUIDE.md#save-and-reopen-a-workspace) |
| Local MCP bridge | 1.3.21 | [MCP bridge](MCP.md) |
| Moving tabs between windows | 1.3.24 | [User guide](USER_GUIDE.md#organize-a-project) |
| Per-pane approval queues, Claude Code and Codex permission prompts, AX Code integration | 2.0.0 | [Agent integrations](AGENT_NATIVE.md#agent-integrations) |
| Workspace reopening with per-pane conversation resume | 2.0.0 | [Resume conversations](AGENT_NATIVE.md#reopen-windows-and-resume-agent-conversations) |
| Find in All Terminals | 2.1.0 | [User guide](USER_GUIDE.md#find-and-copy-output) |
| Grok, Muse Code, Kimi Code, and AGY integrations | 2.2.0 | [Agent integrations](AGENT_NATIVE.md#agent-integrations) |
| Finder default terminal and Dock menu commands | 2.3.0 | [Folder opening](ARCHITECTURE.md#macos-folder-opening) |
| Title-bar tabs, floating pane status, command palette, Match System | 2.4.0 | [2.4.0 notes](releases/2.4.0.md) |
| Tab tear-off to a new window, approval time remaining, trusted agents, `new-pane` for desktop assistants | 2.4.6 | [2.4.6 notes](releases/2.4.6.md) |
| Separate bell and error sounds, both off by default; tab marks for working, waiting, and finished turns | 2.5.0 | [Sounds](USER_GUIDE.md#sounds) · [Turn marks](AGENT_NATIVE.md#see-what-each-agent-is-doing) |
| Remembered Bash approvals (**Always Allow**) | 2.5.2 | [Bash approvals](AGENT_NATIVE.md#claude-code-permission-prompts) |
| Agent Overview filters, Quick Start, and Git worktree agent tasks | 2.5.3 | [User guide](USER_GUIDE.md#work-with-an-agent) |
| Persistent workspaces on this Mac or over SSH | 2.6.0 | [User guide](USER_GUIDE.md#keep-a-workspace-running) |
| Per-attachment approval and input reclaim in local workspaces | 2.7.0 | [Workspace approvals](AGENT_NATIVE.md#persistent-workspace-approvals) |
| Agent Request History and local workspace receipt checks | 2.7.1 | [Request History](USER_GUIDE.md#find-a-request-and-check-its-receipt) |
| Faster scrolling and colour updates, selection repair, and reattach after an app update | 2.7.2 | [2.7.2 notes](releases/2.7.2.md) |
| Workspace cleanup warning and faster escape-heavy output | 2.7.3 | [2.7.3 notes](releases/2.7.3.md) |
| Phone Remote Control, eight-pane persistent workspaces, and workspace Shortcuts | 2.8.0 | [2.8.0 notes](releases/2.8.0.md) |
| Share up to 16 ordinary panes with a phone and reconnect after a brief drop | 2.8.1 | [2.8.1 notes](releases/2.8.1.md) |
| Independent phone shares, optional fixed address and menu changes | 2.8.2 | [2.8.2 notes](releases/2.8.2.md) |
| Phone split and grid views, and sharing attached and detached persistent workspaces | 3.0.0 | [3.0.0 notes](releases/3.0.0.md) |
| Phone screen fitting, cursor tracking and wrapped **Text** view | 3.0.1, 3.0.2 | [3.0.1 notes](releases/3.0.1.md) · [3.0.2 notes](releases/3.0.2.md) |

See the [release notes](releases/) for the exact version of each change.

## Priorities

### P0: performance and stability

Performance claims need before/after measurements on the same workloads, and
stability claims need stress-test evidence. Work in progress:

- Physical key-to-paint latency, and memory with several panes and graphics
  workloads, are still open. Snapshot cost, scroll CPU, and idle wakeups have
  dated measurements in [performance](PERFORMANCE.md). A new change still needs
  its own before-and-after on the same machine.
- Extend malformed-input and stream-chunking coverage, including graphics and
  chrome sequences, Unicode, resets, resize, and partial/full snapshot equivalence.
- Stress repeated open/close, shell exit during output, resize and input bursts,
  backpressure, and renderer fallback, and check that child processes, file
  descriptors, threads, and memory settle afterwards.
- Report unexpected I/O and cleanup errors in the pane's status instead of
  discarding them, and distinguish them from an expected PTY close.
- [Workspace trials](WORKSPACE_QUALIFICATION.md#three-days-with-the-original-32-shells)
  kept 32 shells alive for 72 hours on macOS and Linux. Review the Linux
  daemon's upward memory trend. Separate runs kept 32 Muse
  Code processes for 19 hours and [four for 21 hours](WORKSPACE_QUALIFICATION.md#swift-app-intents-over-21-hours)
  using a local echo provider. Two [five-pane projects](WORKSPACE_QUALIFICATION.md#repeated-window-closes-with-three-coding-clients)
  retained their shells through 12 two-hour window closures and 100 forced
  test host exits over 48 hours respectively. Each turn used fresh clients.
  Repeat the [qualification runs](../CONTRIBUTING.md#optional-qualification-runs)
  on signed builds with the same schedules and layouts. Record
  memory for the app, daemon and agents separately. Keep live provider
  runs and sleep/wake checks separate.

Acceptance: the same workloads compared before and after, snapshot equivalence
and protocol behavior preserved, `scripts/verify.sh` passing, and an app smoke check.

### P0: trusted-host execution control

Approvals, input leases, and the event timeline must keep failing closed.
New request sources need denial, disconnect, timeout, and reclaim regressions,
and a real PTY test with an observed effect.

Keep decisions scoped to one attachment and verify the signed app and daemon
together after upgrades. The current source build previews SSH permission review
for individual remote Bash hooks. The local agent socket stays private to
this Mac. Remote command dispatch and input leases remain out of scope
for the permission channel.

### Candidates: Remote Control

Neither item is scheduled.

- **Notifications.** Tell the phone when a job finishes or an agent waits. An
  iPhone allows web notifications only for a page added to the Home Screen, and
  that needs a fixed address.
- **Approving agent requests from the phone.** Approvals happen only on the Mac
  today. A phone version would allow or deny one request at a time, never
  **Always Allow**, and never while the Mac is locked.

### P1: accessibility

Agent Overview, approval sheets, and terminal text are exposed through AppKit
accessibility and covered by automated tests. **A VoiceOver user validation
session is still outstanding.** Remaining work: reading order and focus
restoration across tabs and splits, range geometry, cursor tracking through
scrollback, and behavior during sustained output. See
[accessibility](ACCESSIBILITY.md#validation-status).

### P1: qualification of shipped features

- **Shell integration:** prompt frameworks, custom traps, nested shells, and
  bash 4.3/4.4 in CI. See [bash and zsh qualification](AGENT_WORKFLOWS.md#bash-and-zsh-qualification).
- **Quick Terminal:** behavior across Spaces, full-screen apps, display changes,
  and sleep/wake on each supported macOS version.
- **Applications:** a recorded qualification matrix for Vim, Neovim, tmux, and
  SSH workflows. See [recording an external qualification](COMPATIBILITY.md#recording-an-external-qualification).
- **Conformance:** investigate the remaining assertions and unanswered
  queries in the [640-case xterm profile](COMPATIBILITY.md#external-terminal-tests).
  Review the host policy for screen readback before considering checksum replies.

## Persistent workspace integration

The following workflows are available in AkiTTY 2.8.0. The
[workspace release checks](WORKSPACE_QUALIFICATION.md#workspace-release-checks)
track each target, observed limitations and outstanding hardware and human
verification. SSH review and Web distribution have separate release decisions.

| Workflow | Available in AkiTTY | Limit to check |
| --- | --- | --- |
| [Start a project](USER_GUIDE.md#keep-a-workspace-running) | Start with one, three or five shells locally or one over SSH. Add tabs and splits with independent PTYs and scrollback. | Up to eight panes per workspace and 32 per account on a host, subject to available resources. Detached panes and retained exited shells use slots. |
| [Reattach](ARCHITECTURE.md#persistent-workspaces) | Recover the layout and original surviving shells. Distinguish live updates, polling, stale screens and lost connections. | Older helpers keep their single-pane polling path. A replacement workspace cannot stand in for the original. |
| [Check recovery](USER_GUIDE.md#check-a-local-project-after-reattaching) | Export a local diagnostic report and check how many panes are attached and updating. | State and counts cannot establish that a command succeeded. |
| [Review locally](USER_GUIDE.md#review-requests-in-a-local-workspace) | Opt in when attaching. Check the target pane, deny, approve once or reclaim input. | **Run Once** queues input at an idle prompt. **Allow Once** answers an agent's permission request. Neither confirms execution. |
| [Review over SSH](USER_GUIDE.md#review-a-remote-bash-permission-request) | In Preview, configure the Claude Code or Codex Bash hook on the trusted Linux host. Choose **Review This Pane** on the Mac. | Review covers one selected pane. Detach, reclaim or disconnect stops it. Start again explicitly. |
| [Check a receipt](USER_GUIDE.md#find-a-request-and-check-its-receipt) | For a request from this launch, re-enable review in the original workspace or SSH pane to check delivery. | Optional local summaries omit commands, paths, hostnames and workspace names. They support neither receipt checks nor retries. Up to 1,024 are kept for 30 days. |
| [Share a pane with a phone](USER_GUIDE.md#use-a-terminal-from-your-phone) | **Shell → Share Pane to Remote Control…** pairs the first phone. **Add Pane to Remote Control** adds the focused pane to an existing session. **Share Pane to New Remote Control Session…** pairs another phone. You can share up to 16 panes per phone with up to 4 phones at once. Each phone has its own QR code, 6-digit confirmation and Cloudflare quick tunnel. One phone at a time can use a fixed address on your own Cloudflare domain instead. Choose ordinary panes and attached local or SSH workspace panes and display up to four together. Use **Share Detached Workspace to Remote Control…** to reserve a workspace for a phone without a terminal window. | Only the Mac can choose a workspace. Background shares keep a fixed set of panes. A pane is on one phone at a time. One phone per share. Cloudflare cannot read the session but delivers the phone page. Typing and paste wait while an agent holds input. |
| [Embed the Web terminal](../packages/akitty-web/README.md#reproduce-a-desktop-source-import) | Pin a private source export or build a standalone browser module from the shared VT engine. | The host owns the PTY and permission decisions. Public package distribution requires approval. |

Shortcuts can open the attachment picker, list, inspect and focus panes.
The next checks cover conditions outside the local test environment.

1. Extend the [workspace results](WORKSPACE_QUALIFICATION.md) to more
   environments using the [workspace tests](../CONTRIBUTING.md#optional-qualification-runs).
   Record multi-day agent runs, sleep/wake and remote network interruptions
   separately from scripted PTY output and loopback SSH checks.
2. Qualify [SSH permission reviews](USER_GUIDE.md#review-a-remote-bash-permission-request)
   with live agent versions on a separate Linux host. Compare them with
   loopback results for disconnects, reclaim, stale decisions and receipts.

### Follow-up qualification and distribution

- Repeat the [development upgrade check](SIRI.md#test-app-intents-in-a-private-app)
  with two released builds once both support multi-pane workspaces and
  opt-in request summaries. Keep the live approval queue and receipt
  actions local to a single launch.
- Qualify packaged desktop hosts using the [private Web package](../packages/akitty-web/README.md#verify-a-standalone-browser-host)
  or [standalone ES module](../packages/akitty-web/README.md#build-a-standalone-browser-module).
  Browser tests already cover Vite and plain HTTP. The program SDK has
  its own package and release process.
- Expand the external terminal conformance matrix with reproducible reports.
- Run [lower deployment target builds](COMPATIBILITY.md#macos-deployment-target-checks)
  on macOS 26 and 27.0 hardware. Check installation, updates, App Intents
  and rendering before changing the supported minimum.

## Feature candidates

1. Command navigation and output inspection across ordinary panes using the existing bounded shell
   observations. Letting agents read output would need its own explicit
   permission and retention contract.
2. Recovery from corrupt saved layouts and host-aware agent tasks in
   persistent workspaces.
3. Reusable project presets for worktree task layouts and user-selected startup commands.
4. Follow-up agent areas: UTCP, optional policy and evidence adapters, remote
   multiplexing, and result attestation.

## Not planned

- Native Linux or Windows desktop apps. The 1.3.5 experiments were
  discontinued; AkiTTY Web covers those platforms.
- Ghostty configuration compatibility or importing Ghostty's Zig core or renderer.
- Third-party plugins, arbitrary script loading, or a public extension ecosystem.
- Sixel, image clipboard protocols, and custom shaders.

Signing, notarization, and publication follow [the release procedure](RELEASING.md).
