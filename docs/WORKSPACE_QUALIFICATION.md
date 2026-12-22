# Persistent workspace qualification

These runs started on 17–22 December 2026 UTC. The Mac was an Apple
M3 Max running macOS 27.2.1. The Mac reports identify the Darwin kernel
release as 27.2.0. Linux ran in ARM64 containers. Each test started a
private daemon and used live PTYs. Runs overlap in time and use different
development revisions. The [2.8.0](#signed-280-installation-and-upgrade) and
[2.8.1](#signed-281-installation-and-upgrade) checks used public packages.
One project kept its five shells through 100 forced exits of the AppKit
test host over 48 hours. On both macOS and Linux,
[32 shells ran for 72 hours](#three-days-with-the-original-32-shells)
with repeated reattachments. A separate [AppKit test](#longer-appkit-attachments)
restored the same 32 panes across 1,200 rounds. Memory trends in the Linux
daemon and the AppKit host need review.
A separate test kept four CLI processes alive for 21 hours.

The [instructions](../CONTRIBUTING.md#optional-qualification-runs) explain
how to repeat the tests. Linked JSON reports retain the measurements used
in each table. The covered-window report references seven full TSV series.
Run `python3 scripts/test_workspace_reports.py` to cross-check links, helper
digests, sample counts, cycle boundaries and receipts without opening a
terminal or contacting a provider. These checks validate internal consistency.
Process identity, file contents and the absence of leftover children are
runtime assertions in the harnesses. They cannot be reconstructed from
the summary counts.

## Workspace release checks

The proposed gates below apply to the persistent terminal. Check each
report's source revision, hardware and build configuration. Some
observations cover only a single machine or one development revision.
A command review records the human decision and delivery state. The
tests verify execution separately with files written by private shells.

| Check | Available evidence | Remaining work |
| --- | --- | --- |
| Q1. Two workspaces and eight active panes | [Two native projects](#two-workspaces-with-eight-active-panes), [display scale changes](#restoring-splits-across-display-scales), [five-pane project](#five-panes-with-three-coding-clients) and [tab selection](../macos/Tests/AkittyKitTests/WorkspaceTabStatusTests.swift) | Use the [reattachment walkthrough](USER_GUIDE.md#check-a-local-project-after-reattaching) in two visible windows on a low-memory Mac. Check typing, scrolling, focus and layout changes. |
| Q2. 72 continuous hours with 32 PTYs | [Six runs](#three-days-with-the-original-32-shells) kept the original 32 shells on Mac and Linux at `ed62246`, `10e7a69` and `8acf561`. | The signed 2.8.0 helper has [11 hours of continuous coverage](#reattachment-and-resource-recovery). Repeat the full duration on the signed build and monitor the GUI separately. |
| Q3. 1,000 detach and attach cycles | [Two projects](#two-workspaces-with-eight-active-panes), [fully covered windows](#fully-covered-windows), [fixed and moving panes](#fixed-and-moving-panes-across-two-build-configurations) and [longer attachments](#longer-appkit-attachments) with up to 32 PTYs per run. The [72-hour tests](#three-days-with-the-original-32-shells) counted 68,936 Mac and 138,144 Linux workspace reattachments. The [signed helper](#reattachment-and-resource-recovery) completed 1,592 grouped and 1,952 single-pane reattachments. | Repeat the [moving and fixed layout comparison](#long-memory-comparisons-with-moving-and-fixed-panes) on the signed GUI. The test host exceeded its memory budget at `ed78b71` and stayed within it at `f8ffd84`. |
| Q4. 100 SSH interruptions | [Short, four-minute and five-minute gaps](#appkit-recovery-after-ssh-interruptions) between the Mac and an isolated Linux container. | Repeat over a real network with a separately managed Linux host. |
| Q5. GUI exit and update | [Abrupt exits](#repeated-appkit-interruptions), [repeated window closes](#repeated-window-closes-with-three-coding-clients) and [development upgrade](SIRI.md#test-app-intents-in-a-private-app) preserve the original processes. Signed updates retained [one 2.7.3 shell](#signed-280-installation-and-upgrade) and [five 2.8.0 shells](#signed-281-installation-and-upgrade). | Verify approvals across a signed upgrade. |
| Q6. 100 creation and shutdown cycles | The [signed helper](#reattachment-and-resource-recovery) created and ended 3,200 PTYs in 100 cycles, returning to five descriptors and two threads each time. The [2,000-cycle repeat](PERFORMANCE.md#repeating-2000-shutdowns-with-one-counter-reader) used a development build. | Investigate the early rise in resident memory on a second Mac. |
| Q7. Visible output P95 ≤ 50 ms | [Three display modes](PERFORMANCE.md#workspace-output-across-displays) show repeated passes at 75 and 120 Hz. [Per-frame measurements](PERFORMANCE.md#workspace-presentation-by-frame) confirm the 30 Hz delay. [Four more pairs](PERFORMANCE.md#presentation-experiments-at-30-hz) show no consistent output improvement. | The 30 Hz result remains outside the target. |
| Q8. Foreground input P95 ≤ 100 ms | [Input under output](PERFORMANCE.md#workspace-output-across-displays) uses eight continuously updating background panes. | Check performance on the second Mac. The probe excludes hardware keyboard and panel response time. |
| Q9. CPU and memory within 10% | [Hidden windows](PERFORMANCE.md#hidden-workspace-cpu-and-memory), [history growth](PERFORMANCE.md#memory-during-repeated-workspace-attachment), [500 shutdowns](PERFORMANCE.md#daemon-memory-after-workspace-shutdown), [the shutdown repeat](PERFORMANCE.md#repeat-after-the-hangup-changes), [2,000 shutdowns](PERFORMANCE.md#two-thousand-shutdowns-on-one-mac-daemon), [detached host counters](#host-memory-after-detaching) and [interactive workloads](PERFORMANCE.md#workspace-output-across-displays) cover different costs. | The [2.8.1 shutdown test](PERFORMANCE.md#signed-281-shutdowns) flagged +185.578% RSS growth and two short cycles. The [72-hour Linux run](#three-days-with-the-original-32-shells) flagged a +0.738% trend. The [AppKit host](#longer-appkit-attachments) grew 20.764% after detach. The [signed helper](PERFORMANCE.md#five-hundred-shutdowns-with-the-signed-280-helper) showed +4.542% RSS in one run and [another](PERFORMANCE.md#allocator-observations-on-a-separate-signed-run) showed +108.134% RSS and +10.294% physical footprint. The hidden comparisons at `ed62246` and `d373439` remain inconclusive. The latter stopped on a baseline process accounting error after seven pairs. Investigate the 52.177%, 34.055% and [11.007%](PERFORMANCE.md#repeating-2000-shutdowns-with-one-counter-reader) post-shutdown RSS increases separately from continuous use. |
| Q10. Paired throughput | In [24 pairs from the release tags](PERFORMANCE.md#throughput-at-the-280-tag), all 27 median changes stayed above −5%. The largest drop was 2.56% for WASM alternate-screen feed. [Three earlier comparisons](PERFORMANCE.md#workspace-pty-and-headless-checks) cover development builds. | Check the wide PTY ranges on an otherwise idle Mac. |
| Q11. Terminal content and input | [Detached content](../macos/Tests/AkittyKitTests/WorkspaceContentTests.swift) and the [compatibility matrix](COMPATIBILITY.md) cover Unicode, synchronized output, offscreen software and Metal image replacement across tabs, and input regressions. [Live editors](#measuring-waits-and-checking-fresh-resize-signals) cover file writes and resize signals. | Exercise real input methods and third-party programs interactively. |
| Q12. Local decisions | [Approval tests](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) cover concurrent decisions, cancellation, expiry, detach and uncertain delivery. The [private host](SIRI.md#test-app-intents-in-a-private-app) checks refusal when a signing identity cannot be verified. | Confirm the target, one-shot decision and receipt in the Developer ID signed app. Keep SSH preview assessment separate. |
| Q13. Wake and helper loss | [Delayed screens](../macos/Tests/AkittyKitTests/WorkspaceDelayTests.swift), [two groups of panes](../macos/Tests/AkittyKitTests/WorkspaceWakeTests.swift) and [four shell identities](../macos/Tests/AkittyKitTests/SleepWakeTests.swift) use simulated wake. [Reconnection](../macos/Tests/AkittyKitTests/WorkspaceApprovalTests.swift) checks replacement and removal. | Run the [physical sleep and wake checks](../CONTRIBUTING.md#check-system-sleep-and-wake) with local and SSH workspaces. |
| Q14. Accessibility | [System accessibility audit](../macos/Tests/AkittyKitTests/WorkspaceAccessibilityTests.swift) and keyboard tests exercise review controls and workspace selection. | Have a person complete the [VoiceOver and keyboard walkthrough](ACCESSIBILITY.md#workspace-walkthrough) and record the outcome. |

[Remote Bash permission review](USER_GUIDE.md#review-a-remote-bash-permission-request)
remains an opt-in preview pending separate host and security review.
[Web distribution](../packages/akitty-web/README.md#build-a-standalone-browser-module)
has its own compatibility and publication decisions. The Web host owns
the PTY and authorization. Public distribution requires approval.

## Repeat checks for the persistent workspace build

The first runs below started on 18 December. The Mac helper at `bc36199`
and the Linux helper at `0ae4889` both include stable workspace identities.
They predate the parallel shutdown change in `63cbfcd`. The packaging,
host and SSH checks below identify the later builds separately.

| Test | Load | Observed result |
| --- | --- | --- |
| [Mac shell cycles](qualification/workspace-macos-cycles-bc36199.json) | 8 workspaces × 4 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 25,600 output checks and 6,400 reattachments in 243.185 s |
| [Mac packaged helper](qualification/workspace-macos-cycles-e74733e.json) | 8 workspaces × 4 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 25,600 output checks and 6,400 reattachments in 236.009 s |
| [Mac Vim 9.1](qualification/workspace-macos-vim-bc36199.json) | Vim and a shell in one tab | 1,000 reattachments, 1,000 file checks, 2,000 grid checks and 1,000 resize signals |
| [Linux editors and tmux](qualification/workspace-linux-editors-0ae4889.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell across two tabs | 1,000 reattachments, 2,000 file checks, 4,000 grid checks and 2,000 resize signals |

Both Mac helpers returned to five descriptors and two daemon threads
at each of 100 cycle boundaries. For the earlier helper, resident
memory rose from 5,904 KiB before starting to 35,568 KiB after
cycle 10 and 42,496 KiB after cycle 100. The highest sampled value was
44,144 KiB. The packaged helper at `e74733e` started at 5,920 KiB,
reached 39,008 KiB after cycle 10, peaked at 45,872 KiB and ended at
43,696 KiB. It retained memory after the shells ended. These short runs
cannot rule out slower growth.

| SSH test | Observed result |
| --- | --- |
| [OpenSSH loopback](qualification/workspace-linux-ssh-0ae4889.json) | 100 reconnects, 404 output checks, 4 original shells, 2 tabs and 2 previous receipts |
| [Offline Claude Code and Codex](qualification/workspace-linux-clients-0ae4889.json) | 100 rounds of 4 concurrent CLI turns, 196 approved writes, 196 denials and 8 cancellations after 2 disconnects |
| [Mac AppKit to Linux clients](qualification/app-intents-ssh-5cc46ac.json) | All seven turns passed, including both decisions for each client, reclaim, detach and reattachment with review off. |
| [Mac AppKit with tab status](qualification/app-intents-ssh-6bd4a64.json) | The same seven turns passed at `6bd4a64` in 30.187 s of XCTest time. |
| [Mac AppKit after reconnect changes](qualification/app-intents-ssh-19f1522.json) | All seven turns passed at `19f1522` in 32.117 s of XCTest time. |
| [Mac AppKit after label storage changes](qualification/app-intents-ssh-b04a815.json) | All seven turns passed at `b04a815` in 32.289 s of XCTest time. |
| [Mac AppKit with the updated relay](qualification/app-intents-ssh-ed62246.json) | All seven turns passed at `ed62246` in 32.586 s of XCTest time. |
| [Mac AppKit alongside the repeated project tests](qualification/app-intents-ssh-13e24d2.json) | All seven turns passed at `13e24d2` in 32.401 s of XCTest time. |
| [Mac AppKit after PTY startup changes](qualification/app-intents-ssh-8acf561.json) | All seven turns passed at `8acf561` in 31.334 s of XCTest time. |
| [Mac AppKit after display changes](qualification/app-intents-ssh-25ee3b2.json) | All seven turns passed at `25ee3b2` in 31.780 s of XCTest time. |
| [Mac AppKit after relay cleanup](qualification/app-intents-ssh-f8ffd84.json) | All seven turns passed at `f8ffd84` in 31.379 s of XCTest time. |
| [Mac AppKit after status overlay changes](qualification/app-intents-ssh-52ec221.json) | All seven turns passed at `52ec221` in 31.445 s of XCTest time. |
| [Mac AppKit from the 2.8.0 source](qualification/app-intents-ssh-3483855.json) | All seven turns passed at `3483855` in 31.452 s of XCTest time. |

The Mac-to-Linux fixture passed at `0682e82` using synthetic hooks
and at `5cc46ac` with the pinned Claude Code 2.1.346 and Codex 0.177.4
executables. Linux checked the effects independently. All SSH runs
used a disposable configuration and no external model service.
These results leave remote review in preview. Agent behavior on
other hosts and networks and independent review remain open.

### Five panes with three coding clients

The [five-pane project run](qualification/appkit-project-6bd4a64.json)
at `6bd4a64` took 19.793 s of XCTest time. A local workspace used
three tabs with two, two and one panes. Three Mac PTYs ran the pinned
Linux ARM64 builds of AX Code 7.31.10, Claude Code 2.1.346 and Codex
0.177.4 through Docker. The other two Mac shells checked a remount
report and controlled the timing of replies.

All three clients had to reach a local test server before it could
answer. The fixture released the first round with the window open and
the second while detached. It held the third round until the new window
showed each pane's earlier responses. All nine expected replies arrived
once each. The five original shell PIDs, pane order, workspace identity
and focus on pane 4 matched after reattachment. Ending the workspace
left the helper's list empty.

At `19f1522`, the fixture also compared each shell's system PID, parent
daemon and start time across the interruption. The [normal window
close](qualification/appkit-project-19f1522.json) took 19.530 s of XCTest time.
The [abrupt host exit](qualification/appkit-project-interrupt-19f1522.json)
took 19.560 s of XCTest time. Both runs verified all nine replies.
Use `scripts/test-workspace-project.sh --interrupt` for the second case.
The first AppKit process sends itself SIGKILL only after the parent
observes the original attachment and checks all five shell identities.

At `b04a815`, the fixture assigned a temporary label to pane 3 and
saved the label on pane 4 in an isolated directory. The [window
close](qualification/appkit-project-b04a815.json) retained both labels in
19.257 s of XCTest time. After the [abrupt host exit](qualification/appkit-project-interrupt-b04a815.json),
the new host recovered only the saved label in 20.644 s of XCTest time.
Both runs verified the same three clients and five original shells.

After the frame I/O changes, `ed62246` passed both the
[window close](qualification/appkit-project-ed62246.json) in
19.756 s of XCTest time and the [abrupt exit](qualification/appkit-project-interrupt-ed62246.json)
in 20.532 s of XCTest time. Each run verified nine replies, the five
original shells and the expected label retention.

With each recipe running as one foreground job, `13e24d2` completed
the default three turns in both modes. The [window close](qualification/appkit-project-13e24d2.json)
took 19.420 s of XCTest time and the [abrupt exit](qualification/appkit-project-interrupt-13e24d2.json)
took 20.620 s of XCTest time. Each run checked nine client receipts
and every nonempty line between the shell's start and end markers.
The single job reduced the number of launches per pane. A separate
PTY test [still reproduced intermittent warnings](#repeated-window-closes-with-three-coding-clients)
from interactive macOS `sh` without AkiTTY.

After the PTY startup and display changes, both exit paths preserved
the five original shells, all nine client replies and their ordering.

| Build | Window close | Abrupt exit |
| --- | ---: | ---: |
| `8acf561` | [19.391 s of XCTest time](qualification/appkit-project-8acf561.json) | [19.743 s of XCTest time](qualification/appkit-project-interrupt-8acf561.json) |
| `25ee3b2` | [21.704 s of XCTest time](qualification/appkit-project-25ee3b2.json) | [20.128 s of XCTest time](qualification/appkit-project-interrupt-25ee3b2.json) |

For longer runs, append `--cycles COUNT DETACHED_SECONDS`. Each
interruption holds three pending replies until the window detaches.
The requested delay starts after the clients receive those replies.
The next three prompts must reach the fixture before the host
reattaches. Each host checks the complete pane history up to that
point. A timeout, missing receipt, short pause or extra line fails the
run. The Mac samples the detached state periodically. It cannot
exclude a brief attachment between observations.

The container had no external network and the test used no provider
account. Each client invocation received a new text prompt. This
exercise covers shell continuity and response routing. It does not
qualify conversation resume, tool permissions or a live model.
Run `scripts/test-workspace-project.sh` with the
[fixture prerequisites](../CONTRIBUTING.md#optional-qualification-runs).

### Repeated window closes with three coding clients

Each row covers a separate local project. Window close keeps the test
host running. Host exit kills the disposable AppKit host and launches a
new one for each attachment. Both modes require the same five shells
throughout the run. The shared group runs and later builds use the
revised test recipe described below. Total detached time sums the
recorded intervals, each rounded down to whole milliseconds.

| Run | Build | Pauses × seconds | XCTest s | Total detached s | Turns | Receipts |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| [Earlier host exit](qualification/appkit-project-interrupt-100-913df25.json) | `913df25` | 100 × 1 | 1,499.141 | 780.634 | 201 | 603 |
| [Window close](qualification/appkit-project-detach-repeat-100-8f40f57.json) | `8f40f57` | 100 × 1 | 1,471.090 | 785.088 | 201 | 603 |
| [Host exit](qualification/appkit-project-interrupt-100-8f40f57.json) | `8f40f57` | 100 × 1 | 1,500.548 | 784.527 | 201 | 603 |
| [Shared group window close](qualification/appkit-project-detach-100-dfcc3cc.json) | `dfcc3cc` | 100 × 1 | 1,466.936 | 781.891 | 201 | 603 |
| [Shared group host exit](qualification/appkit-project-interrupt-100-dfcc3cc.json) | `dfcc3cc` | 100 × 1 | 1,497.247 | 781.542 | 201 | 603 |
| [Window close after cleanup](qualification/appkit-project-detach-100-f8ffd84.json) | `f8ffd84` | 100 × 1 | 1,469.169 | 783.492 | 201 | 603 |
| [Host exit after cleanup](qualification/appkit-project-interrupt-100-f8ffd84.json) | `f8ffd84` | 100 × 1 | 1,501.311 | 783.448 | 201 | 603 |
| [Two-hour pauses](qualification/appkit-project-detach-24h-13e24d2.json) | `13e24d2` | 12 × 7,200 | 86,561.032 | 86,482.940 | 25 | 75 |
| [100 long pauses](qualification/appkit-project-interrupt-48h-13e24d2.json) | `13e24d2` | 100 × 1,728 | 174,221.312 | 173,493.933 | 201 | 603 |

The Mac measures each interval from verified detach through the next
set of pending requests. Each Linux client measures its own gap from
the previous receipt to the next prompt, including startup time. These
clocks cover different parts of the cycle. Each client column gives the
shortest observed gap in milliseconds.

| Run | Shortest detach ms | Longest detach ms | AX Code ms | Claude Code ms | Codex ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Earlier host exit | 7,614 | 8,116 | 5,096 | 6,214 | 1,243 |
| Window close | 7,586 | 8,609 | 5,149 | 6,213 | 1,194 |
| Host exit | 7,621 | 8,407 | 5,152 | 6,247 | 1,242 |
| Shared group window close | 7,630 | 8,392 | 5,089 | 6,253 | 1,241 |
| Shared group host exit | 7,625 | 8,197 | 5,057 | 6,233 | 1,240 |
| Window close after cleanup | 7,613 | 8,660 | 5,109 | 6,236 | 1,239 |
| Host exit after cleanup | 7,575 | 9,260 | 5,077 | 6,229 | 1,237 |
| Two-hour pauses | 7,206,652 | 7,207,102 | 7,204,107 | 7,205,316 | 7,200,193 |
| 100 long pauses | 1,734,592 | 1,737,085 | 1,732,193 | 1,733,286 | 1,728,247 |

At `13e24d2` the day-long project kept all five shells through 12 window
closes with two-hour pauses. A second project kept its five shells while
the test sent SIGKILL to 100 successive AppKit hosts. Its detached
intervals totaled 173,493.933 seconds, just over 48 hours. The daemon
remained running. Both projects used the earlier shell recipe.

Each turn launched fresh AX Code, Claude Code and Codex processes against
an offline fixture. The 75 and 603 receipts respectively verify the
responses in the original panes. This test does not measure how long an
individual agent stays alive.

Two window close attempts stopped before completing their 100 cycles.

- At `913df25` the test completed 79 reattachments and stalled before
  releasing turn 160. A sample of that host showed 80 animation workers
  blocked throughout all 313 sampling ticks. `8f40f57` disables the close
  animation only for fully occluded terminal windows.
- At `8f40f57` the first attempt rejected two extra lines in pane 2 on
  turn 1. The failure recorded a length of 53 bytes for the first
  mismatch. Its contents and cause are unknown. The repeat above passed.

Separate trials in a private macOS `sh` PTY outside AkiTTY recorded
19 process group warnings in 6,000 foreground jobs with the old recipe.
The test at `dfcc3cc` turns off job control during the recipe and restores
the prior setting on return. Its 6,000 jobs produced no warnings. The
observed warnings were 59 bytes long. Injecting an extra line still
failed the transcript comparison. The change affects only the test shell.

### Fully covered windows

In each of [seven debug runs](qualification/appkit-window-lifetimes-f8ffd84.json)
the host opened and closed the same five-pane project 1,000 times. The
desktop was already locked. Every window had to be fully occluded when
closed. Each round checked workspace identity, focus, pane order and
a fresh response with the original PID from each shell. A final
attachment ended the workspace and checked that the list was empty.
See the [probe and instructions](../benchmarks/README.md#closing-fully-covered-windows)
for the runtime checks. The per-round files follow the pattern
[`occluded-<build>-<run>.tsv`](qualification/occluded-96571df-normal.tsv).
The offline checker recomputes the measurements in this table. It cannot
reconstruct screen contents or shell identities from numerical samples.

RSS and thread counts were sampled at least 100 ms after observing
detach. Early and late RSS are the median resident KiB of the test
host at rounds 101–200 and 901–1,000. The checks flag a thread peak
of 80 or more, median growth over two threads or RSS growth over 10%.
Each pane accumulated 1,000 prompts and replies. Delay measures the
time from requesting close to observing detach. P95 uses nearest rank.

| Build and run | XCTest s | Peak threads | Early KiB | Late KiB | RSS change | P95 ms | Max ms | Flag |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 8f40f57-strict | 235.122 | 22 | 99,224 | 108,096 | +8.941% | 8.107 | 60.815 | None |
| 8f40f57-normal | 232.286 | 82 | 97,104 | 106,240 | +9.408% | 7.652 | 61.346 | Peak |
| 8f40f57-trace-a | 233.677 | 82 | 97,736 | 106,352 | +8.816% | 8.192 | 33.166 | Peak |
| 8f40f57-trace-b | 234.107 | 21 | 97,568 | 106,960 | +9.626% | 8.103 | 28.419 | None |
| 96571df-normal | 233.520 | 21 | 96,096 | 97,664 | +1.632% | 7.852 | 25.683 | None |
| 96571df-strict | 235.059 | 21 | 96,416 | 98,224 | +1.875% | 7.901 | 86.097 | None |
| f8ffd84-normal | 239.307 | 21 | 95,584 | 95,200 | -0.402% | 10.719 | 57.094 | None |

The normal run at `f8ffd84` repeated the documented procedure from a clean
checkout. Strict runs constrained the cooperative executor. The two trace runs
repeated the normal configuration with additional stack sampling.
During the peak in trace A the one-second sample observed 490 distinct
workspace power queues. Those counts span the entire sample. No worker
spent every tick in the blocking animation seen in the earlier stall.

Separate five-pane trials paused after rounds 1, 20, 100 and 200 to
count objects in the host. Each held one closed window and five views
in scope. The original and single-observer trials ran in both orders.
The table uses the second pair for which all three counts were available.

| Production code or draft | Wake notification objects | Process objects | File handle objects |
| --- | --- | --- | --- |
| `dfcc3cc` | 1, 20, 100, 200 | 3, 38, 198, 398 | 3, 38, 198, 398 |
| Single observer draft | 1, 1, 1, 1 | 3, 36, 196, 396 | 3, 36, 196, 396 |
| `96571df` | 1, 1, 1, 1 | 2, 2, 2, 2 | 2, 2, 2, 2 |

The final trial shared a single wake observer and installed a termination
handler before launching each background relay. It held 17 descriptors
and one child at each checkpoint. In a standalone control all 80 children
had exited by three seconds. Without a handler, weak references to all
80 background process objects and their file handles still resolved.
With the handler none resolved. These observations concern the test
host. The [longer memory trials](#host-memory-after-detaching) exercise
different workloads in optimized builds.

### Repeated AppKit interruptions

At `e74733e`, the [optimized private host](qualification/appkit-recovery-100.json)
mounted 32 original shells across eight workspaces with two tabs each.
The driver terminated its own host process with SIGKILL 100 times. A
final host exited normally. The 3,232 pane checks required the same
workspace and shell identities, selected tab, focused pane in each tab,
saved proportions and actual divider positions. Each pane showed a new
marker from the detached period and another one after attachment.

The run took 115.257 s. The 101 host lifetimes ranged from 0.843 s to
1.517 s, with a median of 0.957 s. They include verification and exit.
They do not measure time to a visible window. Ending each four-pane
workspace took 29–40 ms without cleanup warnings. The daemon started and
finished with six descriptors. Thread count changed from one to two.

A [second run](qualification/appkit-recovery-100-19f1522.json) at `19f1522`
also verified all 3,232 mounts of the 32 original shells. It took
176.226 s, with host lifetimes from 1.427 s to 2.161 s and a median
of 1.545 s. Ending each workspace took 26–34 ms. Both descriptor
counts were six. Other qualification jobs ran concurrently, so these
two runs cannot establish a change in latency.

Both debug and optimized [App Intents checks](SIRI.md#test-app-intents-in-a-private-app)
passed all 14 actions in process at this revision. A separate optimized
upgrade check reattached the original single shell and detached output
from the published 2.7.3 helper. All checks used isolated fixtures. They
leave the installed application, system Siri and the updater untested.

At `ed62246`, [100 more interruptions](qualification/appkit-recovery-100-ed62246.json)
preserved all 32 original shells through 3,232 pane mounts in 162.670 s.
The 101 host lifetimes ranged from 1.295 s to 1.947 s with a median of
1.412 s. Workspace shutdown took 28–36 ms. The daemon returned to six
descriptors and two threads. This run used the locally packaged release
helper. Separate checks passed all 14 in-process actions, attached to
the released 2.7.3 helper and preserved three shells and read-only
summaries across a [development upgrade](SIRI.md#test-app-intents-in-a-private-app).

The [repeat at `e034fb3`](qualification/appkit-recovery-100-e034fb3.json)
used the same packaged helper. All 32 original shells survived another
100 interruptions in 167.221 s. The 101 host lifetimes ranged from
1.368 s to 2.078 s with a median of 1.461 s. Shutdown took 24–27 ms.
Separate debug and optimized checks each exercised all 14 actions.
Both private hosts refused to create a reviewed one- or five-shell
workspace without a verified signing identity. The original ordinary
shell remained usable. The optimized upgrade test also recovered a
running v2.7.3 shell and its detached output.

Seven more optimized builds each recovered all 32 original shells
across 100 abrupt exits. Each report contains 101 host lifetimes,
3,232 verified mounts and eight final workspace shutdown times.

| Build | Duration | Shortest host | Median host | Longest host | Shutdown per workspace |
| --- | ---: | ---: | ---: | ---: | ---: |
| [10e7a69](qualification/appkit-recovery-100-10e7a69.json) | 165.323 s | 1.363 s | 1.446 s | 2.046 s | 27–29 ms |
| [8acf561](qualification/appkit-recovery-100-8acf561.json) | 169.905 s | 1.212 s | 1.473 s | 2.599 s | 24–28 ms |
| [25ee3b2](qualification/appkit-recovery-100-25ee3b2.json) | 164.080 s | 1.264 s | 1.420 s | 2.727 s | 24–31 ms |
| [8f40f57](qualification/appkit-recovery-100-8f40f57.json) | 159.332 s | 1.196 s | 1.378 s | 1.919 s | 27–35 ms |
| [f8ffd84](qualification/appkit-recovery-100-f8ffd84.json) | 155.287 s | 1.184 s | 1.346 s | 1.837 s | 25–30 ms |
| [52ec221](qualification/appkit-recovery-100-52ec221.json) | 167.911 s | 1.349 s | 1.476 s | 2.065 s | 24–25 ms |
| [2b453d0](qualification/appkit-recovery-100-2b453d0.json) | 159.041 s | 1.175 s | 1.403 s | 1.989 s | 26–37 ms |
| [3483855](qualification/appkit-recovery-100-3483855.json) | 163.922 s | 1.268 s | 1.421 s | 1.977 s | 28–187 ms |

The debug and optimized fixtures passed all 14 actions at `f8ffd84`,
`52ec221`, `2b453d0` and `3483855`. Each build passed two upgrade checks.
One upgrade check reused the v2.7.3 shell and its detached output.
A separate [development upgrade](SIRI.md#test-app-intents-in-a-private-app)
kept the same daemon, socket, three original shells and read-only summaries.
The new host rejected expired references and required fresh approval.
These private host checks leave the installed app untouched.

### Signed 2.8.0 installation and upgrade

On 21 December, the [2.8.0 GitHub release](https://github.com/defai-digital/akitty/releases/tag/v2.8.0),
the website download and the update gateway served the same 7,788,665-byte
ZIP. Its [manifest](https://download.automatosx.com/akitty/releases/download/v2.8.0/release.json)
identifies build 20800 from `34838557f34ac328f2122fc82279c28466d83a5a`
with archive SHA-256 `5d7ed03ec4597af6086ada13d75731706ccc4da434b2921618d213412cc3b8d3`.
The extracted bundle passed Developer ID, Gatekeeper, stapled ticket and
App Intents checks. A fresh install in a private home and a Sparkle upgrade
of a private 2.7.3 copy matched all 182 bundle entries, including file
contents, executable bits and link targets. Sparkle reported 2.8.0 as current.

A [second Sparkle upgrade](qualification/sparkle-workspace-273-280.json)
kept a 2.7.3 daemon and one shell running under a temporary home.
A test host drove the public feed and left relaunch disabled. The old helper
served a detached workspace as Sparkle replaced the app. The new relay
connected to the same socket and found the same shell PID. It read one
marker from before detach and two written while detached, one on each side
of the update. The shell answered fresh input. Ending the workspace left
an empty registry and no child processes. This run used a terminal-only
workspace. The [approval checks](COMPATIBILITY.md) used separate fixtures.

The [signed helper trials](#reattachment-and-resource-recovery) used
`Contents/MacOS/akitty-workspace` from the public ZIP. To repeat each
workload, set `app` to an extracted copy of `Akitty.app` and run these
commands from the 2.8.0 source checkout.

```sh
helper="$app/Contents/MacOS/akitty-workspace"
python3 scripts/workspace-soak.py --helper "$helper" --workspaces 8 --panes 4 --seconds 300 --interval 0.5 --reattach-every 3 --verify-overlap
python3 scripts/workspace-soak.py --helper "$helper" --workspaces 32 --panes 1 --seconds 60 --interval 1 --reattach-every 1 --verify-overlap
python3 scripts/workspace-soak.py --helper "$helper" --workspaces 4 --panes 8 --cycles 100 --seconds 2 --interval 0.5 --reattach-every 3
python3 scripts/workspace-soak.py --helper "$helper" --workspaces 4 --panes 8 --seconds 39600 --interval 6 --reattach-every 10 --verify-overlap
```

Each continuous run exceeded 1,000 workspace reattachments. The 11-hour
workload also ran in a Linux container with the helper built from the
same tag. On each system the 32 original shells overlapped for at least
39,600 seconds. Both daemons settled at five descriptors and two threads
with no children. These measurements cover the helpers only.

In the third run, each of 100 cycles ended with five descriptors and two threads.
The daemon's settled RSS rose from 18,192 KiB after cycle 1 to 30,064 KiB
after cycle 10 and 40,160 KiB after cycle 100. The [longer shutdown
study](PERFORMANCE.md#repeating-2000-shutdowns-with-one-counter-reader)
examines memory retention under a different workload.

### Signed 2.8.1 installation and upgrade

On 22 December the [2.8.1 GitHub release](https://github.com/defai-digital/akitty/releases/tag/v2.8.1),
website and gateway served the same 7,832,318-byte ZIP. The
[manifest](https://download.automatosx.com/akitty/releases/download/v2.8.1/release.json)
identifies build 20801 from `4fc8774d00f807017762231238f531644e17298a`.
The ZIP SHA-256 was `769f4ec49d4d70a159fa7a188cbee759918aebbe7e5448c7b6b3f5f6db1348c6`.
The extracted app passed signature, stapled ticket and Gatekeeper checks.
A fresh install and an upgrade from 2.8.0 in private homes matched all 182
bundle entries. Sparkle reported that 2.8.1 was current.

In a [separate upgrade](qualification/sparkle-workspace-280-281.json),
a test host drove Sparkle with relaunch disabled. Five shells stayed
on the original 2.8.0 daemon while the app was replaced. The new relay
reconnected to the same socket and workspace. All three tabs kept their
splits and selection. Each shell retained its PID, returned the three
markers from before and during detach, and answered fresh input after
reattachment. All 20 markers matched. Explicitly ending the workspace
left no children and an empty registry. This test used ordinary shells
and did not exercise approval requests across an update.

The [first three workloads above](#signed-280-installation-and-upgrade)
also ran with the 2.8.1 helper, SHA-256
`bcf6143d7a9e4e330ef74d10bf8a94ef6c8793befe75dcbfcf69a9dd60355fdc`.
Both continuous runs exceeded 1,000 reattachments. In the 100-cycle run,
settled RSS reached 18,112 KiB after cycle 1, 21,504 KiB after cycle 10
and 26,960 KiB after cycle 100. A [separate 500-cycle test](PERFORMANCE.md#signed-281-shutdowns)
flagged RSS growth and two cycles that missed the planned batch count.

### Repeated detach in one AppKit process

At `c708fca`, [1,000 rounds in one optimized host](qualification/appkit-remount-1000.json)
covered 32,000 pane mounts using the same 32 shells in eight workspaces.
The run took 1,154.693 s. Every round checked focus, selection, geometry,
live updates, the daemon listing and the release of all native windows,
controllers and terminal views. The host counted 116,490 notifications
and 142,880 snapshot replies, with no snapshot failures, queue rejections
or transitions to polling. Windows were hidden. There was no timed hold
for measuring steady-state CPU.

The [resource check](../scripts/check-remount.py) compares detached
medians from rounds 101–200 and 901–1,000. Peaks include warm-up.

| Process | Resident KiB | Change | Peak KiB | Descriptors | Threads |
| --- | --- | --- | --- | --- | --- |
| AppKit host | 144848 → 152112 | +5.015% | 152368 | 8 → 8 | 43 → 42.5 |
| Workspace helper | 25520 → 25616 | +0.376% | 25632 | 295 → 295 | 67 → 67 |

The 32 PTYs were still live at each detached sample. After ending the
workspaces the helper returned to six descriptors and two threads.
This was a rapid cycling check. It does not establish memory behavior
over several days or with a visible renderer.

### Moving live panes between tabs

Each optimized run at `4a1a745` made 32,000 pane mounts in 1,000
rounds with the same 32 shells per run, eight workspaces and no timed
hold. Odd rounds in the moving case transferred the selected pane
to a new tab and then to its right neighbor. Even rounds returned
it to the original tab. The host checked view identity and focus,
received fresh PID-marked output on every pane and verified the
resulting layout at the next attachment. Both runs used helper SHA-256
`ec1d9f6b2b636fad8a3e3160d05fbb6ecdb895cf84dc7b518d870bb0198f4684`.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Fixed](qualification/appkit-remount-fixed.json) | 0 | 1,731.537 s | 133,300 | 187,600 |
| [Moving](qualification/appkit-remount-moving.json) | 12,000 | 2,374.509 s | 220,047 | 313,465 |

The same detached median windows and full-run peaks apply. Both helpers
returned to six descriptors and two threads after shutdown. The two runs
overlapped and performed different work. Their durations cannot isolate
the cost of a pane move.

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads |
| --- | --- | --- | --- | --- | --- |
| Fixed host | 140048 → 146592 | +4.673% | 146880 | 8 → 8 | 42 → 40 |
| Fixed helper | 24576 → 24608 | +0.130% | 24608 | 294 → 294 | 66 → 66 |
| Moving host | 160688 → 167328 | +4.132% | 167872 | 8 → 8 | 62 → 61 |
| Moving helper | 25968 → 26272 | +1.171% | 26272 | 294 → 294 | 66 → 66 |

Three earlier debug runs from a modified `97a04be` each made
3,200 pane mounts. All three exceeded the helper resident memory budget when
comparing rounds 11–20 and 91–100. The checker still flags these runs
for inspection. The fixed layout crossed the threshold too. The data
cannot attribute growth to moving panes. Changes to build configuration,
host checks, layout and test length prevent treating the longer optimized
runs as proof of a fix for the debug result. The debug helper SHA-256 was
`80f97a0f4d69ab5e9eb765e12cbd439715545247c8c9d5b1c2da8e3fd6b2ce99`.

| Debug workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Initial moves](qualification/appkit-remount-debug-early.json) | 1,200 | 161.589 s | 15,287 | 17,545 |
| [Fixed](qualification/appkit-remount-debug-fixed.json) | 0 | 148.603 s | 14,300 | 16,126 |
| [Revised moves](qualification/appkit-remount-debug-moving.json) | 1,200 | 213.543 s | 23,270 | 28,814 |

| Debug workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads |
| --- | --- | --- | --- | --- | --- |
| Initial host | 149424 → 155008 | +3.737% | 156816 | 8 → 8 | 43.5 → 44 |
| Initial helper | 25080 → 27840 | +11.005% | 27840 | 294 → 294 | 66 → 66 |
| Fixed host | 143584 → 147352 | +2.624% | 147696 | 8 → 8 | 44 → 41 |
| Fixed helper | 24224 → 27760 | +14.597% | 27760 | 294 → 294 | 66 → 66 |
| Revised host | 160296 → 167584 | +4.547% | 169184 | 8 → 8 | 60 → 58 |
| Revised helper | 25928 → 28696 | +10.676% | 28704 | 294 → 294 | 66 → 66 |

### Fixed and moving panes across two build configurations

Four sequential runs from the same clean revision (`10647a8`) each
completed 1,000 rounds, 32,000 pane mounts and the same original
32 shell identity checks per round. Both builds used eight groups of
four panes, with no hold. Every detached sample followed release of
the native views. Each helper returned to six descriptors and two
threads after the workspaces ended. The helper SHA-256 values were
`8f4b4dd94a099b1ef41b6b3fa48414d61afc9fbbbc508ecea712a83d5e12544a`
for release and
`3837209953415d9b8617e87d4803981fd7fdb219dac756c3b8fcfa56f284732f`
for debug.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Release fixed](qualification/appkit-remount-match-release-fixed.json) | 0 | 1,666.220 s | 133,500 | 181,687 |
| [Release moving](qualification/appkit-remount-match-release-moving.json) | 12,000 | 2,263.430 s | 219,342 | 303,551 |
| [Debug fixed](qualification/appkit-remount-match-debug-fixed.json) | 0 | 1,636.710 s | 130,550 | 177,675 |
| [Debug moving](qualification/appkit-remount-match-debug-moving.json) | 12,000 | 2,329.778 s | 217,423 | 308,892 |

Comparing rounds 101–200 with 901–1,000, host RSS increased by
2.373–5.176% and helper RSS by 0.173–1.549%. Descriptor medians
were unchanged. These are per-run observations. Concurrent background
tests and run order limit comparisons between builds.

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads |
| --- | --- | --- | --- | --- | --- |
| Release fixed host | 141720 → 149056 | +5.176% | 149120 | 8 → 8 | 42 → 40 |
| Release fixed helper | 25648 → 25760 | +0.437% | 25760 | 294 → 294 | 66 → 66 |
| Release moving host | 159792 → 163584 | +2.373% | 164272 | 8 → 8 | 62 → 63 |
| Release moving helper | 25888 → 26192 | +1.174% | 26224 | 294 → 294 | 66 → 66 |
| Debug fixed host | 149528 → 154584 | +3.381% | 154912 | 8 → 8 | 42 → 40 |
| Debug fixed helper | 27776 → 27824 | +0.173% | 27840 | 294 → 294 | 66 → 66 |
| Debug moving host | 168784 → 176976 | +4.854% | 177696 | 8 → 8 | 61 → 60 |
| Debug moving helper | 28928 → 29376 | +1.549% | 29376 | 294 → 294 | 66 → 66 |

The first hundred rounds tell a different story. Helper RSS increased
by more than 10% in **all four** runs over the same early windows as
the original debug finding. The later windows show much smaller changes.
This pattern occurs in both configurations and with no moves. The
measurements do not identify an allocation site or establish how
resident memory changes across multiple days.

| Workload | Helper KiB, rounds 11–20 → 91–100 | Early change | 451–500 | 901–1,000 |
| --- | ---: | ---: | ---: | ---: |
| Release fixed | 22112 → 25648 | +15.991% | 25712 | 25760 |
| Release moving | 23208 → 25776 | +11.065% | 26208 | 26192 |
| Debug fixed | 24272 → 27776 | +14.436% | 27792 | 27824 |
| Debug moving | 25888 → 28672 | +10.754% | 29328 | 29376 |

### Two workspaces with eight active panes

At `ed62246`, the release build ran `--check-release --check-starters
1000 2 2` with a three-pane workspace and a five-pane workspace. For
each of 1,000 rounds the AppKit host restored both layouts, kept them
attached for two seconds of output and released both windows. All
8,000 pane mounts matched the eight original shells. This test uses
offscreen windows and synthetic output. It cannot measure the feel of
typing, scrolling or switching focus in a visible project.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Two projects](qualification/appkit-remount-project-pair.json) | 0 | 3,497.758 s | 107,123 | 112,742 |

The table compares post-detach medians in rounds 101–200 and 901–1,000.
Active CPU measures the attached intervals between ready and mounted
samples, with one logical core at 100%. After ending both workspaces
the daemon returned to six descriptors and two threads.

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads | Active CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Two projects host | 98280 → 106976 | +8.848% | 107200 | 8 → 8 | 17 → 17 | 2.525% |
| Two projects helper | 12592 → 12672 | +0.635% | 12672 | 78 → 78 | 18 → 18 | 0.464% |

### Restoring splits across display scales

At `8acf561`, the starter and stacked layout tests stopped in rounds
48 and 43. Both reported a layout or focus mismatch. Two instrumented
repeats separated these checks. Focus was correct but the restored
divider ratios had changed slightly by rounds 219 and 47. For example,
the left fraction of a 7:13 split went from 0.35 to 0.350350.
A separate debug trace with 16 PTYs finished 400 rounds with a host
RSS warning (+18.388%). That run used extra frame logging.

At `25ee3b2`, moving an invisible window between 1× and 2× displays
100 times preserved the 7:13 and 1:3 splits and keyboard focus. The
same proportions survived reattachment. The [automated tests](../macos/Tests/AkittyKitTests/WorkspaceBackingTests.swift)
exercise changes to both axes without requiring two displays.

Two runs with the same optimized app exercised offscreen attachment
on that Mac. Neither run required moving the windows between displays.
Each ran for 1,000 rounds. The three- and five-pane
starters kept eight original shells across 8,000 pane mounts, with two
seconds of attached output per round. The stacked layout restored
32,000 pane mounts in eight workspaces with 32 original PTYs and
checked every pane frame. After each run the daemon returned to six
descriptors and two threads.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Display starters](qualification/appkit-remount-launch-starters.json) | 0 | 3,487.337 s | 106,674 | 112,452 |
| [Display stacks](qualification/appkit-remount-launch-stacks.json) | 0 | 2,023.398 s | 171,877 | 230,800 |

Post-detach medians compare rounds 101–200 and 901–1,000. The stacked
run had no hold interval for active CPU measurement. The shorter
comparison of helper RSS in rounds 11–20 and 91–100 showed a 13.308%
increase, from 22,904 to 25,952 KiB.

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads | Active CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Display starters host | 108000 → 113536 | +5.126% | 113648 | 8 → 8 | 17 → 17 | 2.310% |
| Display starters helper | 12608 → 12752 | +1.142% | 12752 | 78 → 78 | 18 → 18 | 0.400% |
| Display stacks host | 158224 → 171920 | +8.656% | 172592 | 8 → 8 | 43.5 → 43 | — |
| Display stacks helper | 26016 → 26304 | +1.107% | 26320 | 294 → 294 | 66 → 66 | — |

To repeat with a clean release build at `25ee3b2`, use a fresh daemon
for each run. The scripts start and stop their own helpers.

```sh
scripts/test-app-intents.sh --check-release --check-starters 1000 2 2 > build/starter-layouts.json
scripts/test-app-intents.sh --check-release --check-stacks 1000 8 0 > build/stacked-layouts.json
python3 scripts/check-remount.py build/starter-layouts.json
python3 scripts/check-remount.py build/stacked-layouts.json
```

### Longer AppKit attachments

Each release run used one private AppKit process. Each PTY ran a
Python counter in place of the interactive shell. The host restored
offscreen windows, checked new output from the same processes and
released every view on detach. The duration includes the time spent
restoring and releasing the windows. The [commands and layout checks](../CONTRIBUTING.md#optional-qualification-runs)
describe what the host observed.

At `c708fca`, the host kept eight PTYs in two workspaces with four
panes each. The 1,200 rounds included 57 seconds of attached output
per round, totaling 19 hours of holds and 9,600 pane mounts. Its
medians cover rounds 121–240 and 1,081–1,200.

At `28feaf0`, each of eight workspaces kept four panes in two tabs.
Each of 1,000 rounds included 64 seconds of attached output. An earlier
attempt at `d5a0418` stopped with a broken pipe on the test driver's
listing connection after the helper's idle limit. The driver now opens
a fresh connection for each listing. The repeat verified 32,000 pane mounts
with the original PTY processes. The helper idle limit is unchanged.

At `2f3cbc9`, the host restored four pairs of three-pane and five-pane
workspaces. Each round kept all eight windows attached for 60 seconds.
The 1,000 rounds covered 32,000 pane mounts, including each starter's
last single-pane tab. The repeat at `26ecba1` used direct local
notifications with the same layout and hold. The build at `6bd4a64`
included per-tab activity and used 56 seconds per round. All three
used helper SHA-256
`2661dbc9345a3605abeb2c6544d303574e4418fba692e1f679a79dd3c50bfce2`.

At `4a1a745`, the host repeated the [pane moves](#moving-live-panes-between-tabs)
with 42 seconds of attached output per round. All 32,000 pane mounts
and 12,000 moves passed the layout, process, focus and object release
checks. **The resource check exited with a host RSS warning.**

At `10647a8`, eight workspaces repeated four split layouts with unequal
column widths and row heights. Each of 1,000 rounds included 36 seconds
of attached output. All 32,000 pane mounts matched the saved selection
and focus. The report retains the final 32,000 pane rectangles in points,
including the panes in the unselected tabs. These are layout measurements.
Visible rendering is measured [separately](PERFORMANCE.md#workspace-output-across-displays).

At `ed62246`, the stacked layout test ran for 1,200 rounds with a
216-second hold each time. All 38,400 pane mounts recovered the same
32 shells and passed the geometry and view release checks. The holds
totalled 72 hours. The duration below also includes setup, reattachment
and shutdown. **Detached host RSS grew 20.764%** between the second
and last tenths of the run. The resource check exited with a warning.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Two workspaces](qualification/appkit-remount-19h.json) | 0 | 70,419.896 s | 2,877,180 | 2,897,050 |
| [Fixed splits](qualification/appkit-remount-fixed64.json) | 0 | 65,935.278 s | 10,707,472 | 10,800,862 |
| [Mixed starters](qualification/appkit-remount-starters.json) | 0 | 62,007.584 s | 10,058,785 | 10,152,148 |
| [Direct updates](qualification/appkit-remount-direct.json) | 0 | 62,801.832 s | 8,231,342 | 8,344,269 |
| [Tab status](qualification/appkit-remount-tabs.json) | 0 | 58,764.353 s | 7,694,829 | 7,797,741 |
| [Moving panes](qualification/appkit-remount-held-moves.json) | 12,000 | 44,839.967 s | 6,671,503 | 6,787,326 |
| [Stacked splits](qualification/appkit-remount-stacks.json) | 0 | 38,519.089 s | 6,669,789 | 6,782,555 |
| [Stacked splits over 72 hours](qualification/appkit-remount-stacks72.json) | 0 | 265,383.040 s | 46,985,947 | 47,505,591 |

Each pair compares post-detach medians in the second and final tenths
of the run. Peaks include warm-up. Active CPU covers only the attached
intervals, in units of one core. Each helper finished with six descriptors
and two threads. The runs used different workloads and overlapped in
time. Their CPU percentages cannot isolate the cost of a layout.

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads | Active CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Two workspaces host | 99744 → 96480 | -3.272% | 107184 | 8 → 8 | 14 → 15 | 2.922% |
| Two workspaces helper | 12720 → 10400 | -18.239% | 12864 | 79 → 79 | 19 → 19 | 0.594% |
| Fixed splits host | 153856 → 149696 | -2.704% | 162304 | 8 → 8 | 43 → 44 | 10.106% |
| Fixed splits helper | 25904 → 19248 | -25.695% | 26176 | 294 → 294 | 66 → 66 | 2.564% |
| Mixed starters host | 152696 → 157408 | +3.086% | 163520 | 8 → 8 | 44 → 45 | 9.798% |
| Mixed starters helper | 25696 → 19264 | -25.031% | 26000 | 294 → 294 | 66 → 66 | 2.536% |
| Direct updates host | 151664 → 155312 | +2.405% | 160192 | 8 → 8 | 42 → 44 | 8.906% |
| Direct updates helper | 25600 → 19136 | -25.250% | 25872 | 294 → 294 | 66 → 66 | 2.088% |
| Tab status host | 151392 → 159760 | +5.527% | 163744 | 8 → 8 | 43 → 44 | 9.018% |
| Tab status helper | 25704 → 21744 | -15.406% | 25776 | 294 → 294 | 66 → 66 | 2.160% |
| Moving panes host | 161344 → 178352 | +10.541% | 179184 | 8 → 8 | 46 → 46 | 10.648% |
| Moving panes helper | 26496 → 22384 | -15.519% | 26768 | 294 → 294 | 66 → 66 | 2.422% |
| Stacked splits host | 149280 → 157664 | +5.616% | 162448 | 8 → 8 | 43 → 46 | 12.093% |
| Stacked splits helper | 26048 → 20784 | -20.209% | 26304 | 294 → 294 | 66 → 66 | 2.430% |
| Stacked 72 hours host | 165328 → 199656 | +20.764% | 204368 | 8 → 8 | 44 → 43 | 14.159% |
| Stacked 72 hours helper | 26048 → 23072 | -11.425% | 26432 | 294 → 294 | 66 → 66 | 2.376% |

The [six-hour comparison](#review-a-72-hour-run) uses hours 24–30
and 66–72 of attached time. It flagged the host at both sample points.
The host's resident memory increased in six of seven transitions at
each point. Both host series fell in the penultimate block. A single
run cannot distinguish retained objects from changes in resident pages.

| 72-hour measurement | Block 5 → block 12 RSS, KiB | Change | Rises |
| --- | ---: | ---: | ---: |
| Host before detach | 208,056 → 214,104 | +2.907% | 6/7 |
| Host after detach | 192,976 → 199,680 | +3.474% | 6/7 |
| Helper before detach | 27,008 → 23,712 | -12.204% | 3/7 |
| Helper after detach | 26,368 → 23,072 | -12.500% | 3/7 |

The moving host exceeded the 10% threshold by 0.541 percentage points.
The last five 100-round medians increased on every comparison. The
earlier fixed splits test had a different hold and source revision.
These runs cannot distinguish the cost of pane moves from the effect
of time, output or background load. The [follow-up comparison](../CONTRIBUTING.md#compare-memory-during-pane-moves)
uses a fixed control with the same hold and records additional memory
counters in both hosts.

| Moving host, detached | 501–600 | 601–700 | 701–800 | 801–900 | 901–1,000 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Resident KiB | 167176 | 172536 | 175816 | 177544 | 178352 |

### Host memory after detaching

The [optional host counters](../CONTRIBUTING.md#compare-memory-during-pane-moves)
distinguish resident memory, physical footprint and bytes in use in
malloc zones. The short runs below each used four PTYs in one workspace
for 100 rounds with no timed hold. Each run verified 400 pane mounts,
including release of the views and controllers. The medians compare
rounds 11–20 with 91–100. Peaks include the first ten rounds.

The draft measurements used modified debug builds based on `601f37c`
and `63db8e0`, respectively. Both used helper SHA-256
`93f9448625780008b709c3c918bf0f5dde1b4f118c0c3dfa74606b47d9a5da5c`.
Between them the fixture changed the buffer binding for the footprint
query and moved the query before the descriptor count. Treat them as
separate trials.

The Release pair used clean optimized builds at `ed78b71`. The Cleanup
pair repeated the same procedure at `f8ffd84` after changes to window
and process lifetimes. The Overlay pair used `52ec221`, which creates a
glass background only when a pane shows a status message in a visible
window. Each pair ran the moving layout first with
the same packaged workspace helper for both layouts. Each run started
a fresh host and daemon and checked the original PTY processes. The
pairs ran at different times with other workloads active on the Mac.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Draft moving](qualification/appkit-remount-memory-trial-moves.json) | 150 | 141.398 s | 2,685 | 3,464 |
| [Draft fixed](qualification/appkit-remount-memory-trial-fixed.json) | 0 | 85.342 s | 1,659 | 1,860 |
| [Release moving](qualification/appkit-remount-memory-quick-moves.json) | 150 | 141.661 s | 2,699 | 3,474 |
| [Release fixed](qualification/appkit-remount-memory-quick-fixed.json) | 0 | 85.166 s | 1,658 | 1,856 |
| [Cleanup moving](qualification/appkit-remount-memory-cleanup-moves.json) | 150 | 136.527 s | 2,643 | 3,411 |
| [Cleanup fixed](qualification/appkit-remount-memory-cleanup-fixed.json) | 0 | 84.710 s | 1,646 | 1,846 |
| [Overlay moving](qualification/appkit-remount-memory-glass-moves.json) | 150 | 138.107 s | 2,645 | 3,434 |
| [Overlay fixed](qualification/appkit-remount-memory-glass-fixed.json) | 0 | 81.176 s | 1,627 | 1,830 |

| Workload | Mounted footprint MiB | Detached footprint MiB | Detached malloc in use MiB | Detached malloc allocated MiB | Detached blocks in use |
| --- | ---: | ---: | ---: | ---: | ---: |
| Draft moving | 327.09 → 327.15 | 62.66 → 61.25 (-2.244%) | 18.94 → 19.74 (+4.237%) | 84.00 → 84.00 (+0.000%) | 49550.00 → 65669.50 (+32.532%) |
| Draft fixed | 299.95 → 300.75 | 32.50 → 42.61 (+31.105%) | 18.78 → 19.50 (+3.853%) | 72.00 → 80.00 (+11.111%) | 43769.00 → 54924.00 (+25.486%) |
| Release moving | 324.67 → 325.52 | 62.31 → 61.84 (-0.752%) | 18.71 → 19.49 (+4.212%) | 76.00 → 84.00 (+10.526%) | 43963.50 → 54553.00 (+24.087%) |
| Release fixed | 298.34 → 299.13 | 49.63 → 50.34 (+1.417%) | 18.65 → 19.23 (+3.087%) | 68.00 → 68.00 (+0.000%) | 43460.00 → 50795.00 (+16.878%) |
| Cleanup moving | 324.96 → 325.48 | 60.92 → 61.65 (+1.193%) | 18.68 → 19.32 (+3.411%) | 72.00 → 72.00 (+0.000%) | 43288.00 → 52076.50 (+20.302%) |
| Cleanup fixed | 298.95 → 299.31 | 50.30 → 50.68 (+0.761%) | 18.59 → 19.11 (+2.762%) | 72.00 → 76.00 (+5.556%) | 42637.50 → 49815.50 (+16.835%) |
| Overlay moving | 323.39 → 324.03 | 59.31 → 59.67 (+0.606%) | 7.06 → 7.72 (+9.358%) | 80.00 → 80.00 (+0.000%) | 42973.00 → 51719.00 (+20.352%) |
| Overlay fixed | 295.27 → 295.92 | 46.78 → 47.47 (+1.470%) | 7.01 → 7.51 (+7.111%) | 68.00 → 68.00 (+0.000%) | 42403.00 → 49128.00 (+15.860%) |

**The fixed debug run triggered the footprint check.** Values changed
between roughly 32 and 51 MiB even in the first ten rounds. The last
five ten-round medians were 51.6, 51.8, 44.1, 51.9 and 42.6 MiB. The
change between two windows does not establish sustained growth. Both
draft runs showed more blocks in use at the end. The counts include
the test host and system frameworks. They cannot identify an owner.

All six optimized runs stayed below the review thresholds for
footprint and malloc bytes in use. The Release moving run grew its
allocated capacity by 10.526%. All three pairs showed more blocks and more
bytes in use in each of the last four comparisons. At `f8ffd84`, the
block counts grew 20.302% with moves and 16.835% on the fixed layout.
Bytes in use grew 3.411% and 2.762% respectively.

At `52ec221` the two runs started with lower detached malloc use, about
7 MiB in each. Growth reached 9.358% with moves and 7.111% with fixed
panes. The corresponding footprint changes were 0.606% and 1.470%.
These runs do not isolate the effect of the status background. The
counters include the test host, and a lower starting value can make a
similar increase in bytes look larger as a percentage. The short runs
cannot establish a leak or predict growth with more workspaces and
longer holds.

| Workload and process | Detached resident KiB | Change | Peak KiB | Descriptors | Threads |
| --- | ---: | ---: | ---: | ---: | ---: |
| Draft moving host | 93888 → 94864 | +1.040% | 94992 | 8 → 8 | 13 → 12 |
| Draft moving helper | 12632 → 12992 | +2.850% | 12992 | 42 → 42 | 10 → 10 |
| Draft fixed host | 97296 → 93088 | -4.325% | 97952 | 8 → 8 | 13 → 12 |
| Draft fixed helper | 12064 → 12512 | +3.714% | 12512 | 42 → 42 | 10 → 10 |
| Release moving host | 90248 → 91352 | +1.223% | 95472 | 8 → 8 | 14 → 14 |
| Release moving helper | 10352 → 10848 | +4.791% | 10848 | 42 → 42 | 10 → 10 |
| Release fixed host | 94032 → 95000 | +1.029% | 95056 | 8 → 8 | 11 → 12 |
| Release fixed helper | 9864 → 10304 | +4.461% | 10304 | 42 → 42 | 10 → 10 |
| Cleanup moving host | 90104 → 91184 | +1.199% | 94976 | 8 → 8 | 14 → 13 |
| Cleanup moving helper | 10256 → 10688 | +4.212% | 10688 | 42 → 42 | 10 → 10 |
| Cleanup fixed host | 94928 → 95712 | +0.826% | 95728 | 8 → 8 | 12 → 12 |
| Cleanup fixed helper | 9912 → 10352 | +4.439% | 10352 | 42 → 42 | 10 → 10 |
| Overlay moving host | 94400 → 95280 | +0.932% | 95360 | 8 → 8 | 14 → 14 |
| Overlay moving helper | 10304 → 10784 | +4.658% | 10784 | 42 → 42 | 10 → 10 |
| Overlay fixed host | 85224 → 86224 | +1.173% | 91600 | 8 → 8 | 11 → 11 |
| Overlay fixed helper | 9952 → 10400 | +4.502% | 10400 | 42 → 42 | 10 → 10 |

### Long memory comparisons with moving and fixed panes

The [comparison procedure](../CONTRIBUTING.md#compare-memory-during-pane-moves)
uses two fresh hosts and daemons per build on the same Mac. The moving
layout ran first. The fixed layout started after the first helper
exited. Each run verified 32,000 pane mounts across eight workspaces
over 1,000 rounds with 42-second holds. All 32 PTYs kept their original
Python counter processes. The comparison uses rounds 101–200 and
901–1,000. Peaks include warm-up. Active CPU measures the percentage
of one logical CPU between the ready and mounted samples.

The Long pair used the optimized build at `ed78b71`. Moving started on
19 December at 04:25 UTC. The fixed layout ran from 16:55 UTC that day
to 05:19 UTC on 20 December. Other workloads were active. The reports
record the build and counters. Start order and machine identity come
from the run log.

The Long cleanup pair repeated the procedure at `f8ffd84` after the
window and process lifetime changes. The moving layout ran from 05:19
to 17:48 UTC on 20 December. The fixed layout started immediately
afterwards and finished at 06:11 UTC on 21 December. Both used the
same packaged helper. The two runs cover separate sets of shells.

| Workload | Moves | Duration | Notifications | Snapshot replies |
| --- | ---: | ---: | ---: | ---: |
| [Long moving](qualification/appkit-remount-memory-long-moves.json) | 12,000 | 44,920.332 s | 6,676,101 | 6,787,583 |
| [Long fixed](qualification/appkit-remount-memory-long-fixed.json) | 0 | 44,552.402 s | 5,798,629 | 5,873,333 |
| [Long cleanup moving](qualification/appkit-remount-memory-after-moves.json) | 12,000 | 44,890.780 s | 6,682,612 | 6,792,200 |
| [Long cleanup fixed](qualification/appkit-remount-memory-after-fixed.json) | 0 | 44,529.651 s | 5,806,768 | 5,881,727 |

| Workload | Mounted footprint MiB | Detached footprint MiB | Detached malloc in use MiB | Detached malloc allocated MiB | Detached blocks in use |
| --- | ---: | ---: | ---: | ---: | ---: |
| Long moving | 830.78 → 834.26 | 120.45 → 143.70 (+19.303%) | 35.62 → 45.58 (+27.960%) | 156.00 → 184.00 (+17.949%) | 102904.50 → 199769.50 (+94.131%) |
| Long fixed | 673.22 → 691.16 | 106.80 → 113.27 (+6.057%) | 30.33 → 32.89 (+8.433%) | 136.00 → 140.00 (+2.941%) | 102581.00 → 130580.50 (+27.295%) |
| Long cleanup moving | 812.47 → 819.51 | 91.33 → 94.04 (+2.968%) | 23.82 → 24.48 (+2.778%) | 140.00 → 140.00 (+0.000%) | 101976.50 → 98430.00 (-3.478%) |
| Long cleanup fixed | 683.45 → 681.58 | 101.71 → 104.04 (+2.289%) | 23.84 → 24.37 (+2.217%) | 124.00 → 124.00 (+0.000%) | 105329.50 → 105354.50 (+0.024%) |

| Workload and process | Resident KiB | Change | Peak KiB | Descriptors | Threads | Active CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Long moving host | 192368 → 217392 | +13.008% | 219712 | 8 → 8 | 46 → 46.5 | 17.426% |
| Long moving helper | 26072 → 26496 | +1.626% | 26496 | 294 → 294 | 66 → 66 | 3.147% |
| Long fixed host | 152808 → 159584 | +4.434% | 159968 | 8 → 8 | 43 → 43 | 13.373% |
| Long fixed helper | 25840 → 26192 | +1.362% | 26192 | 294 → 294 | 66 → 66 | 2.394% |
| Long cleanup moving host | 167456 → 168920 | +0.874% | 169312 | 8 → 8 | 45 → 45 | 11.587% |
| Long cleanup moving helper | 26016 → 26432 | +1.599% | 26432 | 294 → 294 | 66 → 66 | 2.092% |
| Long cleanup fixed host | 147904 → 150408 | +1.693% | 150944 | 8 → 8 | 42 → 43 | 7.823% |
| Long cleanup fixed helper | 25992 → 26352 | +1.385% | 26368 | 294 → 294 | 66 → 66 | 1.534% |

The table above samples resources after detaching while all 32 PTYs
remain live. The table below compares `daemon_before` before creating
any workspaces with `daemon_after` after ending all eight. The final
column lists the checker warnings from the detached measurements.

| Workload | Helper descriptors | Helper threads | Helper RSS KiB | Resource flags |
| --- | ---: | ---: | ---: | --- |
| Long moving | 6 → 6 | 1 → 2 | 6080 → 24976 | `host_memory.footprint_bytes`, `host_memory.malloc_in_use_bytes`, `host.rss_kib` |
| Long fixed | 6 → 6 | 1 → 2 | 6080 → 24688 | None |
| Long cleanup moving | 6 → 6 | 1 → 2 | 6112 → 24928 | None |
| Long cleanup fixed | 6 → 6 | 1 → 2 | 6096 → 24864 | None |

The gap is moving growth minus fixed growth in percentage points, using
unrounded medians. Each list gives the last five 100-round medians in
MiB and the number of increases. Check moves first when growth exceeds
10% on the moving layout, the gap reaches five points or more, at least
three comparisons rise, and the last value exceeds the first in that
list. The checker keeps the individual resource warnings for each run.

| Build | Detached metric | Gap | Moving medians (rises) | Fixed medians (rises) | Check moves first |
| --- | --- | ---: | --- | --- | --- |
| `ed78b71` | Footprint | +13.246 | 130.49, 133.52, 138.75, 139.77, 143.70 (4/4) | 112.09, 112.25, 112.77, 136.10, 113.27 (3/4) | Yes |
| `ed78b71` | Malloc in use | +19.528 | 38.33, 39.56, 40.75, 43.22, 45.58 (4/4) | 32.08, 32.19, 32.66, 32.18, 32.89 (3/4) | Yes |
| `f8ffd84` | Footprint | +0.679 | 91.92, 91.96, 129.63, 92.47, 94.04 (3/4) | 102.84, 125.96, 103.23, 112.83, 104.04 (2/4) | No |
| `f8ffd84` | Malloc in use | +0.561 | 24.18, 24.27, 24.36, 24.19, 24.48 (3/4) | 23.91, 23.93, 24.12, 23.98, 24.37 (3/4) | No |

**With pane moves, three host counters exceeded the budget at `ed78b71`.**
Physical footprint, malloc bytes in use and RSS all grew by more than
10%. Both memory measures at that revision point to investigating moves first.
The fixed run stayed inside the comparison budgets despite a spike in
its fourth late footprint median. This build predates the
[window and process cleanup](#fully-covered-windows). The moving host
also received more notifications and snapshots. These observations
cannot identify a retained object or separate the effects of run order,
workload and changes in background activity.

**The repeat at `f8ffd84` stayed within the detached memory budgets.**
After 12,000 pane moves, the host's RSS rose 0.874%, physical footprint
rose 2.968% and malloc bytes in use rose 2.778%. With the fixed layout
those changes were 1.693%, 2.289% and 2.217% respectively. Both runs
had temporary increases in footprint. In the moving run, the middle
of the five late medians reached 129.63 MiB before falling to 92.47 MiB.
The moving layout still used more CPU during attachment. These two
runs cannot establish which change affected memory use or rule out
slower growth on other machines.

## Reattachment and resource recovery

| Test | Load | Observed result |
| --- | --- | --- |
| [Signed 2.8.1, four panes per workspace](qualification/workspace-macos-signed-281-grouped.json) | 8 workspaces × 4 panes, 1 continuous cycle | 32 PTYs created and ended, 19,032 output checks and 1,585 reattachments in 300.922 s |
| [Signed 2.8.1, single panes](qualification/workspace-macos-signed-281-single.json) | 32 workspaces × 1 pane, 1 continuous cycle | 32 PTYs created and ended, 1,984 output checks and 1,952 reattachments in 61.05 s |
| [Signed 2.8.1, repeated shutdowns](qualification/workspace-macos-signed-281-churn.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 12,800 output checks and 400 reattachments in 235.873 s |
| [Signed 2.8.0, four panes per workspace](qualification/workspace-macos-signed-280-grouped.json) | 8 workspaces × 4 panes, 1 continuous cycle | 32 PTYs created and ended, 19,120 output checks and 1,592 reattachments in 300.713 s |
| [Signed 2.8.0, single panes](qualification/workspace-macos-signed-280-single.json) | 32 workspaces × 1 pane, 1 continuous cycle | 32 PTYs created and ended, 1,984 output checks and 1,952 reattachments in 60.812 s |
| [Signed 2.8.0, repeated shutdowns](qualification/workspace-macos-signed-280-churn.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 12,800 output checks and 400 reattachments in 235.76 s |
| [Signed 2.8.0, 11 hours](qualification/workspace-macos-signed-280-11h.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 210,976 output checks and 2,640 reattachments in 39,602.143 s |
| [Linux built from the 2.8.0 tag, 11 hours](qualification/workspace-linux-280-11h.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 210,976 output checks and 2,640 reattachments in 39,606.04 s |
| [macOS shell cycles](qualification/workspace-macos-churn.json) | 8 workspaces × 4 panes, 50 cycles on one daemon | 1,600 PTYs created and ended, 62,076 output checks and 2,803 reattachments in 523.65 s |
| [Linux after PTY cleanup changes](qualification/workspace-linux-cycles-10e7a69.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 38,400 output checks and 1,600 reattachments in 631.336 s |
| [Linux after startup changes](qualification/workspace-linux-cycles-8acf561.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 38,400 output checks and 1,600 reattachments in 633.358 s |
| [Mac after startup changes](qualification/workspace-macos-cycles-8acf561.json) | 8 workspaces × 4 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 38,400 output checks and 3,200 reattachments in 643.549 s |
| [Linux after paced shutdown](qualification/workspace-linux-cycles-2b453d0.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 38,400 output checks and 1,600 reattachments in 630.314 s |
| [Mac after paced shutdown](qualification/workspace-macos-cycles-2b453d0.json) | 8 workspaces × 4 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 38,400 output checks and 3,200 reattachments in 647.16 s |
| [macOS, 20 hours](qualification/workspace-macos-cycles-20h.json) | 8 workspaces × 4 panes, 20 cycles on one daemon | 640 PTYs created and ended, 1,146,496 output checks and 14,240 reattachments in 72,038.278 s |
| [Linux, 20 hours](qualification/workspace-linux-cycles-20h.json) | 32 workspaces × 1 pane, 20 cycles on one daemon | 640 PTYs created and ended, 767,328 output checks and 18,560 reattachments in 72,047.64 s |
| [macOS, 22 hours](qualification/workspace-macos-22h.json) | 32 workspaces × 1 pane, 1 continuous cycle | 32 PTYs created and ended, 842,699 output checks and 21,056 reattachments in 79,202.789 s |
| [Linux, 22.5 hours](qualification/workspace-linux-22h30.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 1,290,000 output checks and 8,061 reattachments in 81,001.216 s |
| [macOS, 22 hours 48 minutes](qualification/workspace-macos-22h48.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 1,306,600 output checks and 8,164 reattachments in 82,082.193 s |
| [macOS, 72 hours](qualification/workspace-macos-72h-ed62246.json) | 8 workspaces × 4 panes, 1 continuous cycle | 32 PTYs created and ended, 2,757,364 output checks and 68,936 reattachments in 259,202.39 s |
| [Linux, 72 hours](qualification/workspace-linux-72h-ed62246.json) | 32 workspaces × 1 pane, 1 continuous cycle | 32 PTYs created and ended, 2,072,004 output checks and 138,144 reattachments in 259,203.875 s |
| [Linux, 72 hours at `10e7a69`](qualification/workspace-linux-72h-10e7a69.json) | 8 workspaces × 4 panes, 1 continuous cycle | 32 PTYs created and ended, 2,071,048 output checks and 34,520 reattachments in 259,203.632 s |
| [Mac, 72 hours at `10e7a69`](qualification/workspace-macos-72h-10e7a69.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 2,756,112 output checks and 34,452 reattachments in 259,201.854 s |
| [Linux, 72 hours at `8acf561`](qualification/workspace-linux-72h-8acf561.json) | 4 workspaces × 8 panes, 1 continuous cycle | 32 PTYs created and ended, 2,069,584 output checks and 17,249 reattachments in 259,204.142 s |
| [Mac, 72 hours at `8acf561`](qualification/workspace-macos-72h-8acf561.json) | 16 workspaces × 2 panes, 1 continuous cycle | 32 PTYs created and ended, 2,758,258 output checks and 137,920 reattachments in 259,202.913 s |
| [Linux, 20 hours with grouped panes](qualification/workspace-linux-20h-e74733e.json) | 8 workspaces × 4 panes, 1 continuous cycle | 32 PTYs created and ended, 766,528 output checks and 38,325 reattachments in 72,003.057 s |
| [macOS, 100 cycles over 20 hours](qualification/workspace-macos-cycles-20h-e74733e.json) | 4 workspaces × 8 panes, 100 cycles on one daemon | 3,200 PTYs created and ended, 1,147,440 output checks and 14,000 reattachments in 72,136.041 s |
| [macOS Vim 9.1](qualification/workspace-macos-vim.json) | Vim and a shell in one tab | 1,000 reattachments, 1,000 file checks, 2,000 grid checks and 1,000 shell resize signals |
| [Linux editors and tmux](qualification/workspace-linux-editors.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell across two tabs | 1,000 reattachments, 2,000 file checks, 4,000 grid checks and 2,000 resize signals across the shell and tmux panes |
| [Linux editors and tmux, one minute away per round](qualification/workspace-linux-editors-1000.json) | The same versions and layout, detached for 60 s each time | 1,000 reattachments, 2,000 file checks and 4,000 grid checks in 60,022.586 s |

Each shell cycle test sent a different marker to each pane, waited for
notifications and checked the resulting snapshots and process IDs. Every
cycle had to end with no children or remaining workspaces.

Each six-second cycle on 19 December ended with five descriptors and
two threads. At `8acf561`, resident memory after cleanup rose from
31,504 KiB at cycle 10 to 41,952 KiB at cycle 100 on the Mac. Linux
went from 20,244 KiB to 25,116 KiB. These short runs verify cleanup
and shell identity. They leave the long-term memory trend open.

After the changes to PTY shutdown at `2b453d0`, all 100 six-second cycles
on each system again ended with five descriptors and two threads.
At cycles 10 and 100, resident memory measured 31,936 and 39,776 KiB
on the Mac and 19,836 and 21,200 KiB on Linux. These runs used
scripted shells with a marker in each pane. The separate hangup
tests exercise jobs that keep writing as their pane closes.

In a separate [Linux process limit check](qualification/linux-startup-8acf561.json)
the same helper at `8acf561` had eight process and thread slots for
the entire container. The first attempt to start the child reaper
failed. Ten rounds then exercised failures starting the model worker,
the PTY reader and the shell. All 31 refusals left the startup marker
absent and the workspace list empty. Freeing a slot allowed each of
the ten rounds to complete with a fresh reply and exit code 7. The
[startup fixture](../scripts/test-workspace-startup.py) checks the
child, descriptor and thread counts after each attempt.

In the two hourly cycle tests, the harness closed all 32 PTYs after each
hour and reused the daemon. All 40 cycle boundaries showed five descriptors
and two threads. On macOS the daemon reached a sampled peak of 46,480 KiB
resident and finished at 34,320 KiB. On Linux it peaked at 35,984 KiB
and finished at 15,092 KiB. One Linux output check took over one second
and at most 2.5 seconds. The timing buckets cannot identify its cause.
These tests used scripted shells on the same Mac with other tests running.

In the 22-hour and 22.5-hour tests, each daemon kept 32 original shell processes
alive through every reattachment. The Mac kept one shell in each of 32
workspaces. Linux kept four workspaces with eight panes each and checked
the restored layout on every reattachment. The Mac daemon peaked at
27,520 KiB resident and finished at 23,936 KiB. The Linux daemon peaked
at 25,364 KiB and finished at 13,104 KiB. Two Linux output checks took
over one second and at most 2.5 seconds. Both daemons finished with five
descriptors and two threads. These runs did not include machine sleep,
a daemon restart or a network interruption.

The Mac also kept four workspaces of eight original shells for 22 hours
48 minutes at `bc36199`. The harness checked each pane every two seconds
and reattached every twentieth round. Of 1,306,600 input-to-snapshot
checks, 364 took over 50 ms and at most 100 ms. One took over 100 ms
and at most 250 ms. The daemon peaked at 26,592 KiB resident and ended
at 23,168 KiB with five descriptors and two threads.

The 20-hour Linux run at `e74733e` kept the original shells across
eight workspaces, checking output every three seconds and reattaching
every fifth round. Four checks took over 250 ms and at most 500 ms.
The daemon peaked at 26,204 KiB resident and finished at 13,256 KiB with
five descriptors and two threads.

The packaged Mac helper at `e74733e` ran 100 twelve-minute cycles.
All 100 boundaries had five descriptors and two threads. Resident
memory was 24,704 KiB after the first cycle, 45,776 KiB after cycle
10, 48,304 KiB after cycle 50 and 47,712 KiB after cycle 100. The
sampled peak was 53,648 KiB. Nine output checks took over 100 ms and
at most 250 ms. These checks time input to a matching snapshot. They
exclude visible rendering.

In the shorter Mac test the daemon started at 5,984 KiB, peaked at
45,824 KiB and ended each of cycles 40–50 at 43,904 KiB. All
50 cycle boundaries showed five descriptors and two threads. The daemon
retained memory after shutdown of the shells. These measurements alone
cannot rule out a slower leak.

The soak harness samples the daemon about every five seconds and tracks
each field's maximum in `daemon_peak`. It saves time series entries about
every 30 seconds in `daemon_samples` and records settled values separately.
The peak can exceed any value in the coarser series. The SSH hook harness
samples after each round and retains the first, every hundredth and last.
For intervals above ten seconds it retains every tenth round instead.

The optional [common interval check](../CONTRIBUTING.md#optional-qualification-runs)
adds `verified_overlap_ns` to single-cycle shell reports. Subtract the
largest `first_complete_ns` from the smallest `final_send_ns` across
`workspace_windows`. After the initial detach, each worker must reattach
and send another batch (`first_live_send_ns`) inside its timed interval.
Each last batch must still return the expected output
and original PID on every pane. This excludes setup and cleanup from the
overlap and does not combine shorter runs. Earlier reports without these
fields measure harness time including setup.

The editor tests alternated 86 × 24 and 112 × 36. They compared layout
and process IDs, checked each program's own grid size and read back the
exact file bytes after every edit containing Chinese text. All programs
had to exit successfully. The two immediate reattachment tests also
checked resize signals in the shell and tmux panes.

The longer Linux test kept the original programs alive across 1,000
one-minute absences over 16 hours and 40 minutes. The daemon returned
to five descriptors and two threads after the last pane closed. This
earlier harness checked the dimensions reported by the shell and tmux
without counting their resize signals.

### Three days with the original 32 shells

From 18 to 22 December, each of six private daemons kept 32 shells
through at least 259,200 seconds of common coverage. Each final batch
matched the original PIDs and expected markers. Each
reattachment in the [results table](#reattachment-and-resource-recovery)
counts one workspace, regardless of its pane count.

The schedule gives the interval in seconds and the number of batches
between reattachments after the first detach. The [duration check](#review-a-72-hour-run)
measures each worker's wait from its first completed batch to its first
send after reattaching. It also records the longest gap between sends.
The last three columns use nanoseconds.

| System and revision | Workspaces × panes | Schedule | Common window | Longest start wait | Longest send gap |
| --- | --- | --- | ---: | ---: | ---: |
| Linux `ed62246` | 32 × 1 | 4 / 15 | 259,200,062,884,706 | 54,130,758 | 4,247,465,830 |
| Mac `ed62246` | 8 × 4 | 3 / 10 | 259,200,046,542,542 | 8,820,833 | 3,255,780,041 |
| Linux `10e7a69` | 8 × 4 | 4 / 15 | 259,200,399,379,789 | 13,613,389 | 4,147,643,526 |
| Mac `10e7a69` | 4 × 8 | 3 / 10 | 259,201,516,766,333 | 4,443,834 | 3,173,939,042 |
| Linux `8acf561` | 4 × 8 | 4 / 15 | 259,201,569,559,957 | 5,018,403 | 4,189,515,928 |
| Mac `8acf561` | 16 × 2 | 3 / 10 | 259,200,758,602,208 | 14,894,167 | 3,179,447,125 |

Each report covers all twelve six-hour blocks. The table compares daemon
medians for hours 24–30 and 66–72. Sample counts exclude the baseline.

| System and revision | Samples | Largest gap (s) | RSS (KiB) | Change | Rises | Descriptors | Threads | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| Linux `ed62246` | 8,567 | 30.640 | 29,268 → 29,484 | +0.738% | 6/7 | 389 → 389 | 130 → 130 | `daemon.rss_kib.trend` |
| Mac `ed62246` | 8,399 | 31.240 | 27,296 → 24,928 | -8.675% | 1/7 | 365 → 365 | 106 → 106 | None |
| Linux `10e7a69` | 8,569 | 30.610 | 26,140 → 26,372 | +0.888% | 6/7 | 365 → 365 | 106 → 106 | `daemon.rss_kib.trend` |
| Mac `10e7a69` | 8,400 | 31.310 | 27,200 → 27,216 | +0.059% | 1/7 | 361 → 361 | 102 → 102 | None |
| Linux `8acf561` | 8,570 | 30.570 | 22,808 → 22,972 | +0.719% | 7/7 | 361 → 361 | 102 → 102 | `daemon.rss_kib.trend` |
| Mac `8acf561` | 8,400 | 31.230 | 27,664 → 27,664 | +0.000% | 0/7 | 373 → 373 | 114 → 114 | None |

Across six runs the drivers verified 14,484,370 output samples and
431,221 reattachments. Linux RSS rose by 216, 232 and 164 KiB, respectively,
with six, six and seven increases over the last seven comparisons. Each
change stayed below 1% but triggered `daemon.rss_kib.trend` on direction
alone. Keep all three trends under review. The Mac runs had one, one and
zero increases and no flags. The hosts, pane layouts and polling schedules
differ, so these readings cannot isolate an operating system effect.

Each cell below lists RSS in KiB, descriptors and threads. Peaks are
per counter. After cleanup, all six daemons had five descriptors, two
threads and no child processes. These runs exercised development helpers without
a GUI. They leave AppKit memory and CPU comparisons as separate checks.

| System and revision | Before opening | Peak | After cleanup |
| --- | ---: | ---: | ---: |
| Linux `ed62246` | 2,228 / 5 / 1 | 29,504 / 389 / 130 | 13,556 / 5 / 2 |
| Mac `ed62246` | 5,968 / 5 / 1 | 27,312 / 365 / 106 | 24,032 / 5 / 2 |
| Linux `10e7a69` | 2,240 / 5 / 1 | 26,376 / 365 / 106 | 10,868 / 5 / 2 |
| Mac `10e7a69` | 5,952 / 5 / 1 | 27,216 / 361 / 102 | 25,120 / 5 / 2 |
| Linux `8acf561` | 2,304 / 5 / 1 | 22,972 / 361 / 102 | 12,968 / 5 / 2 |
| Mac `8acf561` | 5,968 / 5 / 1 | 27,664 / 373 / 114 | 25,392 / 5 / 2 |

### Editor and shell checks after the PTY startup changes

The immediate and one-minute tests used separate daemons. Each started
on 19 December. The two Linux runs overlapped for about four minutes.
The Mac used the packaged helper. The isolated Linux containers used
the same helper binary as the Linux startup checks. The Rust sources and
both harness scripts were identical at `8acf561` and `52ec221`. The last
column gives reattachments, file comparisons, program grid checks and
resize signals, in that order. Compare counts across the four tests.
Elapsed times include detached waits and do not measure input latency.

| Run | Programs | Elapsed s | Reattaches · files · grids · signals |
| --- | --- | ---: | ---: |
| [Mac, immediate](qualification/workspace-macos-vim-quick-52ec221.json) | Vim 9.1 and a shell | 21.171 | 1,000 · 1,000 · 2,000 · 1,000 |
| [Mac, 60 seconds away](qualification/workspace-macos-vim-away-52ec221.json) | Vim 9.1 and a shell | 60,031.137 | 1,000 · 1,000 · 2,000 · 1,000 |
| [Linux, immediate](qualification/workspace-linux-editors-quick-52ec221.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell | 251.204 | 1,000 · 2,000 · 4,000 · 2,000 |
| [Linux, 60 seconds away](qualification/workspace-linux-editors-away-52ec221.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell | 60,021.467 | 1,000 · 2,000 · 4,000 · 2,000 |

Each longer test requested a 60-second wait after confirming that the
workspace was detached on each of 1,000 rounds. These reports record the
requested delay and total time only. They cannot reconstruct the length
of each pause or explain the difference in Linux time outside the
requested pauses. The two Linux runs used separate containers.

All four trials checked the original process IDs, including the shell
inside tmux on Linux. One grid check counts one verified marker per
program and round. The marker included the PID and dimensions. Each
editor write had to preserve the earlier file and append the expected
Chinese text and dimensions. Both shell cases checked a resize flag
that was reset after each marker. It could also be set between rounds.
These checks use scripted input. Physical input methods, visual rendering
and custom editor configurations need separate tests.

### Measuring waits and checking fresh resize signals

The [updated harness](../scripts/qualify-workspace-tools.py) at `76996e6`
used the same helpers and editor versions as the preceding tests. Each
platform ran its immediate test first, then used a new daemon for the
one-minute waits. The runs started on 20 December. The two platforms
shared the same Mac. Linux ran in isolated containers.

| Run | Programs | Elapsed s | Reattaches · files · grids · signals |
| --- | --- | ---: | ---: |
| [Mac, immediate](qualification/workspace-macos-vim-quick-76996e6.json) | Vim 9.1 and a shell | 13.288 | 1,000 · 1,000 · 2,000 · 1,000 |
| [Mac, 60 seconds away](qualification/workspace-macos-vim-away-76996e6.json) | Vim 9.1 and a shell | 60,020.593 | 1,000 · 1,000 · 2,000 · 1,000 |
| [Linux, immediate](qualification/workspace-linux-editors-quick-76996e6.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell | 251.102 | 1,000 · 2,000 · 4,000 · 2,000 |
| [Linux, 60 seconds away](qualification/workspace-linux-editors-away-76996e6.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell | 60,017.466 | 1,000 · 2,000 · 4,000 · 2,000 |

Each grid check now includes the daemon snapshot dimensions and row
count as well as the program marker. After each reattachment, the test reads
the resize signal counter in the shell and, on Linux, in the shell
inside tmux. Each counter must then increase and each shell must report
the new dimensions. The signal column counts successful checks. It
does not count individual signals. The test compares each file after
every write and checks that the editors, tmux server and inner shell
exit during cleanup.

| Run | Shortest wait ns | Median wait ns | Longest wait ns | Total wait s |
| --- | ---: | ---: | ---: | ---: |
| Mac, immediate | 959 | 1,959.0 | 20,958 | 0.002200 |
| Mac, 60 seconds away | 60,000,016,125 | 60,006,525,979.0 | 60,010,100,375 | 60,006.055977 |
| Linux, immediate | 5,792 | 82,083.5 | 192,750 | 0.081971 |
| Linux, 60 seconds away | 60,000,049,130 | 60,001,595,577.0 | 60,010,175,743 | 60,002.438457 |

Each report retains all 1,000 waits. The clock measures the pause
between confirmation of detach and the next connection attempt.
Immediate runs request a zero-second wait. The difference between
elapsed time and total wait includes startup, resizing, program
responses, file checks and teardown. These scripted tests make no
measurement of keyboard input or display latency.

## Concurrent agent sessions

| Run | Simultaneous Muse Code processes | Verified ACP responses on screen | Reattachments | Clean exits |
| --- | ---: | ---: | ---: | ---: |
| [Four workspaces with eight panes each](qualification/workspace-macos-muse-32.json) | 32 | 704 | 28 | 32 |
| [Two cycles of two workspaces with four panes each](qualification/workspace-macos-muse-smoke.json) | 8 | 208 | 16 | 16 |
| [Four workspaces with eight panes each for 19 hours](qualification/workspace-macos-muse-19h.json) | 32 | 176,200 | 4,403 | 32 |

The first 32-process run lasted 85.276 s including startup and shutdown. The
longest workspace startup took 35.109 s. Prompt traffic ran for 12 s
after all sessions opened. The second run sent prompts for four seconds
per cycle and additionally rejected unexpected activity from the adapter.

Each PTY ran a separate Muse Code 1.5.0 process with a temporary home
and the local ACP 1 echo provider. Shell and file-writing tools were off.
The test verified a session-specific response with Chinese text, the end
of the turn, the original PID and the corresponding terminal output.
The adapter prints the unique marker only after the response matches.
Each verified output sample therefore accounts for one completed prompt.
Agent memory is the sum of process RSS for each workspace and can count
shared memory more than once. The daemon has separate samples. These
results do not measure model inference, tool execution or a live provider.

The 19-hour run used the same 32 processes throughout. Each workspace
reattached after every fifth round. Startup, prompts and shutdown took
68,475.571 seconds. All 32 processes exited normally. The daemon peaked at
26,288 KiB resident in the samples and ended at 21,696 KiB with five
descriptors and two threads.

Memory for the Muse processes grew throughout the run. Adding the four
groups' first RSS readings gives 6.05 GiB. Adding their last readings
gives 25.82 GiB. Each group kept its conversations open. The measurements
cannot distinguish retained conversation state from other allocations or
establish a leak. Account for agent memory separately when sizing a host.

## Swift App Intents over 15 hours

An [optimized private AppKit host](qualification/app-intents-muse-15h.json)
at `beece34` attached four local Muse Code processes in two tabs. The host
kept the window hidden. Every ten seconds the harness sent a unique marker
to each pane. Swift actions only read the panes. The test checked the two
list results, resolved all four references in reverse order and read every
workspace status. Each view had to show the original PID and its own
response with the notification channel active. Focus stayed on the
original pane and local agent requests stayed off.

All 5,401 rounds completed in 54,002.643 seconds, including the first
checks at startup. There were 10,802 list calls, 5,401 ordered queries,
21,604 status calls and 21,604 matching outputs. All four CLI processes
exited normally. The 181 samples are indexed by the scheduled round,
not a recorded timestamp. Each showed 12 host descriptors and 51 daemon
descriptors. After shutdown the daemon returned to six descriptors and
two threads.

This run disclosed growth in the host's resident memory, from 91,200
to 228,928 KiB with a sampled peak of 246,464 KiB. The daemon peaked
at 10,048 KiB. We reproduced growth with four scripted shells and no
App Intents calls during output. A single Swift worker kept temporary
Foundation objects alive between notifications. Commit `7194aee` drains
those objects after each exchange. The [lifetime test](../macos/Tests/AkittyKitTests/WorkspaceTests.swift)
checks release after a change, heartbeat, invalid response, transport
error or cancellation. The 15-hour data predates that fix.

We repeated the [four-agent test for one hour](qualification/app-intents-muse-1h.json)
on `7194aee`. The helper, App Intents metadata and Muse Code version matched
the earlier run. All 361 rounds completed in 3,602.741 seconds. They covered
722 list calls, 361 ordered queries, 1,444 status calls and 1,444 matching
outputs. Both runs held 12 host descriptors and 51 daemon descriptors at
every sample. All four Muse processes exited normally.

We compared the first 13 samples from each run. The host used
7.34 MiB more resident memory at the end of the repeat than at startup.
RSS fell during the first hour of the longer run, then rose over the
remaining 14 hours. The repeat confirms correct responses over an hour.
It does not settle the question of long-term memory growth.

| AppKit host RSS (KiB) | Start | Highest sample | At one hour |
| --- | ---: | ---: | ---: |
| `beece34` | 91,200 | 93,920 | 89,312 |
| `7194aee` | 90,320 | 97,840 | 97,840 |

To isolate the growth, we instrumented a separate debug host on the same
Mac. Four hidden shell panes each echoed a unique marker in every round.
The first 1,800 rounds verified each output. The next 1,800 also called
the workspace list action and four status actions per round. Two seconds
after the last round, while still attached, we compared the process's
allocated bytes in use (`malloc_zone_statistics`, `size_in_use`)
with its reading before the first round.

| Debug host | Start (bytes) | End (bytes) | Increase (MiB) |
| --- | ---: | ---: | ---: |
| Before draining each reply | 26,062,608 | 80,378,256 | 51.80 |
| With per-reply draining | 25,856,080 | 26,270,624 | 0.40 |

This was a single diagnostic pair using a temporary driver. The counts
cover the whole process and measure live allocations separately from
resident pages. They do not predict memory use over 15 hours.

The private host invoked Swift directly. The test did not exercise
Shortcuts discovery, spoken Siri recognition or delivery through macOS.
See the [system test instructions](SIRI.md#test-app-intents-in-a-private-app).

## Swift App Intents over 21 hours

The [longer repeat at `13d6a30`](qualification/app-intents-muse-21h.json)
used the same Muse Code version, local echo provider and App Intents
metadata as the one-hour run. It recorded elapsed time with each sample
and separate update counts for each pane. Its helper and AppKit code
changed, so this is a separate observation after the notification fix.

All 7,561 rounds completed in 75,603.257 seconds, with 15,122 list calls,
7,561 ordered queries, 30,244 status calls and 30,244 matching outputs.
The four panes counted 30,296 notifications, 80,702 snapshot replies
and 20,160 timer ticks. No pane reported a failed snapshot, rejected
queue submission or switch to polling. All four clients exited normally.
Swift called the actions directly in a hidden window.

| Process RSS (KiB) | First sample | Hour 1 | Hour 15 | Peak | Hour 21 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Host | 92,432 | 93,824 | 70,496 | 96,848 | 71,328 |
| Helper | 9,440 | 10,240 | 8,416 | 10,272 | 8,640 |
| Muse processes | 788,928 | 1,141,440 | 3,225,024 | 4,420,832 | 4,420,832 |

The 253 samples were 299.25–300.78 seconds apart. Each showed 13 host
descriptors and 51 helper descriptors. After shutdown the helper had
six descriptors and two threads. The host did not repeat the earlier
15-hour RSS increase. The four clients together reached 4.22 GiB at
the last sample with their conversations open. Summed RSS can double
count shared pages and cannot establish how much memory would be freed
by closing one conversation.

## AppKit recovery after SSH interruptions

At `b18e5b3`, a private debug host used OpenSSH 10.5p1 and four live
Linux shells across two tabs. Each round included four minutes idle,
then at least four minutes disconnected. The test closed the disposable
proxy pipes. After the Mac reported a disconnection and Linux confirmed
it, each shell wrote a line. The old views stayed frozen. An explicit
attach had to recover the original workspace ID, layout, focus, four
process identities, private shell variables and all delayed lines.
Review stayed off. All four shells accepted fresh input on every round.

The short runs at `8acf561`, `f8ffd84` and `52ec221` used three seconds
idle and at least three seconds disconnected in each round. A second
run at `52ec221` used the same helper build for 100 more interruptions
with five minutes idle and at least five minutes disconnected each time.
All runs used an isolated Linux container on the Mac.

| Test | Reconnects | Duration | Attach P50 | Attach P95 | Slowest attach |
| --- | ---: | ---: | ---: | ---: | ---: |
| [AppKit SSH](qualification/appkit-ssh-reconnects-b18e5b3.json) | 100 | 48,135.282 s | 343.66 ms | 443.54 ms | 713.90 ms |
| [AppKit SSH at `8acf561`](qualification/appkit-ssh-reconnects-8acf561.json) | 100 | 729.676 s | 314.04 ms | 432.03 ms | 1,201.99 ms |
| [AppKit SSH at `f8ffd84`](qualification/appkit-ssh-reconnects-f8ffd84.json) | 100 | 728.208 s | 292.04 ms | 418.81 ms | 545.40 ms |
| [AppKit SSH at `52ec221`](qualification/appkit-ssh-reconnects-52ec221.json) | 100 | 730.805 s | 319.13 ms | 346.23 ms | 436.22 ms |
| [AppKit SSH at `52ec221`, five minutes away](qualification/appkit-ssh-reconnects-52ec221-long.json) | 100 | 60,125.767 s | 309.04 ms | 350.34 ms | 449.86 ms |
| [AppKit SSH at `3483855`](qualification/appkit-ssh-reconnects-3483855.json) | 100 | 728.202 s | 308.26 ms | 355.67 ms | 797.77 ms |

Attach timing ends when all four snapshots contain the delayed output,
before the follow-up input check. The [reproduction instructions](../CONTRIBUTING.md#optional-qualification-runs)
describe the Docker stdio connection. The timings exclude the disconnected
interval and do not measure WAN performance or visible presentation.
The [report checker](../scripts/check-ssh-reconnects.py) compares host
medians in rounds 11–20 and 91–100. Peaks include all 100 samples.

| Test | Resident KiB | Peak KiB | Descriptors | Peak descriptors |
| --- | ---: | ---: | ---: | ---: |
| AppKit SSH | 105272 → 103160 | 105984 | 17 → 17 | 17 |
| AppKit SSH at `8acf561` | 108536 → 109008 | 109552 | 17 → 17 | 17 |
| AppKit SSH at `f8ffd84` | 108376 → 107384 | 109072 | 17 → 17 | 17 |
| AppKit SSH at `52ec221` | 102392 → 104096 | 104384 | 17 → 17 | 17 |
| AppKit SSH at `52ec221`, five minutes away | 99144 → 104472 | 104768 | 17 → 17 | 17 |
| AppKit SSH at `3483855` | 104344 → 103696 | 106528 | 17 → 17 | 17 |

## SSH permission review and App Intents

| Test | Observed result |
| --- | --- |
| [OpenSSH reconnects on Linux](qualification/workspace-linux-ssh.json) | 100 reconnects, 404 verified outputs and the same 4 shells in 2 tabs. Unanswered requests were cancelled on writer disconnect, control disconnect and deadline expiry. Recovered 2 previous receipts. |
| [Concurrent Linux permission hooks](qualification/workspace-linux-hooks.json) | 5 rounds with 4 simultaneous requests. Recorded 8 allowed replies, 8 denials and 4 cancellations after 1 disconnect. |
| [Linux permission hooks, 20 hours](qualification/workspace-linux-hooks-20h.json) | 9,001 rounds of 4 concurrent requests. Verified 17,642 allowed replies, 17,642 denials and 720 cancellations after 180 disconnects. |
| [Linux permission hooks at 0ae4889, 20 hours](qualification/workspace-linux-hooks-0ae4889.json) | 9,001 rounds of 4 concurrent requests. Verified 17,642 allowed replies, 17,642 denials and 720 cancellations after 180 disconnects. |
| [Linux Claude Code 2.1.346 and Codex 0.177.4](qualification/workspace-linux-clients-100.json) | 100 rounds of 4 concurrent CLI turns. Verified 196 approved writes, 196 denials and 8 cancellations after 2 disconnects. |
| [Linux Claude Code and Codex, 16 hours](qualification/workspace-linux-clients-16h.json) | 321 rounds of 4 concurrent CLI turns. Verified 628 approved writes, 628 denials and 28 cancellations after 7 disconnects. |
| [Linux Claude Code and Codex at 06e7f06](qualification/workspace-linux-clients-06e7f06.json) | 1,000 rounds of 4 concurrent CLI turns. Verified 1,960 approved writes, 1,960 denials and 80 cancellations after 20 disconnects. |
| [AppKit and Linux](../macos/Tests/AkittyKitTests/WorkspaceLinuxTests.swift) | The Mac OpenSSH client connected to Linux through Docker stdio. Both tabs subscribed to output after restoration. The original shell PID survived. Both reclaim and detach withdrew a pending review without sending a decision. |
| [AppKit, App Intents and both CLI clients](qualification/app-intents-ssh-fcdc8de.json) | The same four workspace actions ran with real Linux clients. Linux verified seven turns, including one after reattachment. |

The first Mac test used OpenSSH 10.5p1 and the AkiTTY sources at `3e65c48`.
It called **List AkiTTY Workspace Panes**, **Get AkiTTY Workspace Pane
Status**, **Focus AkiTTY Workspace Pane** and **Attach AkiTTY Workspace**.
It drove both native dialogs, checked that the old reference expired and
verified that the restored panes had review off. The [App Intents checks](SIRI.md#build-and-verification)
cover the rest of the action set and describe separate device tests.

The Linux reconnect and hook tests used real helper processes and synthetic
Claude Code and Codex Bash permission events. They checked the decision
returned to each hook and that the command under review did not run. The
two arguments of `--permission-soak` specify the round count and interval
in seconds. The harness disconnects on round 2 and every 50 rounds thereafter.

Each 20-hour hook run verified 36,004 receipts and the four original
shell PIDs. All 92 retained samples in each run showed 50 descriptors
and 15 threads while attached. Both daemons returned to five descriptors
and two threads. The first run predates support for hooks launched in
a separate Linux session. The repeat at `0ae4889` also checked 36,000 empty replies
on idle review channels. Round starts were 7.956–8.039 seconds apart.

The CLI tests launched the same pinned Linux executables in four
persistent shells on two tabs. Each turn started a fresh client and
used an offline model fixture on loopback. The fixture asked the client
to append one byte to a new file. The tests checked the review, receipt,
CLI result and file for each turn. Each approval produced exactly one
byte. Neither denial nor cancellation produced a file. The clients
exchanged panes each round. The original shell PIDs survived every
disconnect in each run.

In the 100-round run each client completed 98 approved writes, 98 denied
turns and four cancellations in 797.324 seconds. In the 16-hour run each
client completed 314 approved writes, 314 denials and 14 cancellations.
Rounds started three minutes apart. Between rounds the harness checked
that the workspace stayed attached and received 43,520 empty replies on
the four review channels. All 34 retained samples showed 50 descriptors
and 15 threads while attached. The daemon returned to five descriptors
and two threads after ending the workspace.

The 1,000-round test at `06e7f06` took 53,951.192 seconds. Each CLI
completed 980 approved writes, 980 denials and 40 cancellations. Round
starts were 53.99–54.01 seconds apart. The test checked 35,964 empty replies
on idle review channels. The 101 retained samples each had 50 descriptors
and 15 threads. The daemon ended with five descriptors and two threads.
The Linux helper digest matches the separate [AppKit SSH test](#appkit-recovery-after-ssh-interruptions).

The second Mac test used the same OpenSSH and CLI versions with AkiTTY
at `fcdc8de`. The test called Swift actions directly and chose responses
on native sheets. It checked that reading the background pane's status
left the current request and focus unchanged. Both clients received one
approval and one denial. Human reclaim interrupted a Claude Code request
and detach interrupted a Codex request. After using **Attach AkiTTY
Workspace** and confirming both dialogs, Codex used its own policy with review
off. Only the two approved turns wrote a file. Linux checked all seven
results independently. We repeated both Mac tests at `85e7c47` after the
notification memory fix. The Linux report matched the earlier result,
including the CLI executable digests and all seven turns. These tests
do not exercise system action discovery or spoken Siri recognition.

The noninteractive clients made their own execution decisions. These
results cover the pinned versions and settings on loopback. A live model
service, interactive fallback, a separate host, a lossy network and
sleep or wake still require separate trials.

## Reproduce the short runs

Use Rust 1.100.1 and the locked workspace dependencies. Build the
appropriate helper for the platform and run from the repository root.
The Linux SSH image and Mac integration script are described in
[Contributing](../CONTRIBUTING.md#optional-qualification-runs).

```sh
cargo build --release --locked -p akitty-core --bin akitty-workspace
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --cycles 100 --seconds 2 --interval 0.25 --reattach-every 1
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --cycles 100 --seconds 6 --interval 0.5 --reattach-every 3
python3 scripts/workspace-soak.py --workspaces 4 --panes 8 --cycles 100 --seconds 6 --interval 0.5 --reattach-every 3
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --cycles 50 --seconds 10 --interval 0.25 --reattach-every 5
python3 scripts/qualify-workspace-tools.py --tools vim --rounds 1000 --detached-seconds 0
python3 scripts/qualify-workspace-tools.py --tools vim nvim tmux --rounds 1000 --detached-seconds 0
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" --workspaces 4 --panes 8 --seconds 12 --interval 0.5 --reattach-every 3
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" --workspaces 2 --panes 4 --cycles 2 --seconds 4 --interval 0.25 --reattach-every 3
docker run --init --rm --network none akitty-workspace-check
docker run --init --rm --network none akitty-workspace-check --permission-soak 5 1
docker run -i --init --rm --network none --user akittycheck --pids-limit 8 --entrypoint python3 akitty-workspace-check -IB - <scripts/test-workspace-startup.py
scripts/test-workspace-agent-hooks.sh --rounds 100 --interval 8
scripts/test-workspace-ssh-mac.sh
scripts/test-workspace-ssh-mac.sh --agents
scripts/test-workspace-ssh-mac.sh --reconnects 100 6
scripts/test-workspace-ssh-mac.sh --reconnects 100 600
# From a clean release build at the measured revision
scripts/test-app-intents.sh --check-release --check-interruptions 100 8
```

The time buckets run from submitting input to reading the expected
snapshot. They include other panes sharing the workspace data connection.
They exclude rendering and should not be compared with application PTY
throughput or keyboard-to-screen latency.

## Reproduce the longer runs

Use the revisions below to repeat the recorded checks. The current editor
harness also checks resize signals during the longer test. For the
immediate editor runs use `--detached-seconds 0`. The first command uses
the Mac app bundle. The second uses the release helper on Linux.

```sh
python3 scripts/qualify-workspace-tools.py --helper build/Akitty.app/Contents/MacOS/akitty-workspace --tools vim --rounds 1000 --detached-seconds 60
python3 scripts/qualify-workspace-tools.py --tools vim nvim tmux --rounds 1000 --detached-seconds 60
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --seconds 3600 --cycles 20 --interval 2 --reattach-every 20
python3 scripts/workspace-soak.py --workspaces 32 --panes 1 --seconds 3600 --cycles 20 --interval 3 --reattach-every 40
python3 scripts/workspace-soak.py --workspaces 32 --panes 1 --seconds 79200 --interval 3 --reattach-every 40
python3 scripts/workspace-soak.py --workspaces 4 --panes 8 --seconds 81000 --interval 2 --reattach-every 20
python3 scripts/workspace-soak.py --workspaces 4 --panes 8 --seconds 82080 --interval 2 --reattach-every 20
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --seconds 72000 --interval 3 --reattach-every 5
python3 scripts/workspace-soak.py --workspaces 4 --panes 8 --seconds 720 --cycles 100 --interval 2 --reattach-every 10
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" --workspaces 4 --panes 8 --seconds 68400 --interval 12 --reattach-every 5
docker run --init --rm --network none akitty-workspace-check --permission-soak 9001 8
scripts/test-workspace-agent-hooks.sh --rounds 321 --interval 180
scripts/test-workspace-agent-hooks.sh --rounds 1000 --interval 54
scripts/build-app.sh release
scripts/test-app-intents.sh --check-release --soak-muse 54000 "$(command -v muse)"
scripts/test-app-intents.sh --check-release --soak-muse 3600 "$(command -v muse)"
scripts/test-app-intents.sh --check-release --soak-muse 75600 "$(command -v muse)"
```

### Review a 72-hour run

Use a fresh private daemon for each run. The examples below reproduce
the layouts and schedules at `ed62246`. For the other revisions, use the
workspaces and panes from the [schedule table](#three-days-with-the-original-32-shells)
with the same interval and reattachment frequency for each system.

```sh
python3 scripts/workspace-soak.py --workspaces 32 --panes 1 --seconds 259200 --interval 4 --reattach-every 15 --verify-overlap > build/single.json
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --seconds 259200 --interval 3 --reattach-every 10 --verify-overlap > build/grouped.json
scripts/test-app-intents.sh --check-release --check-stacks 1200 8 216 > build/stacks.json
python3 scripts/check-workspace-duration.py build/grouped.json
```

Run the last command on each report. The shell tests require 72 hours
of common coverage. Each worker reattaches after the initial detach
and once every 15 or 10 batches, respectively. The AppKit test holds
the views open for 216 seconds in each of 1,200 rounds. Mounting,
releasing and checking the views add to the total duration. All three
workloads require the original shells to survive. A missing marker,
changed PID, incorrect layout or early exit fails the corresponding run.

The following review rules were set before completing the long runs.

- Split the first 72 hours into twelve six-hour blocks. Keep the first
  day in the report. Use elapsed time since the daemon baseline for
  shell samples. For AppKit each block includes 100 complete holds, so
  time between holds never excludes the final rounds. Check sampling
  gaps using elapsed time in both cases. Compare each process separately.
  AppKit has two series for each process, one
  just before detaching and one after releasing the views. The shell
  harness samples at about 30-second intervals without synchronizing to
  reattachments, so its series can include reconnects.
- Compare the median for hours 24–30 with the median for hours 66–72.
  Flag RSS growth above 10% and any increase in the median descriptor
  or thread count. Also flag a rise in at least six of the seven changes
  between consecutive medians from hour 24 onward. Inspect peaks and
  early growth separately. Keep the existing round-based AppKit checks.
- A missing block invalidates the comparison. Flag a block with under
  90% of its nominal sample count, any sampling gap longer than three
  periods, and a maximum shell send gap above five input intervals.
  The maximum send gap includes startup and reattachment. The separate
  startup interval is a lower bound on the first gap. The report cannot
  tell whether a long first gap was followed by another long gap.
- Check descriptors against the original count. The first PTY
  starts one [process-wide child reaper](../crates/akitty-agent-core/src/child.rs).
  Retain both cleanup readings. A daemon starting with a single thread
  may retain a second one. Flag any additional threads. The harness
  also checks that all child processes exited. Both harnesses stop
  without a passing report if descriptors stay above baseline or the
  helper retains more than one extra thread. The AppKit checker rejects
  a report claiming success with either condition.

For a valid report, the checker prints the medians and names each
list that needs review. The top-level `assessment` is `inspect` and
the command exits unsuccessfully when either list has entries. Read
`flags` for time windows, send gaps and cleanup. Read `remount.flags`
for the separate AppKit comparison by round. That check uses detached
readings and can identify growth that stopped before hour 24. Inspect
early changes while mounted in the six-hour medians. A single run
cannot establish the cause of growth or quantify run-to-run variance.

## Build identities

Use the helper source and harness revisions below for historical comparisons.
Rebuilding with another toolchain or signing a bundle can change the digest.

| Runs | Helper source | Harness | Helper SHA-256 |
| --- | --- | --- | --- |
| AppKit SSH interruptions | `b18e5b3` | `b18e5b3` | `afab5927a05682ff6979b8db7fca0f45b7e466999930db29393161c7b0ea18d2` |
| Linux CLI clients, 1,000 rounds | `06e7f06` | `06e7f06` | `afab5927a05682ff6979b8db7fca0f45b7e466999930db29393161c7b0ea18d2` |
| Linux continuous run, eight workspaces | `e74733e` | `e74733e` | `3a859c6afa551a70e86f816e877ccfb49b054592cb6985992490537197828ee8` |
| Mac short shell cycles and continuous run | `33aff22` | `fcd7402` | `24e2c4d866015019461b06686f0892a288b79a0a48b312b63604d99b6e2b542f` |
| Mac hourly cycles | `fbb64ec` | `fcd7402` | `a83e2079ccf2ba65f3bc94c26e747509a0b2a834a5995d1fb0dec97c579091d0` |
| Swift App Intents and Muse, 15 hours | `beece34` | `beece34` | `48194ef0dee5de947e9ca472a2d068380e4bba93181f6907e980e14cd5e7baa6` |
| Swift App Intents and Muse, 1 hour | `7194aee` | `7194aee` | `48194ef0dee5de947e9ca472a2d068380e4bba93181f6907e980e14cd5e7baa6` |
| Swift App Intents and Muse, 21 hours | `13d6a30` | `13d6a30` | `36ce709a585dea325c07cdddd7326b7874c22c18c3ca8c404ff4cd133e940a86` |
| Linux hourly cycles | `fbb64ec` | `fcd7402` | `7e202cbf832f58c3dd6113975d57dbd182366acda25253d0839fa005cca7f5a1` |
| Linux continuous run | `46409d1` | `46409d1` | `b17a41acd732a0db1bb725153384fdce4795a62f3b7c0337d402537216277b70` |
| Mac Vim and Muse | `3d0b429` | `552bfe3` for Vim and the two-cycle run, `4e945f0` for 32 agents | `b40343e02b30c10465cf2a25c26052271af36b58d18f00d61d4fffc40a66f7c9` |
| Linux editors, SSH and permission hooks | `3d0b429` | `552bfe3` for immediate reattachment and `0a539428` for one-minute absences, both with `fcd7402` soak utilities. `3e65c48` for SSH and hooks | `8fde8430c041dbf41dccb8fec8f6620b0b9b680e666fc5e070b1d26cdaf68790` |
| Linux hooks, 20 hours | `0b40c33` | `0b40c33` | `9212c858046905f84fe3602e20f26ecb2d251b95ddbe982419411fb264de3a6b` |
| Linux CLI clients | `3e80323` | `1f892d3` for 100 rounds and `710a1d1` for 16 hours | `8b9de096ab1f1228b2904060e51df5ddaea733b4999633c60d1401b26e4186d3` |
| Mac cycles and Vim, 18 December | `bc36199` | `bc36199` | `49f81f1ac6fe6996b69e9063b97bc781e6fd46baae2b4b6e3774675594d09846` |
| Linux editors, SSH, permission hooks and CLI clients, 18 December | `0ae4889` | `0ae4889` | `c0d5c5988cb42d3f627859d17d2e61fdb94a65e39538ec0d2128a7a12a773be6` |
| Mac packaged helper cycles and repeated host interruptions | `e74733e` | `e74733e` | `46a153dae68a1c89b58c413b8abdb82c3bba3ab79ee0556e8983031cc8bce633` |
| Mac repeated host interruptions after reconnect changes | `19f1522` | `19f1522` | `ec1d9f6b2b636fad8a3e3160d05fbb6ecdb895cf84dc7b518d870bb0198f4684` |
| Linux continuous run, 72 hours | `ed62246` | `ed62246` | `24411705e80b671fbc8e712186c8b8d1e361e1b7aaff76275fba62490c954b79` |
| Mac continuous run, 72 hours and repeated host interruptions after frame I/O changes | `ed62246` | `ed62246` | `384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd` |
| Mac host interruptions with the signing refusal checks | `e034fb3` | `e034fb3` | `384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd` |
| Mac host interruptions after the PTY cleanup change, including a 72-hour run | `10e7a69` | `10e7a69` | `fb9aa65bcc2aac97f8d1cd107e92899cd431a0ae57aefe8ac7fc557deaf0aeab` |
| Linux shell cycles after the PTY cleanup change, including a 72-hour run | `10e7a69` | `10e7a69` | `5c118cf03c0ed5bfbfed8352f7d1c05c3fdfcf4530f1ca7ed759cae23ca3c8e2` |
| Mac packaged helper cycles and host interruptions, including a 72-hour run | `8acf561` | `8acf561` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Linux shell cycles after paced shutdown | `2b453d0` | `2b453d0` | `e6f4bc81a30472cd53ae52e68e72f92e66fee1afdc43f5c04248bb700b30c2e9` |
| Mac AppKit fixture interruptions before distribution signing | `3483855` | `3483855` | `80562cc3a85bf93ac61515fbdf3b26a2040161cbeb016c3721f78140c3e9b459` |
| Linux container helper for AppKit SSH reconnects and the 11-hour run | `3483855` | `3483855` | `192d571fa6f697c1d0242659fc6f48205816062bf85fd4bc3192b04d270ca66a` |
| Mac helper in the signed 2.8.0 ZIP | `3483855` | `3483855` | `9f81fa5dc30150ee7e9b6b6c3d365d2f9607cf4efef19492bfffce2ed61eeb90` |
| Mac packaged helper cycles and host interruptions after paced shutdown | `2b453d0` | `2b453d0` | `0af536554fda87760b57178662aff3a79fb7cef7b263ca96f324309be6d8bf62` |
| Mac host interruptions and display changes | `25ee3b2` | `25ee3b2` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Mac host interruptions after the window close change | `8f40f57` | `8f40f57` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Mac editor reattachments, immediate and one minute | `52ec221` | `52ec221` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Linux editor reattachments, immediate and one minute | `8acf561` | `52ec221` | `55d3da23f6447d3fa95aeee28052613e7bf40d1283645a756f0694cb4e718581` |
| Mac editors with measured waits | `52ec221` | `76996e6` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Linux editors with measured waits | `8acf561` | `76996e6` | `55d3da23f6447d3fa95aeee28052613e7bf40d1283645a756f0694cb4e718581` |
| Mac host interruptions after relay cleanup | `f8ffd84` | `f8ffd84` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Mac host interruptions after status overlay changes | `52ec221` | `52ec221` | `5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2` |
| Linux shell cycles and SSH interruptions, including a 72-hour run | `8acf561` | `8acf561` | `55d3da23f6447d3fa95aeee28052613e7bf40d1283645a756f0694cb4e718581` |
