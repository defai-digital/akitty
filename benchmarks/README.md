# Reproducible Native/WASM VT benchmark

From the repository root, with the pinned Rust toolchain and Node installed:

```sh
bash scripts/benchmark.sh --samples 30 --rounds 64 --output build/quality/baseline.json
```

Choose a new output filename for each run. Both engines use the same
[workload manifest](workloads.json) for ASCII, ANSI colors, Unicode, long
lines, alternate-screen changes and synchronized updates. Each sample
starts with a fresh 120×40 terminal and 1,000 history rows. The runner
feeds chunks of about 8 KiB, then measures a narrow/restore resize pair.
It discards three warmups per workload and engine.

The native executable uses release-mode Rust calls. WASM uses the committed binary in Node, including its export
call overhead; fixture copying, module compilation, terminal creation, state extraction and destruction are outside
the timed sections. Both use the WASM grapheme support profile explicitly. This is a direct VT engine benchmark,
not a claim about the native renderer's mode 2027 support or browser rendering performance.

The runner checks source/artifact provenance and compares final viewport text, cursor, history length and active
screen before publishing a result. A disagreement, missing sample or invalid timing fails the run. Percentiles use
nearest rank; every raw timing is retained in nanoseconds. Resize timings cover a pair, not an individual resize.
Throughput is derived from actual UTF-8 bytes and median feed time. Small smoke runs have coarse percentiles.
Measured inputs and Git revision are captured before timing and rechecked before publication. Changes to source,
workloads, the runner, binaries or the revision abort the run without writing a success artifact. Sparse timing
arrays are rejected instead of producing missing or non-finite percentile values.

Results include the Git revision/dirty flag, source/workload/harness/binary hashes, CPU model, OS, architecture,
Node/Rust versions and configuration. No username, hostname, home path or terminal contents are collected.
Use these fingerprints when comparing before/after results, especially for a dirty working tree.

`scripts/verify.sh` runs a three-sample correctness smoke with no speed threshold. macOS CI retains its JSON artifact.
Timing changes should be evaluated on the same hardware with repeated runs; hosted runner speed is variable.
The checked-in [macOS arm64 baseline](baseline-macos-arm64.json) records one machine's observations,
including its dirty flag and exact source/harness fingerprints; it is not a release or comparative speed claim.

