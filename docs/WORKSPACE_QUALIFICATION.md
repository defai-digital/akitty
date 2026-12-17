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
| [macOS Vim 9.1](qualification/workspace-macos-vim.json) | Vim and a shell in one tab | 1,000 reattachments, 1,000 file checks, 2,000 grid checks and 1,000 shell resize signals |
| [Linux editors and tmux](qualification/workspace-linux-editors.json) | Vim 9.0, Neovim 0.7.2, tmux 3.3a and a shell across two tabs | 1,000 reattachments, 2,000 file checks, 4,000 grid checks and 2,000 resize signals across the shell and tmux panes |

The shell cycle test sent a different marker to each pane, waited for
notifications and checked the resulting snapshots and process IDs. It
required every cycle to end with no children or remaining workspaces.
The daemon started at 5,984 KiB resident, reached a sampled peak of
45,824 KiB and ended each of cycles 40–50 at 43,904 KiB. All
50 cycle boundaries showed five descriptors and two threads. The daemon
retained memory after shutdown of the shells. These measurements alone
cannot rule out a slower leak.

The soak harness samples the daemon about every five seconds and tracks
each field's maximum in `daemon_peak`. It saves time series entries about
every 30 seconds in `daemon_samples` and records settled values separately.
The peak can exceed any value in the coarser series. The SSH hook harness
samples after each round and retains the first, every hundredth and last.

The interactive tests detached and immediately reattached, alternating
86 × 24 and 112 × 36. They compared layout and program identity, checked
the actual grid size and read back the exact file bytes after each edit
containing Chinese text. The shell and tmux checks required a resize signal
as well as the new dimensions. All programs had to exit successfully.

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
| [AppKit and Linux](../macos/Tests/AkittyKitTests/WorkspaceLinuxTests.swift) | The Mac OpenSSH client connected to Linux through Docker stdio. Both tabs subscribed to output after restoration. The original shell PID survived. Both reclaim and detach withdrew a pending review without sending a decision. |

The Mac test used OpenSSH 10.5p1 and the AkiTTY sources at `3e65c48`.
It called **List AkiTTY Workspace Panes**, **Get AkiTTY Workspace Pane
Status**, **Focus AkiTTY Workspace Pane** and **Attach AkiTTY Workspace**.
It drove both native dialogs, checked that the old reference expired and
verified that the restored panes had review off. The [App Intents checks](SIRI.md#build-and-verification)
cover the rest of the action set and describe separate device tests.

The hook tests used real helper processes and synthetic Claude Code and
Codex Bash permission events. They checked the decision returned to the
hook and that the command under review did not run. The two arguments of
`--permission-soak` specify the round count and interval in seconds. The
harness disconnects on round 2 and every 50 rounds thereafter. A real agent makes
its own execution decision. These fixtures do not establish behavior on
a separate host, over a lossy network or across sleep and wake.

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
scripts/test-workspace-ssh-mac.sh
```

The time buckets run from submitting input to reading the expected
snapshot. They include other panes sharing the workspace data connection.
They exclude rendering and should not be compared with application PTY
throughput or keyboard-to-screen latency.

## Build identities

Use the helper source and harness revisions below for historical comparisons.
Rebuilding with another toolchain or signing a bundle can change the digest.

| Runs | Helper source | Harness | Helper SHA-256 |
| --- | --- | --- | --- |
| Mac shell cycles | `33aff22` | `fcd7402` | `24e2c4d866015019461b06686f0892a288b79a0a48b312b63604d99b6e2b542f` |
| Mac Vim and Muse | `3d0b429` | `552bfe3` for Vim and the two-cycle run, `4e945f0` for 32 agents | `b40343e02b30c10465cf2a25c26052271af36b58d18f00d61d4fffc40a66f7c9` |
| Linux editors, SSH and permission hooks | `3d0b429` | `552bfe3` for editors with the `fcd7402` soak utilities, `3e65c48` for SSH and hooks | `8fde8430c041dbf41dccb8fec8f6620b0b9b680e666fc5e070b1d26cdaf68790` |
