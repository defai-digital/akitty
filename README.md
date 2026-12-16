<p align="center"><img src="assets/icon-source.png" width="128" alt="AkiTTY cat terminal logo"></p>

# AkiTTY

**A native macOS terminal for everyday shell work and AI coding agents.**

Organize projects in windows, tabs, and split panes. Find output across open
terminals, keep a quick terminal one shortcut away, and use Agent Overview to
see what your coding agents report. When an agent asks AkiTTY to run a command,
you review the exact command before anything is sent to the shell.

**Apple Silicon · macOS 27.2+ · Designed for ProMotion displays · MIT licensed**

[Install](#install) · [Features](#everyday-terminal-features) ·
[Agents](#work-with-ai-agents) · [User guide](docs/USER_GUIDE.md) ·
[Release notes](docs/releases/2.7.1.md) · [All documentation](docs/README.md)

## Install

Download **AkiTTY 2.7.1** for Apple Silicon, unzip it, and move **Akitty.app**
to Applications. [Download ZIP](https://github.com/defai-digital/akitty/releases/download/v2.7.1/AkiTTY-2.7.1-macOS-arm64.zip) ·
[Latest release](https://github.com/defai-digital/akitty/releases/latest)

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

<a id="quick-start"></a>
<a id="what-is-implemented"></a>

## Everyday terminal features

| When you want to… | Use… |
| --- | --- |
| Keep several tasks in view | Split a tab into side-by-side panes. Switching tabs returns you to the last focused pane. Drag a tab onto another window's title bar to move its running shells. [Organize a project](docs/USER_GUIDE.md#organize-a-project) |
| Find output you saw earlier | **⌘F** searches the current pane, including a persistent workspace. **⌥⌘F** searches retained output across open ordinary terminals and skips persistent workspaces. |
| Open a shell with project settings | Save a profile with its own font, font size, colours, cursor, shell, starting folder, and scrollback under **Settings → Profiles**. |
| Leave a shell running after you close its window | **Shell → New Workspace…** starts one named shell on this Mac, or on a Linux host over SSH. Closing the window detaches it. **Attach Workspace…** reconnects to the same shell. [Keep a workspace running](docs/USER_GUIDE.md#keep-a-workspace-running) |
| Review requests in a persistent local shell | Enable **Local Agent Requests** and select **Review local agent requests while attached** when creating a workspace on this Mac. Select the checkbox again on each attach. [Workspace approvals](docs/USER_GUIDE.md#review-requests-in-a-local-workspace) |
| Return to a window arrangement | Save named window layouts with **Shell → Window Layouts**. Reopening starts fresh shells and can include a short scrollback excerpt. |
| Reach a shell from another app | Enable the global Quick Terminal shortcut in **Settings → Keyboard**. Hiding the Quick Terminal keeps its shells running. |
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

Run your usual agent CLI inside an AkiTTY pane. **AkiTTY → Agent Integrations…**
shows which CLIs it found and installs the integration for each one.

| Agent | What AkiTTY can show or approve |
| --- | --- |
| Claude Code and Codex | Reported conversations and supported Bash permission prompts. **Allow Once** returns the decision to the agent, which runs the command under its own policy. |
| AX Code, Grok, Muse Code, Kimi Code, and AGY | Reported conversations and MCP requests to run a command in an AkiTTY pane. **Run Command** queues the approved command in that pane's shell. |
| Any other MCP client or script | Commands requested through the [local MCP bridge](docs/MCP.md) or the bundled `akitty-agent` companion. |

1. **Connect.** Open **AkiTTY → Agent Integrations… → Quick Start**, choose
   the CLI, and set it up. You can also install one row and choose
   **AkiTTY → Enable Local Agent Requests**. Restart the agent after a
   configuration change.
2. **Observe.** Open **Window → Agent Overview** (**⌥⌘A**) to see reported
   activity, who controls each pane's input, and queued approvals. Filter
   for **Needs Input** (a waiting approval or a waiting agent), **Failed**,
   or **Completed**, or turn on **Unread Only**.
   **⌥⇧⌘A** jumps to the next pane that needs attention.
   Open [Request History](docs/USER_GUIDE.md#find-a-request-and-check-its-receipt)
   to return to a specific approval or check a local workspace receipt
   without sending the command again.
3. **Approve or deny.** Review the exact command and its target pane in the
   native sheet. **Deny** is selected by default. In ordinary panes, an eligible Claude Code or
   Codex Bash prompt can offer **Always Allow** for that agent, exact
   command, and reported directory.
4. **Reclaim.** After **Run Command** or **Run Once**, check the terminal for the result and
   choose **Edit → Reclaim Terminal Control** to type in the pane again.
   Running commands continue.

From a Git checkout, **Shell → New Agent Task…** opens Agent, Tests, and Logs
panes for one task. **Review Agent Task…** shows the tracked changes and
observed test output, then copies feedback back to the agent.

Approval covers requests sent to AkiTTY. The agent's own subprocesses and file
operations keep using the agent's permissions. AkiTTY can also reopen your
windows and offer to resume the conversation last reported in each pane.
[Agent setup and approvals](docs/AGENT_NATIVE.md) ·
[Resume conversations](docs/AGENT_NATIVE.md#reopen-windows-and-resume-agent-conversations) ·
[Try an approval](docs/AGENT_DEMO.md)

## Components and workflow

[![The macOS app and AkiTTY Web share akitty-vt. The app adds akitty-core, akitty-agent-core, and the workspace daemon.](docs/images/akitty-components.svg)](docs/images/akitty-components.svg)

The Mac app and AkiTTY Web both run `akitty-vt`. The app adds PTY sessions,
Metal drawing, and approvals through `akitty-core`. Web leaves the shell to
the program that embeds it. A program SDK talks to the pane it is already
running in. `akitty-agent` and the MCP bridge stop at the approval sheet.
[Architecture](docs/ARCHITECTURE.md)

[![A native frame is read, parsed, snapshotted, and drawn. An agent command is reviewed before it runs. A workspace survives after its window closes.](docs/images/akitty-workflows.svg)](docs/images/akitty-workflows.svg)

A native frame is read, parsed, snapshotted, and drawn. An agent command is
reviewed before anything runs. A workspace keeps one shell after the window
closes. [Keep a workspace running](docs/USER_GUIDE.md#keep-a-workspace-running) ·
[Agent approvals](docs/AGENT_NATIVE.md)

## Siri and Shortcuts

Try **“Show agents in AkiTTY”** or **“Show the quick terminal in AkiTTY.”**
The Shortcuts app has ten AkiTTY actions for opening folders, managing panes,
and requesting a command for review. Every action requires local device
authentication. [Siri and Shortcuts guide](docs/SIRI.md)

<a id="macos-pty-throughput"></a>

## Performance

On 2026-12-14, the AkiTTY 2.6.0 candidate and four released terminals
ran the same PTY workloads on an Apple M3 Max with macOS 27.2.1. Each app had
45 timed samples per workload, a hidden 98×25 terminal, and zero scrollback.
The timer ran from the first payload write to the terminal's reply to a
trailing cursor-position request. Higher median MiB/s is better.

<img src="docs/images/macos-pty-throughput.png" width="840" alt="Box plots of PTY throughput in MiB/s for five apps across four workloads. Dots show individual samples, solid lines show medians, and dashed lines show means. Each red line labels the highest median in its workload.">

| Workload (median MiB/s) | AkiTTY 2.6.0 candidate | Ghostty 1.4.0 | Alacritty 0.17.0 | Kitty 0.51.0 | cmux 0.65.2.2 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 330.1 | 303.5 | 140.1 | 138.8 | 311.9 |
| ANSI color | 338.9 | 296.0 | 138.3 | 121.7 | 192.5 |
| CJK and combining text | 233.2 | 223.5 | 134.2 | 102.7 | 170.8 |
| Long lines | 334.0 | 306.6 | 139.4 | 142.5 | 318.0 |

Key-to-paint latency, idle power, and memory are measured separately.
[Method and raw data](docs/PERFORMANCE.md#macos-pty-throughput) ·
[Native rendering measurements](docs/PERFORMANCE.md#native-scrolling-cell-decoding-and-metal-uploads)

The app comparison above is the AkiTTY 2.6.0 candidate. It does not include
the later engine change. In a separate [headless engine test](docs/PERFORMANCE.md#reference-engine-throughput)
on an Apple M5 Max, the development build had a higher median
on all six workloads than the AkiTTY 2.6.0 engine at `b11a2f4` and than
libghostty-vt 1.0.1 and 1.0.2-dev at `f3e1f65bb`. The gain over AkiTTY 2.6.0
was 2.8% to 71.1%. The lead over the faster Ghostty build was 4.5% to 74.9%.
This test covers parsing, grid updates and scrollback growth. It excludes
PTY transport and rendering.

## Windows and Linux

The installable app is macOS only. AkiTTY Web runs the same Rust terminal
engine, compiled to WebAssembly, in a browser on Windows, Linux, and macOS.
It is a private source package embedded by AX Code Desktop, whose host starts
the shell and connects the PTY. [AkiTTY Web](packages/akitty-web/README.md)

<a id="build-and-run"></a>

## Build from source

Requires Apple Silicon, macOS 27.2+, Xcode 27.2, Rust 1.100.1 (pinned in
`rust-toolchain.toml`) and Node 22.18+.

```sh
rustup toolchain install 1.100.1 --profile minimal --component clippy --component rustfmt --target wasm32-unknown-unknown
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