The earlier [2.7.1 native and WASM run](../docs/PERFORMANCE.md#akitty-271-native-rust-and-webassembly)
uses the command at the top of this page with the clean `v2.7.1` sources.
Its [raw timings](results/native-wasm-v2.7.1-2026-12-16.json) include both
the feed and the narrow/restore pair.

## Paired workspace throughput

For the [24 pairs from 18 December](../docs/PERFORMANCE.md#workspace-pty-and-headless-checks),
use separate clean checkouts at `62e5da1` and `0ae4889`. For the
[19 December repeat](../docs/PERFORMANCE.md#repeat-after-workspace-transport-changes),
keep `62e5da1` and use `ed62246` as the candidate. The later comparisons
used `9686e27` and [the 2.8.0 tag](../docs/PERFORMANCE.md#throughput-at-the-280-tag)
at `3483855` against the same baseline. Keep Node
22.24.0 on PATH and use the candidate's `scripts/rust-toolchain.sh`
for both builds. Its loader setup lets Rust 1.100.1 find the matching
LLVM library when stripping binaries on macOS. In Bash, set `BASE` and
`CANDIDATE` to absolute paths to those two checkouts and run

```bash
set -euo pipefail
results=$(mktemp -d)
echo "$results"
measure_checkout() (
    cd "$1"
    test -z "$(git status --porcelain)"
    source "$CANDIDATE/scripts/rust-toolchain.sh"
    cargo test --release --locked -p akitty-core --test pty_throughput \
        -- --ignored --nocapture >"$results/$2.pty" 2>&1
    bash -ec 'source "$1"; shift; source "$0"' scripts/benchmark.sh \
        "$CANDIDATE/scripts/rust-toolchain.sh" --samples 30 --rounds 64 \
        --output "$results/$2.json"
)
for ((round=1; round<=24; round++)); do
    if ((round % 2)); then
        measure_checkout "$BASE" "$round-base"
        measure_checkout "$CANDIDATE" "$round-candidate"
    else
        measure_checkout "$CANDIDATE" "$round-candidate"
        measure_checkout "$BASE" "$round-base"
    fi
done
```

Build both versions before timing. Check the PTY logs for all three
payloads and the JSON for state agreement. Keep the entire series.
The archives for [18 December](results/workspace-core-2026-12-18.json),
[19 December](results/workspace-core-ed62246-2026-12-19.json),
[21 December](results/workspace-core-9686e27-2026-12-21.json) and the
[release tags](results/workspace-core-3483855-2026-12-21.json) group repeated
build and workload metadata once per series.
`python3 scripts/test_workspace_benchmarks.py` recomputes each comparison
and checks that the bytes per workload and final state digests match.

## Broader product measurements

Measure parser throughput, PTY-to-render throughput and physical key-to-paint latency separately. Pin app versions,
OS, fonts, dimensions, scrollback, workload bytes and visible/hidden pane counts. Record p50/p95/p99 latency,
idle/active CPU, energy and memory across repeated runs, including cleanup and sleep/wake. This harness does not
measure those UI/OS costs and does not support a Kitty/Ghostty/iTerm2/Rex/Warp product ranking.

## Headless comparison with libghostty-vt

On Apple Silicon macOS, use Python 3, Xcode command line tools and the pinned Rust
toolchain. Run `cargo build --workspace --locked` first to cache dependencies.
Download the [official 1.0.1 XCFramework ZIP](https://release.files.ghostty.org/libghostty-vt/1.0.1/ghostty-vt-1.0.1.xcframework.zip)
into `build/`. The runner checks its SHA-256 before unpacking it.

To include the development build, use Zig 0.17.1 in a separate checkout of
[Ghostty at f3e1f65bb](https://github.com/ghostty-org/ghostty/commit/f3e1f65bb602ac3d441ffdd5f9645bef66a39648).

```sh
zig build -Demit-lib-vt -Doptimize=ReleaseFast -Dcpu=baseline -Dlib-version-string=1.0.2-dev+f3e1f65bb
```

For the [2.7.1 comparison](../docs/PERFORMANCE.md#akitty-271-and-libghostty-vt-on-apple-m3-max),
start at the root of a clean `v2.7.1` checkout with the `v2.7.0` tag available.
Run both passes on an otherwise idle machine.

```sh
python3 benchmarks/reference/compare.py build/ghostty-vt-1.0.1.xcframework.zip \
  build/reference.json --baseline v2.7.0 --dev /path/to/ghostty/zig-out
python3 benchmarks/reference/compare.py build/ghostty-vt-1.0.1.xcframework.zip \
  build/reference-repeat.json --baseline v2.7.0 --dev /path/to/ghostty/zig-out
```

Omit `--dev` for the released library alone. Both builds must report the expected
version, ReleaseFast and SIMD. The AkiTTY baseline defaults to `b11a2f4` and can
be changed with `--baseline`. The candidate uses the current working tree. Both
Rust adapters build offline with thin LTO and one codegen unit. The adapters
and reference libraries stay outside the product build.

The [shared timer](reference/timer.c) measures four feeds on each of 32 new grids
per sample. Each engine gets three warmups and 24 measured samples per pass.
All engine orders run once with four builds or twice with three. The runner
compares visible text and foreground color cell by cell, cursor, active screen
and retained row count after the last grid in every sample. Empty and wide
placeholder cells compare as spaces. The JSON records raw nanoseconds and the
median of pass rates in MiB/s. See the [measurements](../docs/PERFORMANCE.md#reference-engine-throughput)
for the workload definitions and limitations. For the pooled table, calculate
each pass rate from `bytes_per_sample` and the median of its `ns` array.
Take the median of the 48 rates per engine and workload across both files.

## Several busy sessions

This compares the Standard and Ultra throughput settings through the core, with
1 to 32 shells printing at once and one more answering short requests. It takes
about a minute and does not open windows. Run it on an otherwise idle Mac.

```sh
cargo test --release --locked -p akitty-core --test pty_throughput pty_many_sessions -- --ignored --nocapture
```

The two settings alternate which goes first. Every session must finish with its
own last line on screen. See the [measurements](../docs/PERFORMANCE.md#ultra-throughput-with-several-busy-sessions).

## Several busy windows

The [multi-window chart](../docs/images/macos-multi-window.svg) uses five launches
per app, recorded with app versions, hashes and settings in
[one file](results/macos-multi-window-2026-12-25-update.json). See the
[method and limits](../docs/PERFORMANCE.md#several-busy-windows-in-five-terminals).

Each dot shows total throughput for one launch. Vertical offsets separate
nearby dots. The thin line spans all five launches, the thick line spans
the middle 50%, and the ring marks the median rate.

Rebuild the chart without running a new benchmark:

```sh
python3 benchmarks/plot-windows.py | cmp - docs/images/macos-multi-window.svg
```

## macOS PTY apps and settings

The [README chart](../docs/images/macos-pty-throughput.svg) uses macOS
release tags. Match the **bundle version and build** as well as the tag.
For example, the arm64 download for cmux v0.65.2.2 reports version 0.65.2
and build 113.

| Release | App version | Build | Tested archive |
| --- | --- | --- | --- |
| [AkiTTY 2.7.2](https://github.com/defai-digital/akitty/releases/tag/v2.7.2) | 2.7.2 | 20702 | [AkiTTY-2.7.2-macOS-arm64.zip](https://download.automatosx.com/akitty/releases/download/v2.7.2/AkiTTY-2.7.2-macOS-arm64.zip) |
| [Ghostty 1.4.0](https://ghostty.org/docs/install/release-notes/1-4-0) | 1.4.0 | 18457 | [Ghostty.dmg](https://release.files.ghostty.org/1.4.0/Ghostty.dmg) |
| [cmux 0.65.2.2](https://github.com/manaflow-ai/cmux/releases/tag/v0.65.2.2) | 0.65.2 | 113 | [cmux-macos-arm64.dmg](https://github.com/manaflow-ai/cmux/releases/download/v0.65.2.2/cmux-macos-arm64.dmg) |
| [Alacritty 0.17.0](https://github.com/alacritty/alacritty/releases/tag/v0.17.0) | 0.17.0 | 1 | [Alacritty-v0.17.0.dmg](https://github.com/alacritty/alacritty/releases/download/v0.17.0/Alacritty-v0.17.0.dmg) |
| [Kitty 0.51.0](https://github.com/kovidgoyal/kitty/releases/tag/v0.51.0) | 0.51.0 | 0.51.0 | [kitty-0.51.0.dmg](https://github.com/kovidgoyal/kitty/releases/download/v0.51.0/kitty-0.51.0.dmg) |

Compare `shasum -a 256` for the archive and the executable under
`Contents/MacOS` with `apps.<id>.archive_sha256` and `executable_sha256`
in the [first block](results/macos-pty-throughput-v2.7.2-2026-12-16.json)
and [repeat](results/macos-pty-throughput-v2.7.2-2026-12-16-repeat.json).
The two blocks record launch order, workload order, actual PTY dimensions
and each transfer time. Only the five releases listed above appear
in the chart. Separate two-version controls measure changes between
releases and do not contribute to these rates.

To collect comparable timings on an unlocked Mac, follow the recorded
`configuration.app_order_per_round` and the `workload_order` for each run.

1. Launch a fresh arm64 instance through Launch Services with a separate
   home directory. Use Menlo 12 pt, zero scrollback and the padding in
   `configuration.app_settings`. Hide the app before timing. Verify that
   the actual PTY is 98×25 cells. Ghostty needed a 96×27 window request
   on the test machine. Keep the app hidden and the grid unchanged.
2. Use a child process with echo, canonical input and output processing
   disabled. Hide the cursor, request DEC mode 2027 off and enable
   autowrap. For each pattern below, print one copy without its final
   CRLF from the home position and compare the cursor response with
   `width_probes` before timing.
3. Before each transfer, clear the display and history and home the cursor.
   Verify row 1, column 1. Start the clock immediately before the first
   payload write. Write in chunks of up to 65,536 bytes, then write
   `\x1b[HAPP_BENCH_END\r\n` and request the cursor position with
   `\x1b[6n`. Stop after receiving `\x1b[2;1R`. Count only payload bytes.
4. For each workload in each launch, discard three warmups and keep 11
   durations. Pool the 10 launches per app as [shown below](#pooling-macos-pty-runs).

This Python 3 example checks the exact workload bytes against the saved
hashes. It does not launch any apps. Run it from the repository root.

```sh
python3 - <<'PY'
import hashlib
import json
from pathlib import Path

record = json.loads(Path("benchmarks/results/macos-pty-throughput-v2.7.2-2026-12-16.json").read_bytes())
patterns = {
    "ascii": b"The quick brown fox jumps over the lazy dog 0123456789 ABCDEFGHIJ\r\n",
    "ansi": b"\x1b[38;2;80;180;240mcolored output\x1b[0m normal text 0123456789 ABCDEFGHIJ\r\n",
    "cjk": "漢字 日本語 한국어 e\u0301 log 0123456789\r\n".encode("utf-8"),
    "long-lines": b"long wrapped line 0123456789 " + b"x" * 485 + b"\r\n",
}
for name, line in patterns.items():
    payload = line * (record["configuration"]["bytes_target"] // len(line))
    fixture = record["workloads"][name]
    assert len(payload) == fixture["payload_bytes"]
    assert hashlib.sha256(payload).hexdigest() == fixture["payload_sha256"]
    print(name, len(payload), fixture["payload_sha256"])
PY
```

## Rebuild the PTY chart

From the repository root, use Python 3.9 or later and the standard
library to redraw the SVG from the two published timing blocks.
This verifies the chart without running a new benchmark.

```sh
python3 benchmarks/plot-pty.py | cmp - docs/images/macos-pty-throughput.svg
```

The [plotter](plot-pty.py) checks the release, app list and launch
positions, then reads the labels and build numbers from the timing records.
Each dot represents one transfer. Vertical offsets separate overlapping
dots. The thin line spans the full range, the thick bar spans the middle
50% and the ring marks throughput at the median elapsed time.

## Pooling macOS PTY runs

The [2.7.2 app comparison](../docs/PERFORMANCE.md#macos-pty-throughput)
uses two five-round blocks with the launch order reversed in the second
block. Each app occupies each position once per block. Across both blocks,
each app immediately follows every other app twice within a round.
All apps in a round receive the same workload order.

Pool all 110 durations per app and workload before taking the median.
Compute the geometric mean from the four unrounded rates. This example
prints the table and compares AkiTTY with the fastest other app overall.

```sh
python3 - <<'PY'
import json
from pathlib import Path
from statistics import geometric_mean, median

base = Path("benchmarks/results")
blocks = [json.loads((base / f"macos-pty-throughput-v2.7.2-2026-12-16{suffix}.json").read_bytes())
          for suffix in ("", "-repeat")]
a, b = blocks
assert a["apps"] == b["apps"] and a["host"] == b["host"]
assert a["apps"]["akitty"]["release_tag"] == "v2.7.2"
runs = a["runs"] + b["runs"]
assert len(runs) == 50
rates = {app: [] for app in ("akitty", "ghostty", "cmux", "alacritty", "kitty")}
assert rates.keys() == a["apps"].keys()
for workload, fixture in a["workloads"].items():
    for app in rates:
        rows = [r["timings"][workload] for r in runs if r["app"] == app]
        assert all(row["payload_sha256"] == fixture["payload_sha256"] and
                   row["bytes"] == fixture["payload_bytes"] for row in rows)
        times = [ns for row in rows for ns in row["elapsed_ns"]]
        assert len(rows) == 10 and all(len(r["elapsed_ns"]) == 11 for r in rows)
        assert len(times) == 110 and min(times) > 0
        rates[app].append(fixture["payload_bytes"] * 1e9 / (2**20 * median(times)))
    print(workload, {app: round(v[-1], 2) for app, v in rates.items()})
means = {app: geometric_mean(v) for app, v in rates.items()}
print("MiB/s", {app: round(v, 2) for app, v in means.items()})
best = max((app for app in rates if app != "akitty"), key=means.get)
print(best, f"{means['akitty'] / means[best] - 1:+.2%}")
PY
```

### Paired release checks

The [zero-scrollback](results/macos-pty-paired-v2.7.2-2026-12-16.json)
and [5,000-line](results/macos-pty-scrollback-v2.7.2-2026-12-16.json)
controls used the same payloads as the chart. Each setting has 12 pairs,
six in each launch order, with nine measured transfers per workload per
launch. The two settings alternated their order between rounds.
The `akitty` and `akitty_v271` entries in these controls identify the
current and previous downloads by release tag and executable hash.

The [additional workloads](results/macos-pty-mixed-v2.7.2-2026-12-16.json)
used six pairs with 5,000 lines of scrollback. The [generator](pty-mixed.py)
builds 1,024 distinct updates per pattern and repeats that block up to
8 MiB. Use the same PTY procedure, including the four initial cursor
probes, and substitute the new payloads for the timed workloads.

```sh
python3 - <<'PY'
import json
import runpy
from pathlib import Path
from statistics import geometric_mean, median

base = Path("benchmarks/results")
mixed = runpy.run_path("benchmarks/pty-mixed.py")["metadata"]()
for group in ("paired", "scrollback", "mixed"):
    record = json.loads((base / f"macos-pty-{group}-v2.7.2-2026-12-16.json").read_bytes())
    rates = {app: [] for app in ("akitty_v271", "akitty")}
    for key, fixture in record["workloads"].items():
        if group == "mixed":
            assert all(fixture[k] == v for k, v in mixed[key].items())
        for app in rates:
            rows = [r["timings"][key] for r in record["runs"] if r["app"] == app]
            assert all(row["bytes"] == fixture["payload_bytes"] and
                       row["payload_sha256"] == fixture["payload_sha256"] for row in rows)
            times = [t for row in rows for t in row["elapsed_ns"]]
            assert len(times) == (54 if group == "mixed" else 108) and min(times) > 0
            rates[app].append(fixture["payload_bytes"] * 1e9 / (2**20 * median(times)))
        print(group, key, f"{rates['akitty'][-1] / rates['akitty_v271'][-1] - 1:+.2%}")
    print(group, "overall", f"{geometric_mean(rates['akitty']) / geometric_mean(rates['akitty_v271']) - 1:+.2%}")
PY
```

Each `process_cpu_ns` sample covers the AkiTTY process. For CPU time in
milliseconds per MiB, divide its median in nanoseconds by one million and
by the payload size in MiB. This excludes the child writing the stream.
Use the foreground probe separately to measure presentation and input.

For older data, see the [2.7.1 pooling instructions](https://github.com/defai-digital/akitty/blob/v2.7.2/benchmarks/README.md#pooling-macos-pty-runs).

## Workspace output and input

The [workspace presentation results](../docs/PERFORMANCE.md#persistent-workspace-presentation)
include the raw sample sequences and the separate outcomes on two display modes.
Run `python3 scripts/test_workspace_benchmarks.py` to check those measurements.

Use an unlocked Apple Silicon Mac and the pinned build tools. Leave the
temporary window in focus. Select a screen by its zero-based index in
`NSScreen.screens`. The default is the primary screen. The window must
fit within its visible area. Always report the display mode and scale.

```sh
AKITTY_NATIVE_PROBE_SCREEN=0 bash scripts/benchmark-native.sh --workspace build/grouped.json 100
AKITTY_NATIVE_PROBE_SCREEN=0 bash scripts/benchmark-native.sh --workspace-single build/single.json 100
```

Each invocation builds an optimized app, a private daemon and a small C
program that takes the place of each PTY's shell. It runs two scenes.

1. **Output** uses one visible PTY. A separate FIFO signals the producer
   without sending keyboard input or asking the terminal to poll. The
   producer reads the system uptime clock just before formatting and
   writing a unique marker. Timing starts at that clock reading.
2. **Input under output** sends a synthetic Return event through the
   foreground AppKit window. Timing starts at dispatch and includes
   the round trip through the PTY. Eight unfocused, visible producers
   each write batches of eight lines and sleep for 8 ms per batch.
   The grouped run puts the foreground and seven other panes on one
   workspace connection and the eighth producer on a second one.
   `--workspace-single` uses nine separate workspaces for this scene.

Both scenes use a fixed arrangement of native terminal views in a
1,200 × 800 point window, Menlo 13 and 512 lines of scrollback. Timing
ends at the first positive Metal [presentation timestamp](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime)
for the exact snapshot revision carrying the marker. The benchmark
checks the producer time against dispatch and observation and allows
one outstanding marker. The measurements cover the application and
display pipeline. They exclude physical keyboard and panel response.

Schema 2 matches draw start, command submission and GPU completion to
the presented frame ID within the marked revision. Times are in
milliseconds relative to dispatch. The completion callback can arrive
after the display timestamp. Keep negative differences. The first draw
and first completion IDs help identify redraws of the same revision.
Schema 1 selected the earliest completion for the **revision**, so its
completion-to-presentation difference can span two draws. The latency
percentiles use the presentation timestamp in both versions.

After receiving the marker the probe allows one second for presentation
and matching callbacks. It waits for callbacks from submissions that
could have appeared earlier. It counts invalid presentations separately.
An incomplete marker, even during warmup, or more than 32 tracked frame
IDs for one marker fails the run and leaves the raw report without
percentiles for that scene.

Each scene retains three warmups followed by 3–100 measured rows. Use
`latency_field` to select the timing column, skip only the warmups and
calculate nearest-rank percentiles. `gap_ms` records the actual time
between triggers. The target intervals are a repeating schedule. The
host and daemon CPU percentages each use one logical core as 100% and
exclude relay processes and producers. RSS readings bracket the measured
interval. They do not measure peak usage or long-run growth. Inspect the
notification counters for fallback, dropped work or failed snapshots.

For a paired comparison with 2.7.3, copy the current `benchmark-native.sh`,
`rust-toolchain.sh`, `native-pipeline.swift`, `native-input-trace.swift`
and `workspace-*` benchmark sources into their respective locations in
an isolated 2.7.3 checkout. Run `--workspace-single` on both revisions.
Alternate the version run first. Compare the same display, grid sizes,
grouping and sample counts. Keep grouped results separate.

## Workspace frame CPU

Use `scripts/pair-workspace-frames.py` on macOS to isolate daemon work
with identical screen content. The host and the eight synthetic writers
run in separate processes. Each writer uses a private FIFO for triggers
and emits sixteen numbered lines per batch with a distinct pane prefix.
The driver requests eight compact 35 × 7 screens with binary cells
at 29 batches per second. It
checks the expected rows, sequence, revisions and encoding, hashes each
screen stream including the warmup and requires each pane to match
the same pane in every trial. A full frame and a partial frame that
omits a blank row have different payloads. Mixing them across builds
would change the measured work, so the driver rejects that comparison.
The eight streams must remain distinct.
These measurements exclude AppKit, visible presentation and human input.

Build the three helper binaries in a fresh local clone. Run from the
repository root on a revision containing the driver.

```sh
lab=$(mktemp -d)
git clone --quiet --no-hardlinks . "$lab/src"
(
  set -eu
  source scripts/rust-toolchain.sh
  export MACOSX_DEPLOYMENT_TARGET=27.2 CARGO_BUILD_JOBS=3
  cd "$lab/src"
  for rev in 683897e 995b788 62e5da1; do
    git switch -q --detach "$rev"
    git rev-parse HEAD
    cargo build --release --locked -p akitty-core --bin akitty-workspace
    cp target/release/akitty-workspace "$lab/$rev"
  done
)
python3 -IB scripts/pair-workspace-frames.py "$lab/683897e" "$lab/995b788" "$lab/62e5da1" "$lab/ready"
python3 -IB scripts/pair-workspace-frames.py "$lab/683897e" "$lab/995b788" "$lab/62e5da1" "$lab/early" --early
python3 -IB scripts/pair-workspace-frames.py --report "$lab/early/paired.json"
```

Each comparison has eight rounds by default. Each round uses the
preceding revision (`before`), the frame I/O change (`after`), 2.7.3
without notification requests (`poll`), and a second run of the
`before` binary (`repeat`). Trial order rotates and reverses so each
role appears twice in each position. The poll control fetches screens
at the same fixed rate, unlike the older app's timer.

The default schedule sends `wait_update` after the trigger at collection
time. The `--early` schedule sends it before the trigger. Both schedules
consume the setup notification first. In the early case the driver
fails if a reply is already readable just before the trigger. These labels
describe the client's send order. They do not establish the instant a
worker entered or left a wait. A missing notification, missed cadence
or inconsistent screen fails the comparison. Each trial also checks that
the same daemon is alive with the same descriptor and thread counts.
Preserve failed attempts. If repeating a comparison, run the complete
schedule in a new directory. The driver writes each completed trial to
a separate file. It writes `paired.json` only when the full schedule
completes. A timing failure stops the run and writes `incomplete.json`
with the completed trials and every sample from the interrupted phase
through the failure. If a batch failed before producing a sample, the
archive identifies that batch and retains the preceding samples. Failed
post-trial checks keep the rejected trial separate. The report command
rejects incomplete data.

Each trial discards twenty warmup batches from CPU timing. It reads
the daemon's cumulative user and kernel counters around the next ten
seconds, converts the difference to microseconds and divides by the
number of measured screens. Samples record nanoseconds relative to the
trial's monotonic start and the sum of the eight response payload sizes.
Inspect all pairs, including the repeated control, before attributing
any difference to frame handling.

## Hidden workspace resources

Use this probe to compare a fully attached app during silence and
continuous output. It needs an Apple Silicon Mac with a GUI session.
The instrumented app never shows its window or takes keyboard focus.
It creates a private daemon and uses the real native views and PTYs.

```sh
bash scripts/benchmark-native.sh --workspace-hidden 32 8 build/hidden-32.json 60
python3 scripts/check-workspace-resources.py build/hidden-32.json
```

The arguments are total panes (1, 8 or 32), panes per workspace (1 or 8),
a new report path and seconds per phase (3–100, default 60). Older
single-pane builds support only group size 1. Each view uses an 800 × 420
point frame, Menlo 13 and 512 lines of scrollback. The probe waits for
every client to be ready, settles for three seconds and measures idle
time. Then each [client](workspace-counter.c) writes eight colored rows
every 100 ms. After ten seconds of warmup, all views must have 512
lines of history. Two extra seconds
after the measured interval keep the client active at the last sample.
Every active pane must advance between successive samples and show its
final row count. A producer that misses an entire tick fails the run.
The app checks for unexpected exits, relays, fallback, failed snapshots
and rejected work. Once the measurement ends, the host sends a stop
byte to each client and checks that every client exits with status zero.

Each N-second phase has N+1 samples. Use the elapsed time between the
actual endpoints for cumulative CPU and snapshot rates. The application
total covers the host, daemon and all data and notification relays.
Each logical CPU is 100%. Memory is the median of the instantaneous
process sums in MiB. Report physical footprint and RSS separately,
since summed RSS counts shared pages more than once. Schema 2 measures
the synthetic clients separately. Do not include them in application
cost. One-second samples do not establish peak memory or energy usage.

For a comparison with 2.7.3, copy the same harness files listed above
to that checkout, including `workspace-counter.c`, `workspace-trace.swift` and
`workspace-resources.swift`. Run the first two commands in the respective
baseline and candidate checkouts with different absolute paths for the
saved probes. Keep both build directories, which contain the linked
frameworks, available for the whole experiment. Use new paths for each
experiment.

```sh
AKITTY_NATIVE_PROBE_SAVE_APP=/tmp/base.app bash scripts/benchmark-native.sh --workspace-hidden 32 1 build/base.json 7
AKITTY_NATIVE_PROBE_SAVE_APP=/tmp/current.app bash scripts/benchmark-native.sh --workspace-hidden 32 1 build/current.json 7
python3 scripts/pair-workspace-resources.py /tmp/base.app /tmp/current.app build/background-pairs --rounds 12 --seconds 30
python3 scripts/report-workspace-resources.py build/background-pairs/paired.json
```

The runner measures one pane per workspace at 1, 8 and 32 panes, reversing
both build order and workload order every round. It retains each raw report
and log, checks workload and executable digests, and saves completed pairs
in `paired.json`. Before starting, it writes the planned number of rounds,
workload sizes and seconds per phase. A truncated run cannot pass as
a shorter run, even if it stopped between two complete rounds. A failed
second measurement preserves the first report under
`interruption.preceding`. Logs stay in the local run directory.

If the probe stops after sampling has started, look for a sibling
`*.json.incomplete` file. It contains the endpoints collected before
failure, with a different scope and no completion record. The comparison
does not use them. When preserving an interrupted measurement, include
this object as `interruption.partial_endpoints` alongside its reason.
The reporter checks these rows against the planned workload and prints
the excluded sample counts. An exit without a status leaves the cause unknown.
If process accounting fails, the diagnostic names the phase, sample,
elapsed time, process role and counter or system call. A child number
is its one-based position among the sorted process IDs for its role.
It cannot identify a pane. Keep the failing sample out of the report
even when some roles have already returned counters.

After a producer counter fails, the probe allows up to one second for
a connected hidden pane to report an exit. It records the first observed
exit separately, even when the status is unknown. The exit does not
identify the failed process or establish why the counter failed. Cancellation
stops this extra observation. The original failure stands and the probe
never retries the sample or admits a partial row.

The synthetic client uses these exit codes for failed runs.

| Code | Observation |
| ---: | --- |
| 20 | PTY setup failed. |
| 21 | The ready marker could not be written. |
| 22–23 | The start byte or duration was invalid. |
| 24–25 | The clock or sleep operation failed. |
| 26 | Batch output failed. |
| 27 | The client first observed the due time at least one tick late. |
| 28 | The client woke earlier but reached the end of the batch at least one tick late. |
| 29–30 | Writing the completion marker failed or the client did not receive the expected stop byte. |

When available, the probe reports a one-based tick and two offsets in
nanoseconds from its scheduled time. The second offset includes formatting,
output and any scheduling delays. It cannot isolate time blocked on a write.
The deadline remains 100 ms, including the warmup and final two seconds.

To check the same workload outside the terminal app, use a probe that
you built locally with the current producer. Use a separate measurement
window for this control.

```sh
python3 scripts/check-workspace-counter.py /tmp/current.app --panes 8 --seconds 100 > build/plain-pty.json
```

This opens ordinary PTYs and drains each one directly. For a comparison
interval of 100 seconds, the control holds idle for 103 seconds including
settling time. Each producer runs for 112 seconds including warmup and
the final two seconds. The report records all three durations. The control
checks the ready marker, silence, every numbered and colored line, the
completion marker, a clean exit after the stop byte and the absence of
trailing bytes. The app probe observes screen snapshots. It checks pane
progress during the measured interval, the final marker and exit code.
Only the plain control checks the raw stream and the duration from
trigger to marker. Confirm that the producer digest matches the paired
reports. The control tests the client under
the local scheduler. It cannot measure the cost of the app or identify
the cause of an earlier interruption.

Compare the two builds within each pair before taking
the median of the relative changes. Report absolute CPU levels as well,
especially for small idle values. Run eight-pane groups separately.

The reporter checks timestamps, alternating order, client and executable
identities, notification mode and every interval of every pane. It expects
complete rounds. Each metric includes both absolute medians and the median
and range of the within-pair percentage changes. With a zero baseline the
relative statistics are null. The same command reads the compact
[background measurements](../docs/PERFORMANCE.md#hidden-workspace-cpu-and-memory).
The archive lists every sample field in order in `sample_columns`.
For interrupted runs, `--include-interrupted` shows the failure and
summarizes complete pairs only. Keep each attempt separate. Check the
declared plan against the original command for older raw files that lack
one. The reporter cannot infer missing whole rounds in those files.

## Closing fully covered windows

The [covered-window measurements](../docs/WORKSPACE_QUALIFICATION.md#fully-covered-windows)
exercise the debug AppKit host with a private daemon and five real shells.
For each of 1,000 cycles the [XCTest probe](workspace-occluded.swift)
opens an actual window, checks the original pane order, focus and shell
responses, then requires the window to be completely occluded before
closing. It stops if the window becomes visible at that check. Use a
dedicated Mac where the window will stay covered for the entire run.
The probe makes no changes to screen lock, power or display preferences.

From the current repository root in Bash, copy the probe into an isolated
checkout of the measured revision. Each invocation needs a fresh empty
output file. Use `revision=8f40f57` for the earlier build. For the strict
run set `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` instead of unsetting it.

```sh
(
  set -e
  revision=96571df
  trial=$(mktemp -d)
  git clone --quiet --local --no-checkout . "$trial/source"
  git -C "$trial/source" checkout --quiet --detach "$(git rev-parse "$revision")"
  cp benchmarks/workspace-occluded.swift "$trial/source/macos/Tests/AkittyKitTests/WorkspaceOccludedLifetimeProbe.swift"
  cd "$trial/source"
  source scripts/rust-toolchain.sh
  export MACOSX_DEPLOYMENT_TARGET=27.2 AKITTY_RUST_LIB_DIR="$PWD/target/debug"
  cargo build --workspace --locked
  AK_CLOSE_RECORD=$(mktemp "$trial/close.XXXXXXXX")
  export AK_CLOSE_RECORD
  printf 'Observations in %s\n' "$AK_CLOSE_RECORD"
  unset LIBDISPATCH_COOPERATIVE_POOL_STRICT
  swift test --package-path macos --filter WorkspaceTests/testRepeatedCloseOnOccludedDisplay
)
```

Require one passing test and exactly 1,000 rows. The five tab-separated
columns give the round, elapsed nanoseconds, nanoseconds from the close
call until detach was observed, host thread count and host RSS in KiB.
The last two values are sampled after a further 100 ms. No terminal text
is written to the series. The measurements include work in the test host
and do not measure visible frame latency. Keep traced runs separate.
Use `python3 -IB scripts/test_workspace_reports.py` in the current checkout
to validate the seven archived series without running the window test.

## Workspace scrollback and memory

On macOS, use a clean build of each helper. The following loop takes
one observation after every detach. It needs room for 32 PTYs at once.
Keep a separate file for every workload and build.

```sh
cargo build --workspace --locked
scripts/build-app.sh release
for build in debug release; do
  helper=target/debug/akitty-workspace
  if [ "$build" = release ]; then helper=build/Akitty.app/Contents/MacOS/akitty-workspace; fi
  for workload in quiet-100 rewrite-100 clear-0 clear-100 clear-400; do
    python3 -IB scripts/workspace-retention.py --helper "$helper" \
      --output "${workload%-*}" --history "${workload##*-}" --rounds 1000 \
      >"build/retention-$build-$workload.json"
  done
done
```

Each run starts a fresh daemon, eight groups of four shells and one
listing connection that stays open throughout. The driver checks the
saved layout and reads three rows from each shell after every attachment.
`quiet` sends no input, `rewrite` returns the cursor home before printing
and `clear` erases the screen first. Only the latter adds history.
The fixed sequence uses no user commands or terminal contents.

The [macOS sampler](workspace-retained.c) reads RSS, physical footprint,
descriptors and thread counts for the test daemon. It rejects truncated
descriptor counts and a changed process start time. The driver checks
that all test shells exited and allows one additional thread after
cleanup. Compare the early and late median windows separately. A
completed workload still requires review of memory growth. For the
measured build order, thresholds and raw samples see
[the comparison](../docs/PERFORMANCE.md#memory-during-repeated-workspace-attachment).

## Foreground Metal timings

The [2.7.1 foreground comparison](../docs/PERFORMANCE.md#akitty-271-foreground-checks)
used a release-mode probe from each tag. On an unlocked Apple Silicon Mac,
run this from a clean checkout of each version. The probe opens a window
and sends synthetic input to its own terminal views. Leave the window in
focus during the run. Use a fresh output path for each run.

```sh
AKITTY_NATIVE_PROBE_SCENES=single-typing,four-ascii-burst,four-unicode-scroll,four-unicode-burst,four-unicode-typing \
  bash scripts/benchmark-native.sh build/foreground-1.json 60
```

The command shows the first pair's scene order. For the other three,
follow `scene_order` in the [recorded runs](results/native-v2.7.1-2026-12-16.json).
Alternate the version that runs first in each pair. We used the same
compiled probe for each version's four launches. Each scene discards
three warmups. For the latency columns, pool each version's valid
`event_to_present_ms` samples per scene, sort them and take ranks 120
and 228 of 240. For the paired CPU change, divide 2.7.1's process CPU
percentage by 2.7.0's within each pair, subtract one and take the median
of those four relative changes.
