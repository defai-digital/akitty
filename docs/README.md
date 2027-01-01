# AkiTTY documentation

Start with the [project README](../README.md) for installation and an overview.
Read the [latest published release notes](https://github.com/defai-digital/akitty/releases/latest) or see
[unreleased changes](releases/unreleased.md) for other work on `main`.

[AkiTTY 3.1.2 release notes](releases/3.1.2.md) · [3.1.1](releases/3.1.1.md) · [3.1.0](releases/3.1.0.md) · [3.0.10](releases/3.0.10.md)

## Remote Control

On the Mac, open **Shell** and choose the command for your session.
[Pair by QR code or Copy Link](REMOTE_CONTROL.md#first-connection), then compare
the six digits and click **Allow** on the Mac if they match your request.

- [Choose a temporary address or your own domain](REMOTE_CONTROL.md#what-you-need). The default is a new `*.trycloudflare.com` name and needs no Cloudflare account. A domain you already have on Cloudflare can be set up once and reused.
- [Share Pane to Remote Control…](REMOTE_CONTROL.md#share-a-pane) pairs a phone with the focused pane.
- [Add Pane to Remote Control](REMOTE_CONTROL.md#choose-panes-and-phones) shares another pane with a connected phone.
- [Share Pane to New Remote Control Session…](REMOTE_CONTROL.md#choose-panes-and-phones) pairs another phone.
- [Share Detached Workspace to Remote Control…](REMOTE_CONTROL.md#share-a-detached-workspace) shares selected panes on this Mac or an SSH host while the window stays closed.

- [Switch between Single, Split, and Grid](REMOTE_CONTROL.md#switch-panes).
- [Reconnect after a drop](REMOTE_CONTROL.md#reconnect-after-a-drop), [stop sharing](REMOTE_CONTROL.md#stop-sharing), or [troubleshoot the tunnel](REMOTE_CONTROL.md#troubleshooting).

## Use the app

| Guide | Covers |
| --- | --- |
| [User guide](USER_GUIDE.md) | Opening folders and programs, tabs and splits, search, profiles, window layouts, persistent workspaces of up to eight panes, phone sharing, the Quick Terminal, sounds, agent tasks, settings, and keyboard shortcuts. |
| [Remote Control](REMOTE_CONTROL.md) | Share panes with up to four phones, choose a temporary `*.trycloudflare.com` address or your own Cloudflare domain, pair devices and troubleshoot connections. |
| [Agent workflows](AGENT_NATIVE.md) | Agent setup, approvals, [Request History and receipts](USER_GUIDE.md#find-a-request-and-check-its-receipt), Agent Overview filters, conversation resume, worktree tasks and the event timeline. |
| [Local MCP bridge](MCP.md) | Connecting any stdio MCP client to AkiTTY's approval queue. |
| [Approval demo](AGENT_DEMO.md) | A reproducible request, denial, and approval with the bundled companion. |
| [Siri and Shortcuts](SIRI.md) | The ten default App Shortcuts, two automation actions, four workspace actions, setup and troubleshooting. |
| [Accessibility](ACCESSIBILITY.md) | Keyboard and VoiceOver use, and current validation status. |

## Integrate with AkiTTY

| Guide | Covers |
| --- | --- |
| [Program SDK](../packages/akitty-sdk/README.md) | Titles, status, progress, and tab sprites from a program running in the terminal, plus the trusted host entry. |
| [Shell integration and host control](AGENT_WORKFLOWS.md) | bash/zsh hooks, command observations, folder-aware history, and the lease/approval contract for embedding hosts. |
| [C ABI](ABI.md) | The versioned native interface used by the Swift app and other native hosts. |
| [AkiTTY Web](../packages/akitty-web/README.md) | Embedding the browser terminal, its API, and read-only agent tools. |

## Develop AkiTTY

| Guide | Covers |
| --- | --- |
| [Contributing](../CONTRIBUTING.md) | Repository map, build and test commands, generated files, and local file policy. |
| [Architecture](ARCHITECTURE.md) | Component ownership, engine, PTY pipeline, rendering, and known limitations. The [project README](../README.md#components-and-workflow) has the system and workflow diagrams. |
| [Compatibility](COMPATIBILITY.md) | What each capability is tested against and where qualification stops. |
| [Roadmap](ROADMAP.md) | Current priorities and feature candidates. |
| [Performance](PERFORMANCE.md) · [Benchmarks](../benchmarks/README.md) | [2.7.2 app throughput](PERFORMANCE.md#macos-pty-throughput), [2.7.3 escape-heavy output](PERFORMANCE.md#escape-heavy-output-one-filter-scan-and-csi-eviction-without-allocation), [workspace presentation](PERFORMANCE.md#persistent-workspace-presentation), [engine comparisons](PERFORMANCE.md#reference-engine-throughput), raw timings and reproduction steps. |
| [Releasing](RELEASING.md) | Versioning, signing, notarization, publication, and the SDK package. |
| [Engine provenance](../third_party/TERMINAL_ENGINE.md) · [Web provenance](../packages/akitty-web/PROVENANCE.md) | Engine ownership, historical origins, and WASM build verification. |

## Release notes and history

- [Release notes](releases/) for every version, and [unreleased changes](releases/unreleased.md).
- [Independent engine migration](archive/ENGINE_MIGRATION.md) and the
  [original quality milestone](archive/QUALITY_IMPROVEMENTS.md) are kept for
  reference. They describe past work and are not updated.

## Writing documentation

- Put user-visible changes in `releases/unreleased.md`.
- Use the latest published release link for download and release notes navigation.
  Keep specific versions in release history, compatibility notes, and benchmark results.
  Other guides describe current behavior, so they need no edits at release time.
- Keep user steps in the user guide or agent workflows, contracts and limits in
  the reference guides, and planned work in the roadmap.
