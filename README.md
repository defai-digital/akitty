<p align="center"><img src="assets/icon-source.png" width="128" alt="AkiTTY cat terminal logo"></p>

# AkiTTY

AkiTTY is a native terminal for Apple Silicon Macs running macOS 27.3 or later.
Run a build in one pane, watch logs in another, and check both from your
phone. **Remote Control** opens the panes you choose in a phone browser.
You can type in the same shells over Wi-Fi or cellular.

Persistent workspaces keep local and Linux SSH shells running when you detach.
Agent Overview brings requests and activity from tools such as AX Code,
Claude Code, and Codex into one window. You review approvals on the Mac.

[Install](#install) · [Remote Control](#remote-control) ·
[Workspaces](#persistent-workspaces) · [Terminal features](#everyday-terminal-features) ·
[AI agents](#work-with-ai-agents) · [User guide](docs/USER_GUIDE.md) ·
[All documentation](docs/README.md) ·
[Latest release notes](https://github.com/defai-digital/akitty/releases/latest)

<a id="quick-start"></a>

## Install

Download the macOS arm64 ZIP from the [latest AkiTTY release](https://github.com/defai-digital/akitty/releases/latest),
unzip it, and move **Akitty.app** to Applications. AkiTTY 3.1.0 and later need
macOS 27.3. On macOS 27.2, use
[AkiTTY 3.0.10](https://github.com/defai-digital/akitty/releases/tag/v3.0.10) from its ZIP.

Or use the installer. It verifies the checksum, code signature, and
notarization before installing the app in **~/Applications**. Add `--system`
to install in **/Applications** instead.

```sh
curl -fsSL https://download.automatosx.com/akitty/install -o install.sh
bash install.sh
open "$HOME/Applications/Akitty.app"
```

Use **⌘T** to open a tab, **⌘D** to split a pane, and **⌘,** to open Settings.
AkiTTY checks for updates in the background and shows a reminder in the title
bar; choose **AkiTTY → Check for Updates…** to check now. On a ProMotion
display, [turn on adaptive refresh](docs/USER_GUIDE.md#display-setup).

<a id="use-a-pane-from-your-phone"></a>

## Remote Control

Start at your Mac with your phone nearby. AkiTTY creates a temporary
Cloudflare tunnel by default. You need a browser on the other device.
You can pair without a camera or a Cloudflare account.

**Before you share**, check the pane and its recent output. The phone can
read up to 200 lines of History and send keystrokes and pasted text.
The session is encrypted between the Mac and the phone, and Cloudflare carries
it without the keys. [What encryption covers](docs/REMOTE_CONTROL.md#how-the-connection-is-protected)

[![Share a pane on the Mac, scan the QR code or use Copy Link, click Allow if the six digits match, use the pane from the phone, then stop sharing. The encrypted session travels from AkiTTY through cloudflared and Cloudflare to the phone browser.](docs/images/akitty-remote-control.svg)](docs/images/akitty-remote-control.svg)

The Mac starts and approves every share. `cloudflared` makes an outbound
connection, so AkiTTY opens no port to your network. The other device sees
nothing until you click **Allow**, and stopping the share leaves the shell running.

Each share uses one of two addresses.

**Temporary address** is the default. AkiTTY asks Cloudflare for a new
`*.trycloudflare.com` name. You do not need a Cloudflare account. That name
works only for this share, and publishing it can take several minutes.

**Your own domain** is optional. If the domain is already on Cloudflare, set
it up once in **Settings → Remote Control → Phone Address → Set Up Your Own
Address…**. Later shares use that hostname and are ready at once. Nothing
answers there while you are not sharing. Only one device uses that address at
a time; another device gets a temporary address. Choose **Temporary address**
to switch back without removing the setup.

[![Remote Control addresses. The default is a new trycloudflare.com name for each share, with no Cloudflare account. Your own domain is set up once and reused. Both go from AkiTTY through an outbound cloudflared tunnel and Cloudflare to the browser, and you still click Allow.](docs/images/akitty-remote-addresses.svg)](docs/images/akitty-remote-addresses.svg)

1. Click the pane on your Mac and choose **Shell → Share Pane to Remote Control…**.
   If prompted, click **Download cloudflared**.
2. Scan the QR code or click **Copy Link** and open the link privately on
   your other device. Both use the same one-time link, valid for five minutes.
3. Compare the six digits on both screens. Click **Allow** on the Mac only
   if they match and you started the connection. **Return** won’t approve it.
   Click **Deny** for any unexpected request.
4. To follow a second shell, check it under **Shared panes**. Tap the title
   on the phone and choose **Split**. With three or more panes, **Grid**
   shows up to four at once. Tap a tile to move the blue focus border.
   Typing, **Paste**, and **History** follow that border.
5. Choose **Stop Sharing** from the phone icon in the Mac menu bar when
   you finish. Closing the panel leaves an approved share active. Locking
   the Mac, putting it to sleep, or quitting AkiTTY ends all shares. To watch
   a long job while the Mac is locked, check **Keep sharing for up to 72 hours**.

| What you want to do | Where to start |
| --- | --- |
| Switch addresses | In **Settings → Remote Control → Phone Address**, choose your saved address or **Temporary address** for new shares. Switching keeps your setup. |
| Read a wide log | Double-tap the tile to expand it. **Text** wraps long lines to fit your phone. Tap **Screen** for the Mac layout and pinch to zoom. [Remote Control](docs/REMOTE_CONTROL.md#use-the-pane-on-your-phone) |
| Add a pane to an existing session | Focus an unshared pane and choose **Shell → Add Pane to Remote Control**. If several phones are connected, choose the phone by number. [Choose panes](docs/REMOTE_CONTROL.md#choose-panes-and-phones) |
| Control a detached workspace with its window closed | Choose **Shell → Share Detached Workspace to Remote Control…**. Leave the SSH host blank for this Mac or enter the host where the workspace runs. **Open on Mac** ends phone access and restores the full layout. [Background sharing](docs/REMOTE_CONTROL.md#share-a-detached-workspace) |
| Connect another phone | Focus an unshared pane and choose **Shell → Share Pane to New Remote Control Session…**. Each of up to four phones gets its own approval and up to 16 panes. [Choose phones](docs/REMOTE_CONTROL.md#choose-panes-and-phones) |
| Come back after the phone sleeps | Open the page again. An approved phone reconnects by itself until the share ends. [Reconnect](docs/REMOTE_CONTROL.md#reconnect-after-a-drop) |

[Remote Control manual](docs/REMOTE_CONTROL.md) ·
[Use your own domain](docs/REMOTE_CONTROL.md#use-your-own-address-optional) ·
[Session limits](docs/REMOTE_CONTROL.md#limits)

## Persistent workspaces

Create a workspace for a project and use up to eight independently running
panes with a compatible local or Linux SSH helper. On the Mac, the three- and
five-pane starting layouts make it easy to keep an agent, tests, and logs together.

- **Detach** keeps the processes running in the workspace daemon.
- **Attach** returns to the same live shell sessions and layout.
- **End Workspace** explicitly terminates its processes.

Persistence requires the host and workspace daemon to remain alive. If they
stop unexpectedly, AkiTTY reports the lost session. Local approval is opt-in
on each attachment. SSH approval support remains a separate preview.

[Workspace user guide](docs/USER_GUIDE.md#keep-a-workspace-running) ·
[Qualification results](docs/WORKSPACE_QUALIFICATION.md)

<a id="what-is-implemented"></a>

## Everyday terminal features

| When you want to… | Use… |
| --- | --- |
| Keep several tasks in view | Split a tab into side-by-side panes. Switching tabs returns you to the last focused pane. Drag a tab onto another window's title bar to move its running shells. [Organize a project](docs/USER_GUIDE.md#organize-a-project) |
| Find output you saw earlier | **⌘F** searches the current pane, including a persistent workspace. **⌥⌘F** searches retained output across open ordinary terminals and skips persistent workspaces. |
| Open a shell with project settings | Save a profile with its own font, font size, colours, cursor, shell, starting folder, and scrollback under **Settings → Profiles**. |
| Leave shells running after you close a window | **Shell → New Workspace…** starts a named workspace on this Mac or on a Linux host over SSH. On this Mac, start with one, three, or five shells. Over SSH, start with one. With a current helper, add tabs and side-by-side or stacked splits, up to eight panes. Close the window to detach. **Attach Workspace…** restores the same processes, tab order, divider positions, and focus. Older helpers keep one pane per workspace. [Keep a workspace running](docs/USER_GUIDE.md#keep-a-workspace-running) |
| Review requests in a persistent local shell | Enable **Local Agent Requests** and select **Review local agent requests while attached** when creating a workspace on this Mac. Select the checkbox again on each attach. [Workspace approvals](docs/USER_GUIDE.md#review-requests-in-a-local-workspace) |
| Return to a window arrangement | Save named window layouts with **Window → Window Layouts**. Reopening starts fresh shells and can include a short scrollback excerpt. |
| Reach a shell from another app | Enable the global Quick Terminal shortcut in **Settings → Keyboard**. Hiding the Quick Terminal keeps its shells running. |
| Use the focused pane from your phone | Choose **Shell → Share Pane to Remote Control…** and scan the QR code. [Use a pane from your phone](#use-a-pane-from-your-phone) · [Remote Control manual](docs/REMOTE_CONTROL.md) |
| Recall a command from this folder | In zsh, type a prefix and press **Tab**. Commands run in the current folder come first. [Folder-aware history](docs/USER_GUIDE.md#folder-aware-command-history) |
| Open Unix executables from Finder | Choose **AkiTTY → Make AkiTTY the Default Terminal**. AkiTTY asks before it runs a program. [Open folders and programs](docs/USER_GUIDE.md#open-folders-and-programs) |
| Find an app command | Press **⇧⌘P** and search by name or keyword. For example, `zoom` finds the font size commands. |

<a id="folder-command-history"></a>

AkiTTY supports truecolor, alternate screens, CJK fonts, IME input, hyperlinks,
and the Kitty graphics and keyboard protocols. It renders with CoreText and
Metal and falls back to a software renderer. Paste and clipboard-write
confirmation are on by default. [Compatibility and test coverage](docs/COMPATIBILITY.md) ·
[Keyboard shortcuts](docs/USER_GUIDE.md#keyboard-shortcuts) ·
[Accessibility](docs/ACCESSIBILITY.md)

<a id="agent-protocols"></a>
<a id="why-akitty"></a>
<a id="30-second-tour"></a>

## Work with AI agents

Run your usual agent CLI inside an AkiTTY pane. **Agent → Agent Integrations…**
shows which CLIs it found and installs the integration for each one.

| Agent | What AkiTTY can show or approve |
| --- | --- |
| Claude Code and Codex | Reported conversations and supported Bash permission prompts. **Allow Once** returns the decision to the agent, which runs the command under its own policy. |
| AX Code, Grok, Muse Code, Kimi Code, and AGY | Reported conversations and MCP requests to run a command in an AkiTTY pane. **Run Command** queues the approved command in that pane's shell. |
| Any other MCP client or script | Commands requested through the [local MCP bridge](docs/MCP.md) or the bundled `akitty-agent` companion. |

1. **Connect.** Open **Agent → Agent Integrations… → Quick Start**, choose
   the CLI, and set it up. You can also install one row and choose
   **Agent → Enable Local Agent Requests**. Restart the agent after a
   configuration change.
2. **Observe.** Open **Agent → Agent Overview** (**⌥⌘A**) to see reported
   activity, who controls each pane's input, and queued approvals. Filter
   for **Needs Input** (a waiting approval or a waiting agent), **Failed**,
   or **Completed**, or turn on **Unread Only**.
   **⌥⇧⌘A** jumps to the next pane that needs attention.
   Open [Request History](docs/USER_GUIDE.md#find-a-request-and-check-its-receipt)
   to return to an approval or check a workspace receipt without sending
   the command again. AkiTTY can also keep up to 1,024 read-only
   summaries across launches when you turn on **Save Summaries**.
3. **Approve or deny.** Review the exact command and its target pane in the
   native sheet. **Deny** is selected by default. In ordinary panes, an eligible Claude Code or
   Codex Bash prompt can offer **Always Allow** for that agent, exact
   command, and reported directory.
4. **Reclaim.** After **Run Command** or **Run Once**, check the terminal for the result and
   choose **Agent → Reclaim Terminal Control** to type in the pane again.
   Running commands continue.

From a Git checkout, **Agent → New Agent Task…** opens Agent, Tests, and Logs
panes for one task. **Review Agent Task…** shows the tracked changes and
observed test output, then copies feedback back to the agent.

Approval covers requests sent to AkiTTY. The agent's own subprocesses and file
operations keep using the agent's permissions. AkiTTY can also reopen your
windows and offer to resume the conversation last reported in each pane.
[Agent setup and approvals](docs/AGENT_NATIVE.md) ·
[Resume conversations](docs/AGENT_NATIVE.md#reopen-windows-and-resume-agent-conversations) ·
[Try an approval](docs/AGENT_DEMO.md)

## Components and workflow

[![The macOS app and AkiTTY Web share akitty-vt. The app adds akitty-core, akitty-agent-core, phone sharing, and a workspace daemon for up to eight panes.](docs/images/akitty-components.svg)](docs/images/akitty-components.svg)

The Mac app and AkiTTY Web both run `akitty-vt`. The app adds PTY sessions,
Metal drawing, and approvals through `akitty-core`. Web leaves the shell to
the program that embeds it. A program SDK talks to the pane it is already
running in. `akitty-agent` and the MCP bridge stop at the approval sheet.
`akitty-workspace` keeps up to eight panes in one named workspace, on this
Mac or over SSH to a Linux helper.
[Architecture](docs/ARCHITECTURE.md)

[![A native frame is read, parsed, snapshotted, and drawn. An agent command is reviewed before it runs. A workspace keeps up to eight panes after its window closes.](docs/images/akitty-workflows.svg)](docs/images/akitty-workflows.svg)

A native frame is read, parsed, snapshotted, and drawn. An agent command is
reviewed before anything runs. A current helper keeps up to eight panes in
a workspace, including tab order, side-by-side and stacked splits, and
focus. Local review stays off until you opt in on that attachment. You can
also [review remote Bash permission requests](docs/USER_GUIDE.md#review-a-remote-bash-permission-request)
from Claude Code and Codex in one selected SSH pane.
[Keep a workspace running](docs/USER_GUIDE.md#keep-a-workspace-running) ·
[Agent approvals](docs/AGENT_NATIVE.md) ·
[Workspace test results](docs/WORKSPACE_QUALIFICATION.md)

In separate [72-hour development tests](docs/WORKSPACE_QUALIFICATION.md#three-days-with-the-original-32-shells),
macOS and Linux each kept the original 32 shells through repeated
reattachments. A small upward trend in Linux memory use needs review.
One five-shell project kept its original shells through 100 forced exits of
the test host over 48 hours. A
[19-hour test](docs/WORKSPACE_QUALIFICATION.md#concurrent-agent-sessions)
ran 32 Muse Code processes with local echo responses and recorded memory
use for the agents and the workspace daemon.

## Siri and Shortcuts

Open **Settings → Siri** or **Help → Set Up Siri…**. Run **List AkiTTY Terminals**
in Shortcuts, then try **“List terminals in AkiTTY”** with Siri. You should hear
the number of open panes and up to three names.

Right-click an ordinary terminal pane and choose **Copy Siri Phrase** to copy the list or status
phrase. Hold **Option** while right-clicking if a program handles mouse events.
Siri may ask you which pane to check.

The Mac app includes ten default App Shortcuts for opening folders, managing
ordinary terminals and requesting a command for review. Two more actions wait
for a shell's idle prompt and take input back from an agent. Say the
listed English phrases to Siri. Requests in your own words are not supported. Four more Swift App
Intents work with local and SSH workspaces. Choose
**Help → Siri and Shortcuts Guide…** to see all 16 actions, try
English phrases and open the Shortcuts app. If two terminals have the same
title, search for the full **Pane Location**, such as
**Window 1, Tab 2, Pane 1**. Pass the selected pane to the next action.

In Shortcuts, start with **Attach AkiTTY Workspace** to choose a workspace,
or **List AkiTTY Workspace Panes** for open windows. Add **Choose from List**, then
**Focus AkiTTY Workspace Pane** or **Get AkiTTY Workspace Pane Status**.
All 16 actions require local device authentication. **Request Command** works
only with ordinary terminals and asks you to approve each command.
[Siri and Shortcuts guide](docs/SIRI.md) ·
[Test all 16 actions in a private app](docs/SIRI.md#test-app-intents-in-a-private-app)

<a id="macos-pty-throughput"></a>

## Performance

AkiTTY 2.7.2 reached **297.6 MiB/s** across four PTY workloads on an
Apple M3 Max. Its geometric mean was **14.94% higher** than Ghostty 1.4.0,
the fastest of the other four terminals in this test.

| MiB/s | AkiTTY 2.7.2 | Ghostty 1.4.0 | cmux 0.65.2.2 | Alacritty 0.17.0 | Kitty 0.51.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 299.9 | 274.3 | 279.7 | 134.9 | 129.5 |
| ANSI color | 296.5 | 274.2 | 188.8 | 133.1 | 116.3 |
| CJK and combining text | 293.3 | 217.1 | 167.0 | 128.1 | 99.1 |
| Long lines | 300.9 | 275.4 | 279.5 | 134.5 | 132.2 |
| **Geometric mean** | **297.6** | **258.9** | **222.8** | **132.6** | **118.5** |

[![PTY throughput for AkiTTY 2.7.2, Ghostty 1.4.0, cmux 0.65.2.2, Alacritty 0.17.0 and Kitty 0.51.0. Each row shows 110 transfers. Rings mark throughput at the median elapsed time.](docs/images/macos-pty-throughput.svg)](docs/images/macos-pty-throughput.svg)

We tested the released apps on December 16, 2026 (UTC) with macOS 27.2.1,
Menlo 12 pt and hidden 98×25 terminals with zero scrollback. Each rate
uses the median duration of 110 transfers, timed from the first PTY write
to the cursor position reply. This measures output throughput. Visible
drawing and input latency need separate tests.

Those four workloads are limited mostly by the cost of moving output
through a macOS PTY, 1 KiB at a time. The
[2.7.3 escape-heavy comparison](docs/PERFORMANCE.md#escape-heavy-output-one-filter-scan-and-csi-eviction-without-allocation)
used hidden windows and 5,000 lines of scrollback. RGB logs rose 13.1%,
synchronized status lines 37.0%, cursor redraws 23.4%, and coloured CJK
and emoji 9.1%. ASCII, ANSI colour, and plain CJK in that run stayed at
the same ceiling, so the chart above is unchanged. Later workspace
presentation measurements are in
[Performance](docs/PERFORMANCE.md#persistent-workspace-presentation).

### Several busy windows

With 4 or 16 windows printing at once, **Ultra** had the highest total output
of the five terminals. AkiTTY's default, **Standard**, was behind Alacritty with
4 windows, and behind Kitty and Alacritty with 16.

[![Total output with 1, 4 and 16 busy windows for AkiTTY Standard, AkiTTY Ultra, Ghostty, cmux, Alacritty and Kitty. Each dot is one launch. Rings mark median throughput across five launches.](docs/images/macos-multi-window.svg)](docs/images/macos-multi-window.svg)

| | AkiTTY Standard | AkiTTY Ultra | Ghostty | cmux | Alacritty | Kitty |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 busy window, MiB/s | 287.1 | **292.9** | 248.0 | 257.3 | 126.4 | 87.1 |
| 4 busy windows, MiB/s | 157.4 | **309.9** | 138.2 | 137.1 | 236.2 | 146.2 |
| 16 busy windows, MiB/s | 88.1 | **293.0** | 13.0 | 13.2 | 103.4 | 135.3 |
| Redraw in another window during the 16-window test | **0.7 ms** | 2.1 ms | 6.4 ms | 3.7 ms | 20.4 ms | 87.3 ms |
| App CPU, 16 simulated agents, all visible | 63% | 62% | 86% | 85% | 50% | **39%** |
| App memory, same agents, all visible | **512 MiB** | 515 MiB | 706 MiB | 920 MiB | 832 MiB | 642 MiB |
| App CPU, same agents, app hidden | 13% | 13% | 14% | 24% | 11% | 12% |

100% CPU is one core. The simulated agents each update their window 30 times a
second. For that lighter load Ultra makes no difference. While the windows are
visible, AkiTTY uses less CPU than Ghostty and cmux, but more than Kitty and
Alacritty. Memory covers the main app process; with the app hidden, Ghostty used
less than AkiTTY. We tested an unreleased
AkiTTY build after 3.0.3 on December 25, 2026 (UTC) with 5,000 lines of
scrollback, and the same releases of the other apps as above.
[Method and limits](docs/PERFORMANCE.md#several-busy-windows-in-five-terminals)

Choose **Ultra** under **Settings → Sessions → Performance** if you often have
four or more panes printing heavily, such as parallel builds. If other work already
fills the CPU, four busy panes can run slower than in Standard. One or two busy
panes gain nothing, so **Standard** stays the default. Persistent workspaces
always use Standard.
[Ultra measurements](docs/PERFORMANCE.md#ultra-throughput-with-several-busy-sessions)

In a [separate comparison with the previous release](docs/PERFORMANCE.md#paired-release-checks),
AkiTTY 2.7.2 gained **3.50%** across these four workloads with the default
5,000 lines of scrollback. CJK and combining text improved **16.33%**.
With scrollback off, the two releases performed similarly (+0.38%).

[App versions and settings](benchmarks/README.md#macos-pty-apps-and-settings) ·
[Raw timings](docs/PERFORMANCE.md#macos-pty-throughput) ·
[Recompute the table](benchmarks/README.md#pooling-macos-pty-runs) ·
[Rebuild the chart](benchmarks/README.md#rebuild-the-pty-chart)

## Windows and Linux

The installable app is macOS only. AkiTTY Web runs the same Rust terminal
engine, compiled to WebAssembly, in a browser on Windows, Linux, and macOS.
AX Code Desktop embeds the [private source package](packages/akitty-web/README.md).
You can also [build a standalone browser module](packages/akitty-web/README.md#build-a-standalone-browser-module)
and try it on a static site. The host supplies the shell and PTY.

<a id="build-and-run"></a>

## Build from source

Requires Apple Silicon, macOS 27.3+, Xcode 27.3, Rust 1.101.0 (pinned in
`rust-toolchain.toml`) and Node 22.18+.

```sh
rustup toolchain install 1.101.0 --profile minimal --component clippy --component rustfmt --target wasm32-unknown-unknown
scripts/build-app.sh debug     # try local changes
open build/Akitty.app
```

`scripts/build-app.sh release` requires a clean, committed checkout.
`scripts/verify.sh` runs the full gate: Rust, Swift, TypeScript, WebAssembly,
ABI compatibility, browser tests, and release tooling.
[Contributing](CONTRIBUTING.md) · [Architecture](docs/ARCHITECTURE.md) ·
[Release process](docs/RELEASING.md) · [Unreleased changes](docs/releases/unreleased.md)

<a id="shortcuts"></a>

## Documentation

| What you need | Guide |
| --- | --- |
| Set up a workspace, search, or change preferences | [User guide](docs/USER_GUIDE.md) |
| Use a terminal pane from your phone through Cloudflare | [Remote Control manual](docs/REMOTE_CONTROL.md) |
| Set up an agent CLI, review requests, or resume a conversation | [Agent workflows](docs/AGENT_NATIVE.md) · [MCP bridge](docs/MCP.md) |
| Use the keyboard, VoiceOver, or Siri | [Shortcuts](docs/USER_GUIDE.md#keyboard-shortcuts) · [Accessibility](docs/ACCESSIBILITY.md) · [Siri](docs/SIRI.md) |
| Integrate a program or host | [Program SDK](packages/akitty-sdk/README.md) · [Shell integration and host control](docs/AGENT_WORKFLOWS.md) · [C ABI](docs/ABI.md) |
| Check what is tested and planned | [Compatibility](docs/COMPATIBILITY.md) · [Roadmap](docs/ROADMAP.md) |
| Everything else | [Documentation index](docs/README.md) |

## License and acknowledgments

AkiTTY is MIT licensed. The native and web terminals use the independently
authored `akitty-vt` engine. Thanks to the Ghostty, Alacritty, and VTE
contributors for earlier engines and design references, and to iTerm2 and
Kitty for architectural ideas and protocol work. [License](LICENSE) ·
[Engine provenance](third_party/TERMINAL_ENGINE.md) · [Third-party notices](THIRD_PARTY_NOTICES.md)
