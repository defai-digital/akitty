# Contributing to AkiTTY

Start with the [architecture](docs/ARCHITECTURE.md), [native ABI](docs/ABI.md), and
[Web provenance](packages/akitty-web/PROVENANCE.md). They define component
ownership and compatibility requirements. The native app requires Apple Silicon
and macOS 27.3 or later; the Web terminal has its own browser and host boundaries.

## Repository map

| Path | Responsibility |
| --- | --- |
| `crates/akitty-vt/` | Shared Rust parser, terminal state, screens, keyboard encoding, and WASM exports. No PTY, filesystem, UI, or wall clock. |
| `crates/akitty-agent-core/` | Shared agent protocols, command authority, shell observations, program chrome/status, and Unix child cleanup. Hosts create PTYs and perform I/O. |
| `crates/akitty-core/` | Native session registry, PTY workers, snapshots, graphics, command-palette ranking, and versioned C ABI. Composes the two crates above. |
| `include/` | Public native C header. `macos/Bridge/` contains its verified mirror and Swift module map. |
| `macos/` | Swift package, app metadata, entitlements, native UI, agent client, and MCP bridge. |
| `packages/akitty-web/` | Private source package: browser canvas terminal over the shared VT engine compiled to WASM. The embedding host owns the PTY. |
| `packages/akitty-sdk/` | Separately versioned program-integration SDK and host output queue. |
| `distribution/` | Read-only download gateway and its tests. Deployment is separate from app packaging. |
| `scripts/` | Build, verification, ABI smoke tests, installer, provenance, and release tooling with their tests. |
| `benchmarks/` | Workload definitions, recorded baseline, and measurement instructions. |
| `docs/` | [Documentation index](docs/README.md), current guides and contracts, versioned release notes in `releases/`, and historical engineering notes in `archive/`. |
| `assets/` | Brand artwork and icon sources. |
| `third_party/` | License notices and engine/protocol provenance; not vendored terminal implementations. |

Within `macos/Sources/`, `Akitty` is the app entry point, `AkittyKit` owns the
native implementation, `AgentIPC` owns the local transport, `AkittyAgent` is the
command-line client, and `AkittyMCP` adapts it to MCP. Their tests live under
`macos/Tests/`.

Within `macos/Sources/AkittyKit/`, organize files by responsibility.

- `Application/` owns app lifecycle, menus, windows, panes, tabs, Find, the command palette, and persistent workspaces.
- `Agents/` owns native agent integration, approvals, Overview, event history, and conversation restore.
- `Rendering/` owns glyphs, frame pacing, damage tracking, the Metal atlas, and the software renderer.
- Top-level files hold the terminal view, the Rust bridge, preferences, profiles,
  window layouts, the Quick Terminal, drops, the default-terminal handler, Siri
  intents, Kitty keyboard encoding, and update control.

Keep each type together so its private state stays private. These folders share
one Swift target. Keep packaged files in `Resources/`.

## Dependencies and package management

The native dependency direction is Swift → C ABI → `akitty-core` → `akitty-vt`
and `akitty-agent-core`. The Web frontend uses only the VT engine's WASM boundary;
it does not inherit native approval, IPC, or PTY services. Keep the program SDK
independent of the app UI and terminal renderer.

Use **npm** for all JavaScript packages. The root, Web, and SDK packages have
separate `package-lock.json` files and installations; they are not an npm
workspace. `pnpm-workspace.yaml` only denies esbuild install scripts for incidental
pnpm use; it is not an alternative dependency lock or build workflow.

Rust uses the root Cargo workspace and `Cargo.lock`, with Rust 1.101.0 pinned in
`rust-toolchain.toml`. Swift dependencies are resolved in `macos/Package.resolved`.
Preserve these locks and use the repository scripts to select the toolchain.

## Build and test

Use Node 22.18 or later and the Xcode 27.3 toolchain for the native app. From the
repository root, the complete required gate is:

```sh
scripts/verify.sh
scripts/build-app.sh release
```

The gate builds and tests Rust, checks Clippy, validates the native ABI and WASM,
runs a benchmark smoke check, tests the native palette and SDK, runs Web unit and
real-browser tests, runs Swift and shell/IPC tests, and audits release tooling and
public files. It installs npm dependencies with `npm ci --ignore-scripts`.
Window-heavy Swift suites run in batches of up to 24 cases so a stalled
AppKit animation cannot delay cleanup in another batch. The gate checks
each batch against the identifiers in the built test bundle. The live
agent and Linux SSH tests use separate opt-in fixtures. Each system
accessibility audit runs in its own process at the end. On a Mac
with Accessibility permission, leave the desktop unlocked for these tests
so macOS can expose the test windows to the system accessibility API.
If the API cannot find a window, the gate runs the remaining audits and
reports the missing window as a failure.
The `xcode-27` image can provide the 27.3 SDK on macOS 27.0–27.2. On those
hosts CI targets 27.0 for XCTest and the private App Intents fixture so Swift
can check API availability at runtime. Packaging always targets 27.3.
Run the full gate and both intent checks on macOS 27.3 or later before release
to exercise the Siri tool conformances on a supported system.

