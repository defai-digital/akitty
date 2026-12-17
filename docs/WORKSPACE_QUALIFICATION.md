# Persistent workspace qualification

These are development runs on 17 December 2026 UTC. The Mac was an Apple
M3 Max running macOS 27.2.1. The Mac reports identify the Darwin kernel
release as 27.2.0. Linux ran in ARM64 containers. Each test started a
private daemon and used live PTYs.
The [instructions](../CONTRIBUTING.md#optional-qualification-runs) explain
how to repeat the tests. Each linked JSON file retains all reported samples.
Run `python3 scripts/test_workspace_reports.py` to cross-check links, helper
digests, sample counts, cycle boundaries and receipts without opening a
terminal or contacting a provider. These checks validate internal consistency.
Process identity, file contents and the absence of leftover children are
runtime assertions in the harnesses. They cannot be reconstructed from
the summary counts.

## Reattachment and resource recovery

| Test | Load | Observed result |
| --- | --- | --- |
| [macOS shell cycles](qualification/workspace-macos-churn.json) | 8 workspaces × 4 panes, 50 cycles on one daemon | 1,600 PTYs created and ended, 62,076 output checks and 2,803 reattachments in 523.65 s |
| [macOS, 20 hours](qualification/workspace-macos-cycles-20h.json) | 8 workspaces × 4 panes, 20 cycles on one daemon | 640 PTYs created and ended, 1,146,496 output checks and 14,240 reattachments in 72,038.278 s |
| [Linux, 20 hours](qualification/workspace-linux-cycles-20h.json) | 32 workspaces × 1 pane, 20 cycles on one daemon | 640 PTYs created and ended, 767,328 output checks and 18,560 reattachments in 72,047.64 s |
| [macOS Vim 9.1](qualification/workspace-macos-vim.json) | Vim and a shell in one tab | 1,000 reattachments, 1,000 file checks, 2,000 grid checks and 1,000 shell resize signals |
| [Linux editors and tmux](qualification/workspace-linux-editors.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell across two tabs | 1,000 reattachments, 2,000 file checks, 4,000 grid checks and 2,000 resize signals across the shell and tmux panes |
| [Linux editors and tmux, one minute away per round](qualification/workspace-linux-editors-1000.json) | The same versions and layout, detached for 60 s each time | 1,000 reattachments, 2,000 file checks and 4,000 grid checks in 60,022.586 s |

Each shell cycle test sent a different marker to each pane, waited for
notifications and checked the resulting snapshots and process IDs. Every
cycle had to end with no children or remaining workspaces.

In the two 20-hour tests, the harness closed all 32 PTYs after each
hour and reused the daemon. All 40 cycle boundaries showed five descriptors
and two threads. On macOS the daemon reached a sampled peak of 46,480 KiB
resident and finished at 34,320 KiB. On Linux it peaked at 35,984 KiB
and finished at 15,092 KiB. One Linux output check took over one second
and at most 2.5 seconds. The timing buckets cannot identify its cause.
These tests used scripted shells on the same Mac with other tests running.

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

## Concurrent agent sessions

| Run | Simultaneous Muse Code processes | Verified ACP responses on screen | Reattachments | Clean exits |
| --- | ---: | ---: | ---: | ---: |
| [Four workspaces with eight panes each](qualification/workspace-macos-muse-32.json) | 32 | 704 | 28 | 32 |
| [Two cycles of two workspaces with four panes each](qualification/workspace-macos-muse-smoke.json) | 8 | 208 | 16 | 16 |

The 32-process run lasted 85.276 s including startup and shutdown. The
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

## SSH permission review and App Intents

| Test | Observed result |
| --- | --- |
| [OpenSSH reconnects on Linux](qualification/workspace-linux-ssh.json) | 100 reconnects, 404 verified outputs and the same 4 shells in 2 tabs. Unanswered requests were cancelled on writer disconnect, control disconnect and deadline expiry. Recovered 2 previous receipts. |
| [Concurrent Linux permission hooks](qualification/workspace-linux-hooks.json) | 5 rounds with 4 simultaneous requests. Recorded 8 allowed replies, 8 denials and 4 cancellations after 1 disconnect. |
| [Linux Claude Code 2.1.346 and Codex 0.177.4](qualification/workspace-linux-clients-100.json) | 100 rounds of 4 concurrent CLI turns. Verified 196 approved writes, 196 denials and 8 cancellations after 2 disconnects. |
| [Linux Claude Code and Codex, 16 hours](qualification/workspace-linux-clients-16h.json) | 321 rounds of 4 concurrent CLI turns. Verified 628 approved writes, 628 denials and 28 cancellations after 7 disconnects. |
| [AppKit and Linux](../macos/Tests/AkittyKitTests/WorkspaceLinuxTests.swift) | The Mac OpenSSH client connected to Linux through Docker stdio. Both tabs subscribed to output after restoration. The original shell PID survived. Both reclaim and detach withdrew a pending review without sending a decision. |
| [AppKit, App Intents and both CLI clients](qualification/app-intents-ssh-fcdc8de.json) | The same four workspace actions ran with real Linux clients. Linux verified seven turns, including one after reattachment. |

The first Mac test used OpenSSH 10.5p1 and the AkiTTY sources at `3e65c48`.
It called **List AkiTTY Workspace Panes**, **Get AkiTTY Workspace Pane
Status**, **Focus AkiTTY Workspace Pane** and **Attach AkiTTY Workspace**.
It drove both native dialogs, checked that the old reference expired and
verified that the restored panes had review off. The [App Intents checks](SIRI.md#build-and-verification)
cover the rest of the action set and describe separate device tests.

The first two Linux tests used real helper processes and synthetic Claude Code and
Codex Bash permission events. They checked the decision returned to the
hook and that the command under review did not run. The two arguments of
`--permission-soak` specify the round count and interval in seconds. The
harness disconnects on round 2 and every 50 rounds thereafter.

Both CLI tests launched the same pinned Linux executables in four
persistent shells on two tabs. Each turn started a fresh client and
used an offline model fixture on loopback. The fixture asked the client
to append one byte to a new file. The tests checked the review, receipt,
CLI result and file for each turn. Each approval produced exactly one
byte. Neither denial nor cancellation produced a file. The clients
exchanged panes each round. The original shell PIDs survived every
disconnect in both runs.

In the 100-round run each client completed 98 approved writes, 98 denied
turns and four cancellations in 797.324 seconds. In the 16-hour run each
client completed 314 approved writes, 314 denials and 14 cancellations.
Rounds started three minutes apart. Between rounds the harness checked
that the workspace stayed attached and received 43,520 empty replies on
the four review channels. All 34 retained samples showed 50 descriptors
and 15 threads while attached. The daemon returned to five descriptors
and two threads after ending the workspace.

The second Mac test used the same OpenSSH and CLI versions with AkiTTY
at `fcdc8de`. The test called Swift actions directly and chose responses
on native sheets. It checked that reading the background pane's status
left the current request and focus unchanged. Both clients received one
approval and one denial. Human reclaim interrupted a Claude Code request
and detach interrupted a Codex request. After using **Attach AkiTTY
Workspace** and confirming both dialogs, Codex used its own policy with review
off. Only the two approved turns wrote a file. Linux checked all seven
results independently. This test does not exercise system action discovery
or spoken Siri recognition.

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
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --cycles 50 --seconds 10 --interval 0.25 --reattach-every 5
python3 scripts/qualify-workspace-tools.py --tools vim --rounds 1000 --detached-seconds 0
python3 scripts/qualify-workspace-tools.py --tools vim nvim tmux --rounds 1000 --detached-seconds 0
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" --workspaces 4 --panes 8 --seconds 12 --interval 0.5 --reattach-every 3
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" --workspaces 2 --panes 4 --cycles 2 --seconds 4 --interval 0.25 --reattach-every 3
docker run --init --rm --network none akitty-workspace-check
docker run --init --rm --network none akitty-workspace-check --permission-soak 5 1
scripts/test-workspace-agent-hooks.sh --rounds 100 --interval 8
scripts/test-workspace-ssh-mac.sh
scripts/test-workspace-ssh-mac.sh --agents
```

The time buckets run from submitting input to reading the expected
snapshot. They include other panes sharing the workspace data connection.
They exclude rendering and should not be compared with application PTY
throughput or keyboard-to-screen latency.

## Reproduce the longer runs

Use the revisions below to repeat the recorded checks. The current editor
harness also checks resize signals during the longer test.

```sh
python3 scripts/qualify-workspace-tools.py --tools vim nvim tmux --rounds 1000 --detached-seconds 60
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --seconds 3600 --cycles 20 --interval 2 --reattach-every 20
python3 scripts/workspace-soak.py --workspaces 32 --panes 1 --seconds 3600 --cycles 20 --interval 3 --reattach-every 40
scripts/test-workspace-agent-hooks.sh --rounds 321 --interval 180
```

## Build identities

Use the helper source and harness revisions below for historical comparisons.
Rebuilding with another toolchain or signing a bundle can change the digest.

| Runs | Helper source | Harness | Helper SHA-256 |
| --- | --- | --- | --- |
| Mac shell cycles | `33aff22` | `fcd7402` | `24e2c4d866015019461b06686f0892a288b79a0a48b312b63604d99b6e2b542f` |
| Mac hourly cycles | `fbb64ec` | `fcd7402` | `a83e2079ccf2ba65f3bc94c26e747509a0b2a834a5995d1fb0dec97c579091d0` |
| Linux hourly cycles | `fbb64ec` | `fcd7402` | `7e202cbf832f58c3dd6113975d57dbd182366acda25253d0839fa005cca7f5a1` |
| Mac Vim and Muse | `3d0b429` | `552bfe3` for Vim and the two-cycle run, `4e945f0` for 32 agents | `b40343e02b30c10465cf2a25c26052271af36b58d18f00d61d4fffc40a66f7c9` |
| Linux editors, SSH and permission hooks | `3d0b429` | `552bfe3` for immediate reattachment and `0a539428` for one-minute absences, both with `fcd7402` soak utilities. `3e65c48` for SSH and hooks | `8fde8430c041dbf41dccb8fec8f6620b0b9b680e666fc5e070b1d26cdaf68790` |
| Linux CLI clients | `3e80323` | `1f892d3` for 100 rounds and `710a1d1` for 16 hours | `8b9de096ab1f1228b2904060e51df5ddaea733b4999633c60d1401b26e4186d3` |
