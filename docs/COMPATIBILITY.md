# Compatibility and qualification

This matrix records current AkiTTY behavior and its qualification limits.
The canonical [verification gate](../scripts/verify.sh) runs the required automated suites.
[Workspace qualification](WORKSPACE_QUALIFICATION.md) records separate PTY,
editor, SSH and concurrent CLI runs with their build identities and measurements.
[Release notes](releases/)

| Capability | Evidence | Qualification boundary |
| --- | --- | --- |
| Private Web package | [Offline consumer](../packages/akitty-web/browser/package.spec.ts), [static ES module](../packages/akitty-web/browser/standalone.spec.ts) | An ES2020 + DOM project loads the packed TypeScript source under a Vite subpath with default and explicit asset URLs. A plain HTTP host serves the built module in a nested directory. Tests check the pinned WASM, rendering, screen reads and input. The preview also checks export parity, resizing and teardown during loading. Other bundlers and the embedding application's PTY require separate tests. |
| ANSI/VT screen state, margins, cursor save/restore, alternate screen and query replies | [Shared Native/WASM streams](../crates/akitty-vt/tests/fixtures/streams.json), [native contracts](../crates/akitty-vt/tests/contracts.rs), [WASM checks](../scripts/test-vt-wasm.ts) | Curated fixtures at every byte split and deterministic edit/resize stress. The [external xterm profile](#external-terminal-tests) still reports failures. |
| Selection, soft wraps, wide cells and retained-row identity | Native screen/terminal tests, [Web selection tests](../packages/akitty-web/lib/selection-manager.test.ts), [real-browser canvas tests](../packages/akitty-web/browser/terminal.spec.ts), [native pointer tests](../macos/Tests/AkittyKitTests/PointerInteractionTests.swift), [accessible selection tests](../macos/Tests/AkittyKitTests/AccessibilityTests.swift) | Native tests cover wide glyphs, repeated drags, selection after scrolling and clearing Copy on resize or screen changes. Double-click selects a word and triple-click a line. With mouse reporting enabled, start a local selection by holding Option in the macOS app or Shift in AkiTTY Web at press. Real PTY and browser tests cover button pairing and modifier changes during a drag. Browser tests also cover held buttons when the alternate screen opens or mouse tracking stops. Font and clipboard coverage is limited to the exercised combinations. |
| Clipboard shortcuts and multiline paste | [Actual-PTY native paste tests](../macos/Tests/AkittyKitTests/PasteTests.swift), Web terminal/input tests | Native Command-V has priority over enhanced key encoding. Paste confirmation defaults on; Don't ask again persists only after Paste and can be restored in Settings. OSC 52 writes ask until Always allow, which Settings can turn back on. Programs cannot read the clipboard. Existing dialogs block additional terminal pastes. |
| CJK, combining marks and emoji | Native cell/grid and shared stream fixtures; browser glyph pixels | Native rendering and Web have distinct grapheme support profiles. Native mode 2027 is not advertised; the direct VT benchmark explicitly enables the same grapheme profile in both engines. |
| Physical IME and VoiceOver | Composition and accessibility API regressions, [workspace accessibility audit](../macos/Tests/AkittyKitTests/WorkspaceAccessibilityTests.swift), browser composition events and [manual qualification](ACCESSIBILITY.md) | The system accessibility client checks workspace selection, stale and disconnected state, and approval controls when macOS permission is available. Browser tests cover committing text from the terminal textarea and preserving the host page’s text. Physical input methods and VoiceOver require manual qualification. |
| Local bash/zsh prompt history | [Isolated interactive shell tests](../scripts/test_shell_integration.py), [workflow contract](AGENT_WORKFLOWS.md) | Qualified shell versions and remaining limitations are in [the bash and zsh qualification](AGENT_WORKFLOWS.md#bash-and-zsh-qualification). Vendor prompt frameworks need separate qualification. |
| Kitty keyboard and mouse protocols | Shared key encoder and VT stream fixtures, Swift/Web input tests and browser keyboard events | Ctrl+Shift+Tab and Alt+Shift+Tab preserve Backtab modifiers. An explicit zero leaves the Kitty keyboard stack unchanged. Host shortcuts and IME policy remain host-specific. A native PTY test checks press and release pairing across composition. Base-layout alternate keys use the documented supported layouts. Click, button-motion, and all-motion mouse tracking replace one another. Alternate-screen wheel input sends cursor keys only while DEC mode 1007 is enabled. |
| Kitty graphics | Native conformance/graphics tests and [optional external clients](../crates/akitty-core/tests/real_tools.rs) | Bounded implementation with explicit limits. Missing optional clients are skipped and do not establish compatibility. |
| Backspace (DECBKM) | [Native PTY and snapshot tests](../macos/Tests/AkittyKitTests/AkittyTests.swift), [browser key events](../packages/akitty-web/browser/terminal.spec.ts), shared stream fixtures | Mode 67 selects BS instead of DEL and Control inverts the mapping. Keyboard reports keep their Kitty identities. |
| Vim, Neovim, tmux and SSH workflows | [Real editor and OpenSSH trials](WORKSPACE_QUALIFICATION.md) plus protocol fixtures | Results cover the recorded operations, programs and versions. |
| Local command request, approval, denial and reclaim | [Native request tests](../macos/Tests/AkittyKitTests/AgentRequestTests.swift), [reproducible demo](AGENT_DEMO.md) | The receipt establishes queued input. Shell/program reports are untrusted; the demo checks one separate expected file effect. Ordinary agent subprocesses are outside this path. |
| Agent integration and approval queues | [Queue acceptance tests](../macos/Tests/AkittyKitTests/AgentAcceptanceTests.swift), [agent integration tests](../macos/Tests/AkittyKitTests/AgentIntegrationsTests.swift), [client settings tests](../macos/Tests/AkittyKitTests/AgentMCPSettingsTests.swift), [MCP bridge](MCP.md) | Local requests share per-pane queues. Claude Code and Codex supply supported Bash permission prompts. AX Code, Grok, Muse Code, Kimi Code and AGY use MCP and client-specific lifecycle reporting. Live agent testing requires the respective installed CLIs. |
| Program identity/status and event timeline | OSC 7501/771 and local recorder tests; [native contract](AGENT_NATIVE.md) | Program labels are self-reported. Retained event metadata is bounded, locally editable and incomplete. |
| Agent turn-activity tab marks | [Agent activity tests](../macos/Tests/AkittyKitTests/AgentActivityTests.swift); [native contract](AGENT_NATIVE.md#see-what-each-agent-is-doing) | Marks change only the tab, the Dock and Agent Overview. Reports are unverified and a crashed agent keeps its last mark until its pane reports again. Codex has no notification hook; its permission prompts appear as sheets. Sub-agent turns are not reported. |
| Find in All Terminals | [Search and navigation tests](../macos/Tests/AkittyKitTests/GlobalFindTests.swift), [core conformance](../crates/akitty-core/tests/conformance.rs) | Searches retained output in open ordinary panes, with a limit of 32 hits per pane and 100 overall. Persistent workspace windows are skipped. **⌘F** in a workspace still searches that pane. Open a result to reveal its match. Closed panes and expired rows are reported. |
| Native tab titles, focus and transfer | [Tab title tests](../macos/Tests/AkittyKitTests/TabTitleTests.swift), [title-bar tests](../macos/Tests/AkittyKitTests/CalmChromeTests.swift), [tab transfer tests](../macos/Tests/AkittyKitTests/TabTransferTests.swift), [shell exit tests](../macos/Tests/AkittyKitTests/TerminalExitTests.swift) | Tests cover title pacing, title-bar hit testing, first-click eligibility, drag dispatch through AppKit, the title-bar region AppKit reports to the window server, focus staying in the terminal, split-pane focus restoration, a live shell retaining its environment after transfer, and Find retaining keyboard focus when a background shell exits. Real pointer drags remain a manual check: one and several tabs, a tab added after the window opened, after resizing, the first press in a background window, dragging a tab out, and full screen. VoiceOver interaction is also manual. |
| Finder, command-line opens, and Dock commands | [Native file and Dock tests](../macos/Tests/AkittyKitTests/DefaultTerminalTests.swift), [isolated shell startup tests](../scripts/test_shell_integration.py) | Tests cover sender classification, confirmation prerequisites, shell quoting, and Dock tab targeting. Changing file associations uses macOS confirmation. `open -a` opens the containing folder for a file. |
| Session continuity | Quick-terminal toggle and lifecycle tests; [window-layout tests](../macos/Tests/AkittyKitTests/WindowLayoutTests.swift) | Hiding the quick terminal retains its live PTY. Named layouts save windows, tabs, splits and each pane's starting folder. An unchecked Include recent scrollback option stores up to 200 lines / 16 KiB of plain text per pane (128 KiB per layout) locally; Remove Stored Scrollback removes that text while keeping the layout. AkiTTY stores at most 20 named layouts. Restored text is searchable and copyable above a fresh shell, separated by markers. Processes are new. The opt-in Reopen Windows and Agent Conversations at Launch option ([resume tests](../macos/Tests/AkittyKitTests/AgentResumeTests.swift)) opens fresh shells and offers each pane's reported Claude Code, Codex, AX Code, Grok, Muse Code, Kimi Code or AGY conversation for a user-started resume. Saved layouts do not include persistent workspaces. |
| Persistent workspaces | [Layout and PTY tests](../crates/akitty-core/tests/workspaces/layout.rs), [native lifecycle tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift), [column and row tests](../macos/Tests/AkittyKitTests/WorkspaceColumnTests.swift) | Up to eight panes per workspace and 32 total per account. The running helper can report lower limits. A daemon with a 96-file limit admits five panes. Tests check pre-launch refusal at 14 files, usable capacity at 50 and 51, competing launches for the last slot and capacity recovery after ending panes. Reattachment checks include immediate exit with trailing output, shell PIDs, tab order, focus, split widths and heights, exit status, selected pane removal, interrupted creation and failed restore. Stacking requires support on both ends. Older helpers retain their existing flat or single-pane limits. A daemon restart or host reboot ends live sessions. |
| Remote Control | [Panel and protocol tests](../macos/Tests/AkittyKitTests/RemoteControlTests.swift), [cloudflared installer tests](../macos/Tests/AkittyKitTests/CloudflaredInstallerTests.swift), [phone client tests](../packages/akitty-web/remote/client.test.ts), [browser input test](../packages/akitty-web/browser/remote.spec.ts), [optional Linux SSH fixture](../scripts/test-workspace-ssh-mac.sh), [optional live tunnel](../macos/Tests/AkittyKitTests/RemoteLiveTunnelTests.swift) | One phone share can include up to 16 ordinary panes and attached local or SSH workspace panes. Split and Grid show up to four at once. The Mac can also [share selected panes in one detached workspace](../macos/Tests/AkittyKitTests/BackgroundWorkspaceTests.swift) with a dedicated phone share. This requires a helper with layout and workspace ID support. An approved phone can reconnect until its share ends. The isolated SSH fixture uses a Linux PTY and a simulated phone tunnel. Browser tests use a simulated Mac to check composition events, layout controls and Text reflow. Reader tests cover wide characters at wrap boundaries and selection during live output. Unit tests simulate safe-area padding and taps after a pinch. They do not qualify phone keyboards, device sleep or real network transitions. The live tunnel test needs network access and `cloudflared`, and it does not run in the default gate. The session is encrypted between the Mac and the phone; both sides are tested against the same vectors. Phone history is the last 200 lines and 16 KiB. Paste is limited to 16 KiB. |
| Launch under process limits | [Optional Linux startup test](../scripts/test-workspace-startup.py), [child cleanup tests](../crates/akitty-agent-core/src/child.rs) | With eight process slots in the offline Linux container, the test forces separate failures starting the reaper, worker, reader and shell. It checks that a refused launch leaves no startup marker, that descriptors and threads settle, and that the same daemon can start the next shell. |
| Local discovery in Agent Overview | [Window actions](../macos/Tests/AkittyKitTests/AgentOverviewTests.swift), [private daemon and picker](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift), [AppKit host](../macos/Tests/AppIntentsSystem/IntentHostChecks.swift) | A user action lists an existing local daemon. Tests cover a new app controller with five live shells, matching the focused shell PID, fresh review opt-in, busy and closed windows, cancellation and an empty filtered table. SSH discovery still requires choosing a host. |
| Workspace pane labels | [Sheets and reattachment](../macos/Tests/AkittyKitTests/WorkspaceTests.swift), [saved labels](../macos/Tests/AkittyKitTests/WorkspaceSavedLabelTests.swift), [storage](../macos/Tests/AkittyKitTests/SavedPaneLabelsTests.swift), [search](../macos/Tests/AkittyKitTests/AgentOverviewTests.swift), [approval separation](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) | Requires a stable workspace ID. Tests cover CJK labels, Find focus, numbered targets, sibling review, reused names, explicit consent per label, expiry, failed writes, clearing and ending panes. |
| Workspace output updates | [Daemon tests](../crates/akitty-core/tests/workspaces.rs), [native idle pane test](../macos/Tests/AkittyKitTests/WorkspaceTests.swift), [workspace soak](../CONTRIBUTING.md#optional-qualification-runs) | Real PTY output wakes idle panes. Tests cover a direct terminal-only watcher, a mismatched local relay, separate review connections, polling fallback, hidden output, disconnects and reattachment. A synthetic shell soak does not qualify independent agent clients or display latency. |
| Slow workspace screens | [Delayed refresh tests](../macos/Tests/AkittyKitTests/WorkspaceDelayTests.swift) | A dedicated helper is paused with three live panes. A simulated AppKit wake triggers checks across tabs. Tests cover a delayed first screen, input readiness, idle output, stale indicators, ordered typing and paste after recovery, confirmed exit and loss of the writer. Physical sleep and wake still need a hardware run. |
| Workspace timeouts | [Shared writer test](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) | A paused private daemon stalls five shells across two windows. The test waits for a pending review to expire, the relay's 20-second limit and a direct read's 25-second timeout. Fresh views recover the original shells and layout without the former review grant or writes queued behind the stalled reads. Input already sent may have taken effect. |
| Workspace tab status | [Tab tests](../macos/Tests/AkittyKitTests/WorkspaceTabStatusTests.swift), [local queues](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift), [optional SSH fixture](../macos/Tests/AkittyKitTests/WorkspaceLinuxTests.swift) | Tests cover mixed pane states, status after reordering, pending counts, narrow layouts, accessibility labels, unseen bells and activity after shell exit. Offscreen checks also measure contrasting pixels on the same status marks in light and dark appearances, using the window’s native scale and 1× and 2× sRGB bitmaps. These checks do not assess legibility in person or spoken output with VoiceOver. |
| Tab order | [Window and palette tests](../macos/Tests/AkittyKitTests/TabTransferTests.swift), [workspace tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift) | One-position moves cover keyboard access, background tabs, stale menu actions, Find selection, focused splits and reattachment with the original shell PIDs. Spoken position announcements still need human verification. |
| Detached terminal streams | [Native three-tab fixture](../macos/Tests/AkittyKitTests/WorkspaceContentTests.swift) | Three shells pause inside UTF-8, RGB and Kitty image sequences. They finish those sequences and synchronized updates while detached. Reattachment checks process identity, the alternate screen, cell widths and colors, combined emoji glyphs, OSC 8 links, cursor and per-pane image bytes under the same image ID. Offscreen software and Metal composites sample both image cells and a neighboring cell before and after replacing one hidden pane's image, then after a second attachment. Both read each terminal view's cache, including hidden tabs. The Metal case skips without a device. Physical IME input and pixels on a display require separate checks. |
| SSH workspace reconnects | [OpenSSH loopback fixture](../scripts/workspace-ssh-loopback.py) | The optional offline Linux container disconnects 100 times and checks four shell PIDs, output, two tabs and update notifications. It omits real networks, SSH host configuration and sleep/wake. |
| SSH permission reviews (Preview) | [Installed helper](../crates/akitty-core/tests/workspaces/info.rs), [Linux hooks](../crates/akitty-core/tests/workspaces/remote.rs), [Mac review tests](../macos/Tests/AkittyKitTests/SSHWorkspaceReviewTests.swift), [loopback results](WORKSPACE_QUALIFICATION.md#ssh-permission-review-and-app-intents) | Synthetic events cover expiry, disconnects and receipts. The [Mac–Linux test](../scripts/test-workspace-ssh-mac.sh) exercises OpenSSH over Docker stdio, AppKit sheets, four workspace actions, delayed output, reclaim and detach. The optional CLI trials ran Claude Code 2.1.346 and Codex 0.177.4 against an offline model fixture. Separate hosts, network loss, live providers and independent review remain open. |
| Swift App Intents | [Ordinary action tests](../macos/Tests/AkittyKitTests/SiriIntentTests.swift), [workspace action tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift), [metadata checks](../scripts/test_siri_metadata.py) | Tests exercise typed output, focus, expiry, both [native attach dialogs](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift), cancellation, command exclusion and SSH label privacy. A [private test app](SIRI.md#test-app-intents-in-a-private-app) runs all 16 actions in process, including command denial, one real PTY write and human reclaim. The list counter measures local action runs. It cannot establish which caller invoked the action. Packaging checks 16 actions, two entity queries, ten default shortcuts, type descriptors, authentication, modes and phrase training. [On-device Siri and Shortcuts checks](SIRI.md#build-and-verification) remain separate. |
| Agent Request History | [Queue and navigation tests](../macos/Tests/AkittyKitTests/AgentAcceptanceTests.swift), [archive tests](../macos/Tests/AkittyKitTests/RequestArchiveTests.swift), [workspace receipt tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) | Covers 64 concurrent requests, ID reuse after eviction or restart, opt-in retention, deletion, storage errors and a real local PTY with an induced post-dispatch journal failure. Reattaching with reviews enabled can confirm queued input in the same launch. Saved summaries are read-only. Execution success, live agent behavior and physical accessibility interaction require separate validation. |
| Local decisions during output | [Five-pane approval test](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) | Two shells request the same command while three siblings print status text. AppKit clicks Deny and Run Once. The test checks tab counts, history, the original shell PID and both receipts on all five panes. Only a file written by the selected shell establishes execution in this fixture. |
| Local workspace approvals (2.7.0) | [Daemon and lifecycle tests](../crates/akitty-core/tests/workspaces/local.rs), [native approval tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) | Isolated debug fixtures run real bash/zsh PTYs, review sheets, reclaim, detach, timeouts, lost replies, per-pane receipts, renewed bindings, directory changes and forged foreground reports. The full gate separately exercises 32 simultaneous workspaces and 1,000 reattachments from a 256-descriptor soft limit, checking original shell PIDs, descriptors and threads. Bundled Claude Code and Codex hook fixtures exercise decision handling. Signed distribution pairing, live third-party clients, sleep/wake and multi-day reliability require separate qualification. SSH reviews have their own opt-in and never appear in local IPC. |
| Parser/grid/reflow performance | [Native/WASM benchmark](../benchmarks/README.md) with raw samples and state equivalence | Excludes PTY, font rendering, key-to-paint latency, idle power and long-term memory behavior. No competitor ranking is inferred. |
| ProMotion display timing | [Native refresh policy tests](../macos/Tests/AkittyKitTests/AkittyTests.swift), [renderer architecture](ARCHITECTURE.md) | ProMotion is the display target. Use a physical display to measure presentation cadence and key-to-paint latency. The published PTY benchmark measures write-to-reply throughput with the apps hidden. |
| Native renderer fallback warning | [Pane status tests](../macos/Tests/AkittyKitTests/CalmChromeTests.swift) | Forced software rendering shows a short warning with full diagnostics in the tooltip and accessibility help. The warning and keyboard reclaim action coexist during an agent input lease. |

## Starting a project

The [creation tests](../macos/Tests/AkittyKitTests/WorkspaceStarterTests.swift)
operate the actual dialog and check distinct process IDs, project directory,
focus and reattachment for both local starter layouts with and without
temporary names. They check that each shell starts without injected input,
label capacity is checked before creation, and selecting one label to save
leaves the others temporary. A relay fixture
counts requests when helpers are older, over their advertised limits,
silent after receiving a create or returning the wrong layout. Cancelling
after a relay records the request still presents recovery instructions
and sends no second request.
The [daemon tests](../crates/akitty-core/src/workspace.rs) inject a launch
failure at each position. [Local review tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift)
check five distinct control channels, cancellation and a terminal-only
reattachment. The five-shell test also changes both split positions and
per-tab focus before detaching with the final, single-pane tab selected.
The same suite runs five simultaneous instances of the bundled
`akitty-agent` hook client. The synthetic Claude Code and Codex prompts
share a command, directory and conversation ID. The tests read the native
sheet labels and check each caller's actual reply across tab and pane moves,
denial, approval, cancellation, reclaim and detach. A separate test opens
two workspaces whose first panes both request the same command and checks
the PID written by the approved shell. These cases do not call a model.
The [divider tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift)
compare the actual widths of four restored views to their saved ratios,
including a leading or trailing pane spanning 70 percent of the row.
The [display change tests](../macos/Tests/AkittyKitTests/WorkspaceBackingTests.swift)
check a hidden tab, simulated half-point rounding on both axes, saved
proportions after reattachment and one-point edits awaiting a save,
including the last column after closing its neighbour.
When two available screens have different backing scales and room for
the window, the suite also moves an invisible test window between them.
The [window lifecycle tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift)
close an occluded three-pane window without animation, then verify that
the original workspace identity, shell PID and keyboard focus return in a
new window with default transitions. A second test uses a wrapped
`/bin/sh` prompt and a resize trap. It checks the shell PID, screen
text and grid after reattaching, then checks that an intentional
resize reaches the shell. A separate test restores a resized five-pane
workspace without re-enabling local review. The [size tests](../macos/Tests/AkittyKitTests/WorkspaceWindowSizeTests.swift)
simulate a smaller visible area, full-screen entry and a failed save
during a later resize. They leave screen locking and sleep settings alone.
A [simulated wake](../macos/Tests/AkittyKitTests/SleepWakeTests.swift)
checks immediate refresh in both tabs and verifies all four original
shells, including an ordinary terminal, with fresh replies. [Physical
sleep and wake](../CONTRIBUTING.md#check-system-sleep-and-wake) remain
separate checks.
[Pane move tests](../macos/Tests/AkittyKitTests/WorkspacePaneMoveTests.swift)
check both tabs' proportions at the eight-pane limit, activity callbacks,
stale menu choices, Find focus and the last saved grouping after a lost
writer. The menu tests supply a key window to the delegate. Physical
keyboard navigation and VoiceOver still need manual checks.

The divider, move and reorder tests set a short prompt on the private
shells. They check for both the original PID and the pane label before
asking each shell for a fresh reply with that PID. A real width change
can reflow the line containing the cursor. When a wrapped prompt fits
on one row again, the Mac's interactive `/bin/sh` can move up a row
while repainting it and overwrite earlier output. This also occurs in
2.7.3. The unchanged-size test above keeps its wrapped prompt to detect
unnecessary resizes during attachment. Custom startup files and other
line editors may behave differently.

## Reading a disconnected workspace

[Last screen tests](../macos/Tests/AkittyKitTests/WorkspaceLastScreenTests.swift)
cover plain text and CJK, the UTF-8 limit, explicit copying to an isolated
pasteboard, focus in a split, a disconnected writer during composition,
completed selections, file or text drop rejection and late answers to paste
and program clipboard prompts. A separate real shell
waits for a disconnect, writes a numbered sequence longer than the grid
and signals completion before the host reconnects. The test verifies the
unchanged prior screen and reads each page from the restored PTY in order.
The [local attachment tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift)
drive both dialogs, check the original shell PID and fresh review setting
across a five-pane reconnect, cancel a stalled listing and keep the last
screen when a workspace name is reused. [Picker tests](../macos/Tests/AkittyKitTests/WorkspaceTests.swift)
cover unavailable entries, 32 similar names and changing the choice after
checking local review.
The [Mac-to-Linux SSH fixture](../macos/Tests/AkittyKitTests/WorkspaceLinuxTests.swift)
also verifies the SSH label, both panes losing their writer, **Reattach…**, the original
shell and workspace identity, paged history and reviews staying off on
reattachment. Both tests keep the daemon alive. Neither restores history
after daemon loss.

## AX Code Desktop Web trial

On 18 December 2026 UTC, the [Desktop integration test](../packages/akitty-web/browser/desktop.spec.ts)
used UI source from AX Code Desktop at
`339d86a32e2eb8e8ecd89b9d5ca3ece20b884b47` on Apple Silicon macOS 27.2.1.
The two private Web trees were checked against separate AkiTTY commits.

| Web version | AkiTTY commit | Imported files | SOURCE.json SHA-256 |
| --- | --- | ---: | --- |
| Desktop 0.6.12 | `27ff1eac3650807bcaa76f1f63bba00988c85e31` (v1.4.1) | 57 | `b877556bc5f941ab252fdeae3ee34a256ed97c8da59fa57378f78d8a756f2c08` |
| Trial 0.6.32 | `0472cddeb01fd88531791b53e35cd34f8b09cb1c` (untagged) | 62 | `bb81f3042ae87a01e4535d4cd23c15dd6354a4aa1980aec6ca8c424d682fd6c3` |

Both trees passed UI component checks in Chromium 156.0.8078.4, Firefox
157.0 and WebKit 27.2. Each browser loaded the expected WASM, displayed
a canvas, and exercised CJK buffer contents, focus, keyboard forwarding,
resize, session replacement and unmount. The host's TypeScript 5.9.3
caught a NodeList iteration dependency in an earlier candidate. Both
trees now type-check with that compiler and the original DOM libraries.

The [source handoff](../packages/akitty-web/README.md#reproduce-a-desktop-source-import)
was also exercised in a disposable Desktop checkout. Its verification
hook accepted the new manifest. The Web tests passed 729 cases with two
skips, and the UI type check and all ten mocked viewport tests passed.
A separate Vite 7.3.7 build of the real component ran in the three browsers.

The separate [Electron check](../packages/akitty-web/scripts/test-desktop-electron.mjs)
used Desktop at `ab1a73df7ba4205c8688fc89192a82abc4d165d1`, Vite 7.3.7,
ASAR 3.4.1 and Electron 45.2.3 on the same Mac. Two quick width changes
from 780 to 660 to 512 pixels exposed a stale host size in both Web versions.
The terminal settled at 55 × 22, while the last host callback still said
71 × 22. The earlier browser check used a single settled resize.

In an isolated Desktop checkout, subscribing to the terminal's final
`onResize` event while retaining the initial size report fixed the mismatch.
Both Web versions then passed all three cases per version. The ready case
checked canvas pixels, keyboard input, the rapid resize, primary and alternate
screens, session replacement and teardown. The other cases checked missing
WASM and an unsupported ABI under the host's packaged content policy.
These runs used a temporary renderer archive and the real host component.
They did not exercise a host PTY or the complete Desktop app, change
Desktop's tracked Web dependency or authorize registry publication.

### Web 0.6.33 with the phone page built separately

On 21 December 2026 UTC the isolated Desktop checkout at `ab1a73d` used
the same local resize fix. Its pinned Web 0.6.12 and each Web 0.6.33
import below passed the Chromium, Firefox, WebKit and three Electron
checks above. The trial kept Desktop's dependency pin and installation
unchanged. Select both the Web version and the AkiTTY commit when
[reproducing an import](../packages/akitty-web/README.md#reproduce-a-desktop-source-import).

| AkiTTY commit | Imported files | SOURCE.json SHA-256 |
| --- | ---: | --- |
| `41b10192abe2f013730452cdaca5b3d94d30af46` | 64 | `6c0382ee57115ad29b37f24b07d659a4da0681548f8102a118f92b8143b2be89` |
| `34838557f34ac328f2122fc82279c28466d83a5a` | 64 | `a45b957ccb6ff2d06ab36d009e13e54d24bf67b609cf00927ca5bdb1826dfdb2` |

The Desktop verification hook and TypeScript 5.9.3 accepted each staged
import. Each passed 733 Web tests with two skips. The Mac phone page
remained outside both exports.

- At `41b1019`, the Mac app's phone JavaScript, standalone ES module
  and WASM each matched the corresponding bytes from `906fc12`. The
  AkiTTY checkout passed 102 phone page tests. The standalone manifest
  SHA-256 was `a7a70001f07871f7666d4947f86b6b33a0d9a0f77e537a02a7838731509cb09d`.
- At `3483855`, only the WASM and two provenance files changed among
  the 64 files. The 80 shared VT fixtures passed at every byte boundary
  and 106 phone page tests passed. The standalone manifest SHA-256 was
  `bd791d4b63ec6f32482b83aa01bf447e02af6c1d6a071aef018c57b3e2e7741d`.

## macOS deployment target checks

The installed app requires **Apple Silicon and macOS 27.3 or later**.
[The target check](../scripts/check-macos-target.sh) exports the current
commit to a private directory, changes only that copy's deployment settings
and builds the three native executables. It checks each Mach-O minimum,
validates the App Intents metadata and linked types, runs the Siri, workspace
and request archive tests, and compares the resolved package pins. No app
is installed or published.

```sh
scripts/check-macos-target.sh 26.0
scripts/check-macos-target.sh 27.0
scripts/check-macos-target.sh 27.2
scripts/check-macos-target.sh 27.3
```

Version 3.1.0 raised the minimum from 27.2 to 27.3. The results below
predate that change.

On 2026-12-17 UTC at `85e7c47`, targets 26.0, 27.0 and 27.2 built on Apple Silicon
with Xcode 27.3 and macOS 27.2.1. Each produced the requested minimum for
Akitty, akitty-agent and akitty-workspace. All three emitted the same 14
actions and identical `extract.actionsdata` bytes (SHA-256
`931a143ac483492c332d27f5ffc69ac66a279c1f294af42116da9a7ba02557f0`).
For each target, 73 tests passed and the optional Docker test was skipped.
The [Mac–Linux integration test](../scripts/test-workspace-ssh-mac.sh)
passed separately with the normal 27.2 target, all four workspace
actions and seven permission turns using Claude Code and Codex.

All tests executed on **27.2.1**. A lower minimum still needs actual
machines for launch, Shortcuts discovery, rendering, input methods,
installer and update checks. Support before macOS 26 would also require
handling the unavailability of `IntentModes` and `NSGlassEffectView`.

## External terminal tests

Native and Web tests cover DEC left and right margins, origin-relative
cursor reports, rectangular scrolling and wide characters at the edges.
[Insert Column and Delete Column](https://vt100.net/dec/ek-vt520-rm.pdf#page=191)
move cells from the cursor through the right margin on every row in the
scroll region. The cursor must be inside the region. Tests check unchanged
side panels, default and clipped counts, delayed wrap and removal of split
wide glyphs. A VT level below four disables these two operations.

[Rectangular operations](https://vt100.net/dec/ek-vt520-rm.pdf#page=189)
support copying, erasing and filling the active screen at VT level four
or higher. Both ends of each span clamp to the addressing area before
the order is checked, as in xterm 414. With origin mode enabled, both
sets of margins define that area. Overlapping copies preserve source
attributes and use at most one row of temporary cells. Page numbers
refer to the active screen only. A partial wide glyph becomes a blank.
Fill accepts decimal 32–126 and 160–255 and treats a missing or zero
character as a space. The grid holds no extra DEC pages.

[Character protection](https://vt100.net/dec/ek-vt520-rm.pdf#page=275)
is independent of color and other visual attributes. Selective line
and display erasure (DECSEL and DECSED) skips both DEC and ISO protected
text. Ordinary EL, ED and ECH respect only ISO fields delimited by
`ESC V` and `ESC W`. A screen with ISO fields keeps them in place during
ED 2 and does not move the partially erased page into history. Selective
rectangle erasure (DECSERA) checks only DEC protection and replaces each
erased glyph with spaces in its original rendition. Tests cover wide
glyphs, marks, links, color resets, copy, resize and the alternate screen.
A soft reset or an explicit conformance selection leaves the text in
place and suspends field protection. A new SPA or DECSCA selects the
respective protection again for fields that are still on screen. These
attributes affect display editing only.

[Changing](https://vt100.net/dec/ek-vt520-rm.pdf#page=182) and
[reversing](https://vt100.net/dec/ek-vt520-rm.pdf#page=244) visual
attributes (DECCARA and DECRARA) preserves the original text, color,
links, marks and protection. A range touching either column of a wide
glyph restyles both. DECSACE 0 and 1 address written text from the
first endpoint to the last, including full intervening rows. Mode 2
also affects unwritten cells within the specified rectangle. Parameter
0 operates on bold, underline, blink and inverse. Concealment has
separate controls. The native and WASM tests inspect both text and
attribute words at every input split.

[Mode 95](https://vt100.net/dec/ek-vt520-rm.pdf#page=228) suppresses the
screen clear normally triggered by a DECCOLM request. AkiTTY resets the
margins and homes the cursor. The host retains control over the window
and PTY dimensions. An explicit conformance level below five disables
mode 95.
Carriage return behavior varies among xterm versions. In a 20 × 8 VT420
profile with origin mode off and margins at columns 4 and 11, a return
from column 5 inside the scrolling region reached column 4 in xterm 398
and column 1 in xterm 414. AkiTTY defaults to column 1. Select the left
margin with `CSI > 1 e` or use origin mode. An explicit seven-bit DECSCL
selection limits mode reports at lower levels and enables column margins
from level four. These controls do not provide complete DEC emulation.

[esctest2](https://github.com/ThomasDickey/esctest2/tree/82893b9fcf97cedc5c856d70dc2fbfde8a3bc6bb)
runs separately from AkiTTY. To run the full xterm profile on a native build
host, start in this repository with Python 3 and the pinned Rust toolchain.
Keep the external checkout outside this repository.

```sh
suite_dir="$(mktemp -d)"
git clone https://github.com/ThomasDickey/esctest2.git "$suite_dir/esctest2"
git -C "$suite_dir/esctest2" checkout --detach 82893b9fcf97cedc5c856d70dc2fbfde8a3bc6bb
mkdir -p build
python3 scripts/qualify-esctest.py "$suite_dir/esctest2" >build/esctest.json
```

By default the runner links the native debug core through ABI 1, creates an 80 × 25 PTY
with no scrollback and runs the unmodified suite with a one-second response
timeout. The core reads every escape sequence and supplies all replies.
The driver provides no screen contents or simulated responses. The tests
have no GUI window, display server, clipboard access or shell integration.
Use `--family DECALNTests` to narrow a diagnostic run.

Exit code 0 means the selected profile reported no failures, 1 means it
completed with failures, and 2 means the run was incomplete. The runner
checks every case against the upstream totals, including all 640 cases
when no family is specified. Counts of profile-specific expected differences,
assertions, timeouts and unexpected successes remain separate. A checksum
timeout can prevent a screen-content assertion from running. It does not
establish that the underlying edit or cursor operation failed.

All five arm64 runs on macOS 27.2.1 completed the same 640 cases in 87
families. Each linked JSON file records the source commit, native library
digest, per-family results, test revision and run settings. The failure
total includes unexpected successes under the suite's profile rules.

| Source and report | Passed | Expected differences | Assertions | Checksum timeouts | Other timeouts | Unexpected successes | Total failed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| [01617f2](qualification/esctest2-01617f2.json) | 152 | 38 | 106 | 239 | 99 | 6 | 450 |
| [9abbfd4](qualification/esctest2-9abbfd4.json) | 158 | 38 | 100 | 239 | 99 | 6 | 444 |
| [3d0b429](qualification/esctest2-3d0b429.json) | 190 | 38 | 75 | 239 | 92 | 6 | 412 |
| [016360a](qualification/esctest2-016360a.json) | 200 | 38 | 64 | 240 | 92 | 6 | 402 |
| [fcdc8de](qualification/esctest2-fcdc8de.json) | 201 | 38 | 63 | 240 | 92 | 6 | 401 |

The first six additional passes cover screen alignment and horizontal
indexing. Later gains include palette queries, device status, private
mode reports, reverse wrapping and saved modes. The fourth run added ten
passes in cursor movement, column margins and status reports. One more
autowrap case reached the screen check after passing its cursor assertion.
It timed out because the core still omits the DECRQCRA screen checksum
reply. The fifth run added one mode report pass for the backarrow key
(DECBKM). The other 86 families had identical counts.
Use the family breakdown to separate
unsupported queries from behavioral differences. The remaining failures
preclude a claim of full conformance. This test exercises the native PTY
and parser, without testing pixel rendering, input methods or Web hosts.

### Screen checks in an isolated VT

To investigate an operation that reached a checksum timeout, run both
profiles on the same clean revision. The driver matches each case by
family and method, even if the order changes. Inspect
`native_to_grid.checksum_timeout` in the resulting report.

```sh
python3 scripts/qualify-esctest.py "$suite_dir/esctest2" --compare-grid >build/esctest-pair.json
```

Use `--grid` to run only the diagnostic profile. It starts a separate
[Cargo example](../crates/akitty-core/examples/esctest_grid.rs) on the
master side of a new PTY. It feeds the same unmodified test suite's bytes
to a fresh 80 × 25 `akitty-vt` instance. This example computes DECRQCRA
responses from the actual cells at each query. It uses the
[suite's xterm 334 profile](https://github.com/ThomasDickey/esctest2/blob/82893b9fcf97cedc5c856d70dc2fbfde8a3bc6bb/README.txt)
with character sums, no attributes and spaces for blanks. It skips wide
continuation cells, normalizes each cell's text to NFC and reports a
16-bit sum. Only explicit in-bounds rectangles on the active page outside
a synchronized update are answered. Each report counts answers and
unsupported requests separately.

The diagnostic can also answer
[XTREPORTSGR](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html)
from the styles common to the selected cells. The `style_answered` and
`style_unsupported` counts are independent of the character sums. The
probe reads stored color indices or RGB values before theme mapping.
It does not measure how a font or a renderer draws them.

The example has no access to app sessions. The native core and Web engine
omit both screen readbacks. Grid results can diagnose editing, style and
cursor behavior. They do not count as additional native passes or establish
full Unicode or attribute compatibility. Both profiles must succeed for
a paired run to exit with code 0.

On Apple Silicon with macOS 27.2.1, each profile ran 640 cases. The last
four columns below count only the cases that timed out waiting for a
checksum in the native profile.

| Source and paired report | Native passes | Grid passes | Native checksum timeouts | Grid passes in subset | Grid checksum mismatches in subset | Other assertions in subset |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [f9d3813](qualification/esctest2-pair-f9d3813.json) | 201 | 371 | 240 | 170 | 69 | 1 |
| [0d6dd81](qualification/esctest2-pair-0d6dd81.json) | 202 | 440 | 240 | 238 | 1 | 1 |
| [a7e2b2f](qualification/esctest2-pair-a7e2b2f.json) | 203 | 501 | 240 | 239 | 0 | 1 |

The first paired run preceded DEC column and rectangle editing. All 201
native passes also passed in the grid profile. The grid answered 4,516
queries without rejecting a rectangle. Three expected differences became
unexpected successes under the other profile. Both still count separately
from passes.

The first two runs predate the style probe. The second run followed the
column, rectangle and field-protection changes. All 202 native passes
also passed in the grid profile. The remaining checksum difference in
that run reproduced only when ED followed an ISO-protected ECH case.
The intervening soft reset kept the old field active during erasure.

The third run includes the reset fix, attribute edits and the style
probe. The native result was **203 passed, 37 expected differences and
400 failed**. Of those failures, 61 were assertions, 240 checksum
timeouts, 92 other timeouts and 7 unexpected successes. All 203 native
passes also passed in the grid profile.

The diagnostic result was **501 passed, 33 expected differences and
106 failed**. The probe answered 4,540 checksum and 2,135 style requests
without rejecting any. Of the native checksum timeouts, 239 cases passed
and one reached a line-feed assertion in `SMTests`. The other 59
additional passes came from cases that had timed out waiting for a
style report. All 48 DECCARA and DECRARA cases passed in this profile.
There were still 62 assertions, 33 other timeouts and 11 unexpected
successes. Both profiles returned exit status 1.

The verification gate [checks the published totals](../scripts/test_esctest.py)
against the per-family counts and paired outcomes. Rerunning the external
suite requires the separate checkout described above.

## Checking local workspace approvals across an app update

The [App Intents test](SIRI.md#test-app-intents-in-a-private-app) also
covers a local workspace with reviews off. On macOS 27.2.1 the current
Swift client and relay recovered the live single shell of a private
v2.7.3 daemon. The run checked the same PID, retained output, expired
pane references and delayed output with the polling fallback. The
published helper SHA-256 was
`83e97c9c9b72dac3aa4efce641115ad130b16c566b224b8d2987fe866450c5a1`.
A separate [signed Sparkle upgrade](WORKSPACE_QUALIFICATION.md#signed-280-installation-and-upgrade)
from v2.7.3 to v2.8.0 preserved the original daemon, socket and shell
in a terminal-only workspace. A signed upgrade with approvals enabled
still needs a dedicated run.

The [native approval tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift)
replace an ad hoc app bundle while its daemon runs. They check shell continuity,
fresh approval and rejection of missing or unrelated helpers. Run
`bash scripts/test-workspace-upgrade.sh` with the v2.7.3 commit available
in local Git history to exercise the current client against a debug build
of that release and its shell integration. The client checks the original
daemon against an identical copy of its helper throughout the test.

On macOS 27.2.1, detaching during review cancelled the pending request.
The request service restarted with saving off and no restored rows.
Attaching without reviews exposed no agent target. After enabling summaries
and opting into reviews, one fresh approval appended the original shell PID
once. Restarting the service restored a read-only summary. A second request
with the same command required another decision and was denied. This test
rebuilds the service in-process and retains the event writer.

To qualify a pair of Developer ID builds, use an isolated account or test environment.

1. Create a local workspace with reviews enabled in the older app. Record
   the shell PID with `echo $$` and leave a harmless request pending.
2. Quit the app, keeping the daemon alive. Move the old bundle aside,
   install the new one at the original path and remove the old copy.
3. Reattach with reviews off. Check the PID and confirm that the pending
   command did not run. Detach, opt in again and approve a new request.
4. Check that the PID is unchanged and that a new workspace on the same
   daemon also accepts individually reviewed requests.

## Recording an external qualification

Record the AkiTTY commit/artifact, OS, application versions, terminal dimensions, font, shell/configuration,
exact input bytes, expected output and observed result. Include failed or skipped cases and a reproducer.
Separate automatic app-restart restoration, live-process continuation, and remote disconnect/reattach checks from optional saved plain-text history.
Named layout restore is covered; whether a saved pane's shell can still run its original program is not.
An engine ownership decision is architectural context; quality and performance need their own observations.