The macOS CI job also runs `scripts/test-app-intents.sh --check-host`.
This uses the private test app's own windows and a temporary shell to call
all 16 Swift App Intents. It also checks history after relaunch and
recovers three live shells after abrupt exit. After packaging, CI runs
`scripts/test-app-intents.sh --check-release` in the same checkout to
compare the packaged metadata with an optimized test host and exercise
the packaged workspace helper. For an optional check against an extracted
v2.7.3 bundle, follow the
[App Intents instructions](docs/SIRI.md#test-app-intents-in-a-private-app).
These tests leave the installed AkiTTY app alone.

For a shorter development loop, run the commands for the component being changed;
the complete gate still applies before merging.

| Component | Focused commands from the repository root |
| --- | --- |
| Native Rust | `cargo build --workspace --locked`; `cargo test --workspace --locked` |
| Rust lint | `cargo clippy --workspace --all-targets --locked -- -D warnings` |
| Swift | Build Rust first, then `swift test --package-path macos`. Set `AKITTY_RUST_LIB_DIR` when using a different Rust library directory. |
| Gateway tooling | `npm ci --ignore-scripts`; `npm run build`; `npm test` |
| Web | `npm ci --ignore-scripts --prefix packages/akitty-web`; `npm --prefix packages/akitty-web run type-check`; `npm --prefix packages/akitty-web test` |
| Web browsers | `npm --prefix packages/akitty-web exec -- playwright install chromium firefox webkit`; `npm --prefix packages/akitty-web run test:browser` |
| Program SDK | `npm ci --ignore-scripts --prefix packages/akitty-sdk`; `npm --prefix packages/akitty-sdk test` |

Rust unit tests stay next to the implementation; cross-boundary native cases live
in `crates/akitty-core/tests/`, and shared VT contracts in `crates/akitty-vt/tests/`.
Web unit tests are colocated in `lib/`; `browser/` contains Playwright fixtures and
specs. Web test setup and its legacy Bun API shim live in `test/`. Root SDK and
gateway tests use Node's test runner. Preserve historical test notices.

### Optional qualification runs

These runs are not part of the gate. Use them when changing PTY lifecycle,
hot paths, sleep/wake handling, agent integrations, or Remote Control.

| Check | Command |
| --- | --- |
| Longer PTY soak (800 sessions; checks descriptors, threads, and RSS settle) | `AKITTY_STRESS_ROUNDS=100 cargo test --locked -p akitty-core --test lifecycle_stress -- --nocapture` |
| Headless feed and snapshot timing probe | `cargo test --release --locked -p akitty-core --test hotpath_probe -- --ignored --nocapture` |
| [Manual system sleep and wake](#check-system-sleep-and-wake) | `AKITTY_SLEEP_WAKE_MANUAL=1 swift test --package-path macos --filter SleepWakeTests/testManualSystemSleepWakePreservesSession` |
| Installed Claude Code, Codex, and AX Code | `AKITTY_LIVE_AGENTS=1 AKITTY_LIVE_AXCODE_MODEL=<model> swift test --package-path macos --filter AgentLiveTests` |
| Three offline clients and two Mac shells in one local project | `scripts/test-workspace-project.sh` |
| Interrupt the first AppKit host during the same project run | `scripts/test-workspace-project.sh --interrupt` |
| Upgrade an earlier multi-pane development host with opt-in review history | `scripts/test-app-intents.sh --check-archive-upgrade` |
| Live MCP clients (contacts model providers) | `AKITTY_MCP_LIVE_CLI=grok,muse swift test --package-path macos --filter MCPIntegrationTests` |
| Remote Control through a real Cloudflare quick tunnel (needs `cloudflared` on `PATH`) | `bash scripts/build-remote-client.sh build/remote/remote.js && cp macos/Sources/AkittyKit/Resources/remote/index.html build/remote/ && AKITTY_REMOTE_LIVE=1 AKITTY_REMOTE_ASSETS=$PWD/build/remote swift test --package-path macos --filter RemoteLiveTunnelTests` |
| The same with the phone page in mobile WebKit | Add `AKITTY_REMOTE_LIVE_DIR=<empty dir>` and run `node scripts/remote-live-browser.mjs <same dir>` alongside it |
| Other bash or zsh builds | `AKITTY_TEST_BASH=/path/to/bash AKITTY_TEST_ZSH=/path/to/zsh python3 scripts/test_shell_integration.py` |
| Installed Kitty graphics clients | `cargo test --locked --test real_tools -- --ignored --test-threads=1 --nocapture` |
| Native/WASM engine benchmark | See [benchmarks](benchmarks/README.md). |
| Swift App Intents through macOS | [Use the system UI runner on an authorized Mac](docs/SIRI.md#test-app-intents-in-a-private-app). |
| Lower macOS targets | [Build a temporary copy and verify its binaries and intents](docs/COMPATIBILITY.md#macos-deployment-target-checks). |

The graphics checks exercise `kitten icat`, `chafa`, `timg` and `viu`.
Read the per-client output for skipped tools. To select a trusted `kitten`
outside the standard installation paths, set `AKITTY_TEST_KITTEN` to
the absolute path of the executable. The other clients keep using
their normal locations.

The five-pane project check needs a local ARM64 Docker context using a Unix
socket, with `DOCKER_HOST` unset. The build downloads the test image and
three pinned Linux CLI archives. The fixture checks the archive digests,
runs the clients without network access outside the container and creates
an isolated debug test build. No model account or SSH host is needed.

The test starts a fresh local daemon and five Mac shells. Three run AX Code,
Claude Code and Codex through Docker with separate homes and a shared Linux
working directory. The other two run the remount report checker on the Mac
and release one round of text replies at a time. During the first round,
the host moves Codex to a new tab and then to each adjacent tab. It checks
that the terminal references and shell processes stay the same and that
the new split order survives reattachment. The second round is held
until the Mac window detaches. Reopening the same workspace verifies the
layout, focus and individual responses before the third round can finish.
Each client invocation uses a fresh prompt. This covers terminal continuity.
Live providers, conversation resume and permission hooks have separate tests.

Each recipe runs in the foreground in the private Mac shell's process
group. The launcher temporarily turns off job control for that recipe
to avoid intermittent child process group warnings from macOS sh. It
restores the shell's original monitor setting on success or failure.
Every extra nonblank transcript line still fails the test. Ordinary
terminal sessions keep their shell settings. The project fixture does
not exercise interactive job control.

With `--interrupt` the parent test owns the private daemon. A separate
XCTest process owns the first window and interrupts itself with SIGKILL
only after the parent observes all five panes attached and the second
round held. The parent checks the exit signal, waits for the writer to
detach and releases the second round. Both modes compare the five shell
PIDs, parent daemon and process start times before and after reattachment.
The run needs no access to an installed copy of AkiTTY.
Both modes label two panes. Only the label explicitly saved on this
Mac may appear in a different host process. The temporary label must
survive a normal window close in the same process.

Append `--cycles COUNT DETACHED_SECONDS` to either project command
to repeat the interruption or window close. For example, `--interrupt
--cycles 3 2` uses three separate window hosts before the final restore,
seven turns and 21 client replies. Count must be 1–100, the delay must
be 1–14,400 seconds and their product must be at most 172,800 seconds.
Allow extra time for setup, each CLI invocation and reattachment.

Each even turn finishes with no attached window. Each client then waits
for a single resume signal from the Mac. The timer starts once all three
clients have received their expected replies. The server holds the
next odd turn until the new window has checked all earlier responses,
including scrolled lines. No HTTP connection has to span the idle delay.
The Mac samples the detached state and shell identities at 30-second
intervals and at the end of the delay. The container reports each pause
from receipt to the next request in milliseconds using its own clock.
The shell in each pane runs the recipe as one foreground job and
prints its own PID before and after. This avoids creating a separate
job for each short timer in interactive macOS `sh`. Unexpected
nonempty output inside the recipe fails the test.

For a continuous workspace soak, build the release helper and run the
following commands. The harness starts a daemon in an isolated socket
directory, drives deterministic shell output in parallel, and verifies
PTY identity after reattaching. It emits a JSON report with timing buckets
and daemon resources before, during and after the run.

```sh
cargo build --locked -p akitty-core --bin akitty-workspace --release
mkdir -p build
python3 scripts/workspace-soak.py --workspaces 8 --panes 4 --seconds 86400 --verify-overlap > build/workspace-soak-24h.json
```

Use `--seconds 30` for a smoke check. The default of one pane exercises
the legacy attachment. With two to eight panes, the harness creates tabs
and splits and checks every shell and the layout on reattach. The product
of the workspace and pane counts cannot exceed 32. The timing starts when input is sent
and ends when the expected output reaches a snapshot. It excludes drawing.
Keep the interval between 0.25 and 15 seconds so that each notification
channel remains inside its 20-second idle timeout. Use the live-agent and
sleep/wake runs separately to qualify those workflows.

For a full 72 hours with 32 simultaneous PTYs, use `--verify-overlap` with
`--seconds 259200` in one shell cycle. All workers finish their first
marker and PID checks and detach before the shared interval starts.
Each reattaches and starts another verified batch within the interval
before sleeping. The periodic reattachment count starts from this point.
Each checks a final batch sent after the interval. The report measures overlap from
the latest first verified reply to the earliest final send. The per-workspace
times in `workspace_windows` are relative to the earliest first complete
batch. `max_send_gap_ns` includes time spent waiting at the startup barrier
and reattaching. Check gaps separately from the total duration. This mode
prints elapsed time and daemon RSS to standard error every half hour.

To distinguish allocator warm-up from repeated growth, pass `--cycles 50`
and `--seconds 10` to create and end every workspace 50 times on the same
daemon. The harness samples RSS after each cycle and checks that all child
processes and workspace entries are gone, descriptor counts return to the
original baseline, and at most one extra thread remains. Total requested
output time across cycles is limited to 72 hours. The report records observed
resident memory without imposing a platform-independent memory threshold.

To exercise concurrent agent processes without a remote model, install a
Muse Code CLI with an ACP 1 echo provider. The optional
[Muse adapter](scripts/workspace-muse-echo.py) starts one process and one
session per PTY. Every process has a temporary home, no session log, shell
or file-writing tools, and receives synthetic text only. Start small before
running many memory-intensive processes.

```sh
python3 scripts/workspace-soak.py --muse-echo "$(command -v muse)" \
  --workspaces 2 --panes 2 --seconds 20 --reattach-every 3
```

The harness waits for every ACP session to open before timing prompts.
Each prompt includes a distinct pane and sequence number and Chinese text.
The adapter checks the session, exact echo and end of turn before displaying
a marker. AkiTTY must deliver an update and a snapshot with that marker
and the original agent PID. At shutdown every agent must exit successfully.
The report separates startup, prompt timing and total elapsed time. It also
records the sum of agent RSS within each workspace at the start, roughly
every five minutes and before shutdown. Shared pages may be counted more
than once. Only the CLI processes are included in these sums. Daemon RSS
is measured separately. Snapshot collection uses one data connection per
workspace and includes time spent waiting for other panes in that workspace.
The echo provider exercises the local CLI and its protocol without testing
inference or tool execution.

To check [Swift App Intents](docs/SIRI.md#test-app-intents-in-a-private-app)
during the same kind of activity, build a clean release on the Mac and run
the private host with four persistent CLI processes. Pass a multiple of
ten seconds from 10 to 259200. Drop `--check-release` to use the debug build.

```sh
scripts/test-app-intents.sh --check-release --soak-muse 60 "$(command -v muse)" >build/intent-soak.json
```

The first round runs immediately. Expect seven rounds and 28 status calls
for 60 seconds. Only the harness supplies input. It checks that the original
references still resolve to the right terminals while the window stays hidden.
The report samples the host, daemon and combined CLI RSS after the first
round, at five-minute intervals and after the final round. It records when
sampling began relative to the host launch and saves per-pane notification,
fallback and snapshot counters before shutdown. Inspect these counts even
when the actions all passed. This exercises in-process Swift actions with
real PTYs and an offline echo provider.

<a id="workspace-interruptions"></a>
To interrupt a private copy of the AppKit host repeatedly, choose 1–100
interruptions and 1–8 workspaces. Each workspace runs four scripted
shells in two hidden tabs with different divider positions. For example,
to check 32 live shells against a clean local release build, run

```sh
scripts/test-app-intents.sh --check-release --check-interruptions 100 8 >build/recovery.json
```

The driver waits for every shell to produce a new marker while detached.
It checks the workspace identity, layout, focus, PID and a second live
marker in each native view. It then sends SIGKILL to its own child host.
The last host exits normally. The test fails on a changed layout, stale
output, cleanup warning or unsettled daemon resources. The report includes
the entire host lifetime per round, including the marker exchange and
process exit. These timings do not measure visible launch latency.
Drop `--check-release` for a debug run. Neither mode launches the installed
app or invokes the system Shortcuts runner.

To keep **one** AppKit process alive across repeated attachments, specify
the round count (1–2,000), workspace count (1–8) and seconds to hold each
attachment (0 or 2–600, up to 72 hours of holds in total). Allow extra time
for setup, mounting and teardown each round. For example, run

```sh
scripts/test-app-intents.sh --check-release --check-reattach 1000 8 0 >build/remount.json
scripts/test-app-intents.sh --check-release --check-reattach 1200 2 57 >build/remount-long.json
scripts/test-app-intents.sh --check-release --check-starters 1000 8 60 >build/remount-starters.json
scripts/test-app-intents.sh --check-release --check-moves 1000 8 42 >build/remount-moves.json
scripts/test-app-intents.sh --check-release --check-stacks 1000 8 36 >build/remount-stacks.json
```

With `--check-reattach`, each group has four PTYs, two split tabs with
the second pane focused, and an alternating selected tab across groups.
With `--check-starters`, supply an even number of groups. The driver
requests alternating three-shell and five-shell layouts directly from
the helper and checks each tab, including the last single-pane tab.
With `--check-moves`, every group has four panes. In odd rounds the
host moves pane 2 to a new tab and then into the split on the right.
In even rounds it moves the pane back to its original tab. The driver
supplies both expected layouts independently. The host checks keyboard
focus, divider positions, terminal views and attachment references.
Each new attachment checks the saved layout from the previous round.
The report records the number of moves in every round. The driver
also checks the final layout before ending the shells.

With `--check-stacks`, groups repeat four arrangements in order. Two
uneven columns of two rows come first, then three rows next to a single
pane, then a single column of four rows. The fourth group has one pane
in the selected tab and a pair stacked beside a single pane in the other
tab. Use four or eight groups for the complete set. Every round checks
every tab on mount and again after fresh output from all four original
processes. Both passes verify the selected tab, focus and terminal frames
and return to the saved pane.

Schema 4 retains `stack_layouts` and the actual `stack_frames` for each
group and tab at the end of each round. Each tab records the observed
`focused` pane, whether it was `selected` before traversal, its `size` in
points (at least 100 on each axis for this test) and `dividers`
with the horizontal spacing between columns followed by the vertical
spacing within each column. Each entry in `panes` is
`[pane_id, left, top, width, height]`, relative to the tab's upper
left corner. The checker recomputes the expected width and height from
the weights, allows one point for rounding and verifies that all panes
and dividers tile the tab. No absolute screen coordinates are recorded.

All four workloads run local Python counters on the same total number of
PTYs. The driver checks the original process ID, window registry,
first responder and saved geometry before and after live output. A
nonzero hold requires progress every 2–6 seconds and a fresh marker
after the hold. On detach it checks the independent daemon listing and
waits for weak references to all windows, controllers and views to clear.

Each sample records cumulative CPU seconds, resident KiB, file descriptors
and threads for the host and daemon at three points. **Ready** follows
the first live marker. **Mounted** follows the hold and its verification.
**Detached** follows both ownership checks. Elapsed times are relative to
the first ready sample. Derive CPU as the difference in process seconds
divided by the elapsed interval, with 100% equal to one logical core.
Producers and relays are excluded. These hidden windows exercise the
native view lifecycle without measuring on-screen rendering.

The launcher prints the raw JSON to stdout before running the resource
check. To repeat the check offline, run
`python3 -IB scripts/check-remount.py build/remount.json`. It validates
all rounds and prints peaks for the detached state. Runs with fewer
than 100 rounds are smoke checks only. For longer runs, let N be the
round count divided by ten, rounded down. Compare medians for rounds
N+1 through 2N with the final N rounds. The check exits with an error
if RSS grows by more than 10%, descriptors by more than one, or threads
by more than the larger of four and 10%. These are review thresholds.
They allow for warm-up and AppKit's worker pools. Inspect the full
series before drawing conclusions about leaks. For nonzero holds the
check also reports aggregate CPU during the ready-to-mounted intervals.

#### Check memory after workspace shutdown

The macOS [shutdown diagnostic](scripts/workspace-shutdown.py) also
compares the daemon's resident memory with the physical footprint after
all workspaces have closed. Start with a two-cycle smoke check in a
private daemon. Use the helper built above or pass the packaged helper
from `build/Akitty.app/Contents/MacOS/akitty-workspace`.

```sh
python3 -IB scripts/workspace-shutdown.py --helper target/release/akitty-workspace \
  --vmmap > build/shutdown.json 2> build/shutdown.log
```

Add `--cycles 500` or `--cycles 2000` for roughly 70 minutes or four
hours respectively. Keep the same helper and source files throughout.
Each cycle creates eight workspaces with four shells each, checks output
for six seconds and reattaches after every third batch. The log preserves
completed observations even if the test stops. The JSON includes the
input hashes, individual samples and a final idle period of three seconds
for the smoke check or 15 minutes for the longer runs. The final
`cycle_samples` entry describes the daemon immediately after cleanup.
`daemon_after` covers the end of the idle period. Optional `--vmmap`
samples allocator totals on the first shutdown and every 50 after that
(both shutdowns in the smoke check). Keep runs with and without it separate.

Check the exit status, `cycles` and `review.assessment`. Two clean cycles
return `smoke only`. A completed shell workload can have `result: pass`
with a nonzero exit and observations to inspect in `review.flags`.
For each 500 cycles, compare the last eight 50-cycle medians. Review
growth over 10%, six or more increases, or a physical footprint increase
over 5%. The longer run also compares cycles
101–150 with 1,951–2,000 and 1,001–1,100 with 1,901–2,000. The same
growth thresholds apply to the idle endpoints. Inspect timing, cleanup
and allocator flags separately. The allocator check includes startup.
It flags six or more rises in live counts across any eight consecutive
map samples. A cadence flag means the run differed from the expected
384 markers and 32 group reattachments per cycle.
Slow startup alone can change these counts even with complete cleanup.

In `workspace-shutdown-2`, check `review.first_shortfall` for the first
cycle and zero-based workspace index that missed a batch. Each cycle's
`workers` list gives batch and reattachment counts, first and last send
offsets (`ready_ms` and `last_send_ms`), and the longest batch, reattachment
and gap between sends in milliseconds. Each worker's six seconds include
setup. A batch covers four shells. The diagnostic checks these counts
against the run totals and latency histogram. Older reports have only
aggregate counts. Neither format records terminal contents in these
measurements. These checks alone cannot establish a leak or qualify
continuous use.

#### Check system sleep and wake

Use a Mac you can put to sleep without interrupting other work or timed
tests. Build the debug helper first with `cargo build --workspace --locked`.
Run the manual test in the table above from the repo root. Wait for
**Four test shells ready** before choosing Sleep from the Apple menu.
Wake the Mac after at least a few seconds and within 15 minutes.
The test never changes power settings or puts the Mac to sleep.

The [test](macos/Tests/AkittyKitTests/SleepWakeTests.swift) requires
ordered system sleep and wake notifications and at least one second of
suspension measured with two clocks. It checks the original shell PIDs
and shell-local markers in an ordinary terminal and a three-pane local
workspace, including a hidden tab. It also checks the layout, update
subscriptions, renderer mode and request opt-in. A simulated notification
in the regular suite exercises the app observer without sleeping the Mac.

Record the commit, macOS version, test result and measured suspension.
For SSH, separately check an authorized test workspace with review off.
Compare the workspace, shell PIDs and output before and after sleeping
the client. If the connection drops, check that the stale screen is
identified before reattaching and confirm the remote host and workspace.
Do not reissue an operation whose result is uncertain.

#### Compare memory during pane moves

To collect more than RSS in the private remount host, set
`AKITTY_REMOUNT_MEMORY=1` on a repeated attachment command. At each
ready, mounted and detached sample the test host reads its own physical
footprint and all-zone malloc statistics. Each point in a report with
`host_memory_schema` 1 includes `host_memory` with `footprint_bytes`,
`malloc_in_use_bytes`, `malloc_allocated_bytes` and `malloc_blocks_in_use`.
The additional counters describe the test host alone. Sampling is off by
default. An unset or empty value and `0` leave it off. These checks do
not collect allocation addresses or terminal text.

For the long comparison, run both workloads sequentially from the same
clean release build on the same machine. Keep the 32 original PTY producers
for the full duration of each run. Start a fresh host and daemon for
the second run. Use the moving layout first and keep both reports even
if a resource check asks for inspection.

```sh
AKITTY_REMOUNT_MEMORY=1 scripts/test-app-intents.sh --check-release --check-moves 1000 8 42 >build/memory-moving.json
AKITTY_REMOUNT_MEMORY=1 scripts/test-app-intents.sh --check-release --check-reattach 1000 8 42 >build/memory-fixed.json
```

Use the same detached windows as for RSS. The checker flags an increase
above 10% in footprint or bytes in use. It also lists medians for the
last five windows and counts strict increases between neighbors. The
allocated byte and block counts provide context. A larger allocation
can reflect retained capacity even when fewer bytes are in use.

Evaluate footprint and malloc bytes in use separately using unrounded
medians. Investigate moves first if growth on the moving layout
exceeds 10%, is at least five percentage points higher than on the
fixed layout and shows a late increase. For that last condition, the
moving median must rise in at least three of four late comparisons
and end above the first late median. Inspect comparable growth in
both runs for shared causes.
A single pair cannot separate run order, changes in background load
or allocator behavior from a change in retained objects. Confirm a
retained object or an allocation site before proposing a runtime fix.

To check real interactive programs, build the same release helper and run
the [workspace tool check](scripts/qualify-workspace-tools.py). It uses a
temporary home, an ordinary shell pane and one extra pane per named tool.
The default needs only Vim. Specify installed programs explicitly for the
larger layout. A missing program fails the run.

```sh
python3 scripts/qualify-workspace-tools.py
python3 scripts/qualify-workspace-tools.py --tools vim nvim tmux \
  --rounds 1000 --detached-seconds 0 >build/workspace-tools.json
```

Each round closes all connections, checks the detached state, waits, then
restores the saved layout and changes the terminal size. Specify 1–1,000
rounds and 0–240 seconds per wait. Schema 2 reports mark this input as
`scripted_pty` and record the actual wait in `detached_waits_ns` for each
round. The monotonic clock starts after the daemon confirms detach and
stops before reconnecting. Total time also includes startup, editing and
shutdown. These timings do not measure visible latency.

For each shell, including the one inside tmux, the test reads a signal
counter after attaching and before resizing. The count must increase
and the shell must report the target dimensions. Duplicate signals are
allowed. One verified signal check counts one shell per round. A grid
check requires matching program dimensions, PID, snapshot dimensions
and row count. The test reads back the exact UTF-8 bytes after each
editor write. It then closes the programs, checks exit status and the
return to the original shells, and waits for the tracked editor and
tmux processes to exit. The test exercises the daemon PTYs directly
without a GUI or SSH connection.

To exercise OpenSSH with a Linux helper, use Docker and a committed tree.
The build downloads pinned Rust dependencies and Debian OpenSSH packages.
The test runs with loopback only, using a disposable user, new keys and a
known host inside the container. It requires no host SSH configuration.

```sh
git archive HEAD Cargo.toml Cargo.lock rust-toolchain.toml crates \
  scripts/workspace-soak.py scripts/workspace-ssh-loopback.py \
  scripts/workspace-ssh-loopback.Dockerfile | \
  docker build -f scripts/workspace-ssh-loopback.Dockerfile -t akitty-workspace-check -
docker run --init --rm --network none akitty-workspace-check
```

The fixture terminates the SSH clients 100 times and checks the layout,
notifications and distinct shell PIDs after each reconnect. It also passes
synthetic Bash permission events through the actual Linux hook, checks allow
and deny responses, waits for expiry and disconnects each channel. This
covers the real SSH stdio relay on one machine.

Use the same image to check launch failures with eight process slots.
The count includes the container init process, Python and each thread.
The test opens idle connections to leave too few slots for each stage
of startup in turn. Every refusal must leave the shell startup marker
absent, release the pane and return to the expected resource counts.
Each round ends with a successful launch and a reply from the same shell.

```sh
docker run -i --init --rm --network none --user akittycheck --pids-limit 8 \
  --entrypoint python3 akitty-workspace-check -IB - <scripts/test-workspace-startup.py
```

For a longer SSH permission run, use the same disposable image. Each
round starts four real hooks in distinct shells across two tabs. The
fixture waits for all four requests, responds in reverse order and
checks each result against the original pane's receipt. Starting in
round two it interrupts the SSH writer every 50 rounds with all four
requests pending. It verifies cancellation, reconnects, checks shell
PIDs and layout, and samples the daemon's memory, descriptors and threads.
These are synthetic permission events. They require no agent accounts
and never execute the commands under review.

```sh
mkdir -p build
docker run --init --rm --network none akitty-workspace-check --permission-soak 5 1
docker run --init --rm --network none akitty-workspace-check --permission-soak 9001 8 >build/hooks-20h.json
```

The arguments are the round count (3–30,000) and target seconds between
starts (1–10). The requested span cannot exceed 72 hours. Progress goes
to standard error. The final JSON report goes to standard output. The
interval is a scheduling target. The report also gives the measured
minimum, mean and maximum time between starts.

To check real permission events, use the Linux ARM64 image above and npm.
The optional wrapper fetches the public Claude Code 2.1.346 and Codex
0.177.4 packages with lifecycle scripts disabled. It checks pinned
archive digests in a disposable container before extracting the two CLI
executables. The local app, agent settings and real provider accounts are
unused. The CLI packages stay outside AkiTTY and its release artifacts.

```sh
scripts/test-workspace-agent-hooks.sh --rounds 5 --interval 8
```

Each round runs both CLIs twice, in four separate panes. An offline HTTP
fixture on loopback supplies a single fixed tool call. The CLIs run as the
unprivileged test user. The test requires four concurrent Bash reviews
with matching directories, then answers in reverse order or drops the
writer. It compares the receipts, structured CLI results and file contents.
Allow must append exactly one byte. Deny and disconnect must leave no
file. Each agent and pane must exercise all three outcomes. Use 5–1,000
rounds and a target interval of 1–300 seconds for up to 72 hours.
During longer gaps the four channels wait concurrently for unexpected
requests. Each empty five-second reply counts once in `verified_idle_polls`.
The data writer checks the attachment and pane count without sending
input. For a 16-hour run, use `--rounds 321 --interval 180`. The four
shells persist and each turn starts a new CLI process. This tests the pinned Linux
clients with these settings and a noninteractive fallback. It cannot
predict an interactive agent's behavior when no hook answers.

On an Apple Silicon development Mac with Docker, run
`scripts/test-workspace-ssh-mac.sh` from the committed revision. The script
starts an offline Linux container. A separate Swift debug build uses the
Mac's `/usr/bin/ssh`, a temporary configuration and disposable keys. Docker
stdio connects each client to Linux `sshd` in inetd mode without a network
listener. Only the fixture build can select this configuration.

The test runs all four workspace App Intents against two remote tabs.
It checks delayed output without polling the terminal view, a denied and
an allowed Bash request, reclaim and detach with a pending request, and
the original shell PID after attaching through the native dialogs. The
PTYs, SSH connections, hook executables and sheets are real. Test code
calls the Swift actions, supplies synthetic hook events and chooses the
sheet responses. The status action reads the background pane while the
foreground pane awaits review. The original sheet, request, focus and
pane references must remain unchanged.

Run `scripts/test-workspace-ssh-mac.sh --agents` to replace synthetic events
with the same pinned CLI clients and loopback model used on Linux. This
requires Docker with Linux ARM64 support and npm. The Mac drives the
native sheets for a denial and an approval per client, then reclaims
control during a Claude Code turn and detaches during a Codex turn.
After the attach action, Codex must use its own noninteractive fallback.
Linux independently checks all seven CLI exit statuses, structured results
and file effects. The fixture never contacts a model service. Use a separate
host for real network loss, other agent versions and service configuration.

For a longer AppKit transport test, choose a fresh output path and run

```sh
scripts/test-workspace-ssh-mac.sh --reconnects 2 132 >build/ssh-reconnects.json
python3 -IB scripts/check-ssh-reconnects.py build/ssh-reconnects.json
```

Use 1–250 rounds and 6–600 seconds of hold time per round. The fixture
requires a local Docker context with a Unix socket. Run from a clean,
unchanged checkout to record a source revision suitable for comparison.
The driver checks the revision and the Linux helper digest again at exit.
For a 13-hour run plus setup and reconnect time, use 100 rounds of 480
seconds. The first half of each hold leaves the connection idle. Test-only
SSH proxies then close the existing pipes, without an app detach call.
Only after AppKit and a new Linux listing both report disconnection does
the driver release the four waiting shells. Linux checks all four writes.
During the second half of the hold the disconnected views must stay frozen.

An explicit attach must restore both tabs, the splits and focus, the four
delayed lines and each shell's PID, Linux process start time and private
shell variable. Each shell must accept fresh input. The timer starts at
the attach request and stops once all four snapshots contain the expected
output. It excludes the later input check. It measures offscreen AppKit
recovery over Docker stdio. It does not measure display latency, a WAN
outage, SSH server replacement or remote approval policy.

The summary uses nearest-rank percentiles. With at least 100 rounds it
compares the second and final tenths of the samples and flags a median
increase of more than two host descriptors or 10% host RSS. Investigate
flags separately from functional results. No raw PID, shell token,
terminal text, user or host address belongs in the JSON.

The timing probe includes JSON request overhead and does not measure UI
latency, GPU behavior, idle power, or long-running stability.

## Generated files and local output

| Tracked artifact | How to update it |
| --- | --- |
| `macos/Bridge/akitty.h` | Keep byte-identical to `include/akitty.h`; the gate runs `cmp`. |
| `packages/akitty-web/akitty-vt.wasm`, `wasm-provenance.json`, and `ENGINE_LICENSES.txt` | Follow the [Web build verification procedure](packages/akitty-web/PROVENANCE.md#build-verification); rebuild and stamp the artifact together. |
| `crates/akitty-core/src/placeholder_table.rs` | Generated by `scripts/generate-placeholder-table.py`; retain the documented Unicode data provenance. |

`target/`, `build/`, `macos/.build/`, `node_modules/`, SDK `dist/`, and browser
test reports are ignored local output. Root-level installer and release downloads
are also ignored. Keep private notes and approval recordings
in `.internal/` and local upstream checkouts in `reference/`. Local agent guides,
credentials, and shell histories are excluded from publication. To check a path,
use `git check-ignore -v <path>`. Packaged resources are copied by
`scripts/build-app.sh` from `macos/Sources/AkittyKit/Resources/`.

App packaging produces `build/Akitty.app`. Signing, notarization, app publication,
and SDK publication are separate operations described in
[RELEASING.md](docs/RELEASING.md). A successful build does not publish a release.

## Documentation and change scope

The [documentation index](docs/README.md) lists every guide and its audience.
Use [ARCHITECTURE.md](docs/ARCHITECTURE.md) for ownership, design decisions,
and known limitations, [ABI.md](docs/ABI.md) for native contracts, and component
READMEs for usage. [COMPATIBILITY.md](docs/COMPATIBILITY.md) records
qualification limits; [ROADMAP.md](docs/ROADMAP.md) records priorities and
planned work. Put user-visible changes in `docs/releases/unreleased.md`. Name
the release version only in the README, the documentation index, and release
notes, so other guides stay correct across releases.

Keep refactors focused and preserve unrelated work. Avoid repository-wide
formatting changes. New boundary behavior needs bounded validation and relevant
regression coverage. Do not commit credentials, machine paths, private development
notes, or build output. Run `python3 scripts/check_public.py` before pushing to audit
the staged content. The audit applies the staged `.gitignore` rules, including to
files that were force-added. To check a commit, use `--revision HEAD`.
