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

The [2.7.1 native and WASM run](../docs/PERFORMANCE.md#akitty-271-native-rust-and-webassembly)
uses the command at the top of this page with the clean `v2.7.1` sources.
Its [raw timings](results/native-wasm-v2.7.1-2026-12-16.json) include both
the feed and the narrow/restore pair.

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

## Pooling macOS PTY runs

The [2.7.1 app comparison](../docs/PERFORMANCE.md#macos-pty-throughput)
includes raw per-launch nanosecond timings for two balanced blocks on the
same host. To reproduce the table from the repository root with Python 3,
pool the timed samples for each workload **before** taking its median.
`akitty` and `akitty_v270` identify the signed 2.7.1 and 2.7.0 downloads.
The two files record archive and executable hashes for both versions.
The comparison uses the fastest other application's geometric
mean across all four workloads. An individual row can have a different
leader.

```sh
python3 - <<'PY'
import json
from pathlib import Path
from statistics import geometric_mean, median

base = Path("benchmarks/results")
blocks = [json.loads((base / f"macos-pty-throughput-v2.7.1-2026-12-16{suffix}.json").read_bytes())
          for suffix in ("", "-repeat")]
a, b = blocks
assert a["apps"] == b["apps"] and a["host"] == b["host"]
assert a["apps"]["akitty"]["release_tag"] == "v2.7.1"
assert a["apps"]["akitty_v270"]["release_tag"] == "v2.7.0"
runs = a["runs"] + b["runs"]
assert len(runs) == 72
rates = {app: [] for app in a["apps"]}
for workload, fixture in a["workloads"].items():
    for app in rates:
        rows = [r["timings"][workload] for r in runs if r["app"] == app]
        assert all(row["payload_sha256"] == fixture["payload_sha256"] and
                   row["bytes"] == fixture["payload_bytes"] for row in rows)
        times = [ns for row in rows for ns in row["elapsed_ns"]]
        assert len(rows) == 12 and all(len(r["elapsed_ns"]) == 9 for r in rows)
        assert len(times) == 108 and min(times) > 0
        rates[app].append(fixture["payload_bytes"] * 1e9 / (2**20 * median(times)))
    print(workload, {app: round(v[-1], 2) for app, v in rates.items()})
means = {app: geometric_mean(v) for app, v in rates.items()}
print("MiB/s", {app: round(v, 2) for app, v in means.items()})
best = max((app for app in rates if not app.startswith("akitty")), key=means.get)
for ref in (best, "akitty_v270"):
    print(ref, f"{means['akitty'] / means[ref] - 1:+.2%}")
PY
```

The [5,000-line scrollback control](results/macos-pty-scrollback-v2.7.1-2026-12-16.json)
uses the same calculation on one file with only the two AkiTTY releases.
Each version has six launches and 54 samples per workload. Compare the
versions directly for this control.

To recompute the [separate launch comparison](../docs/PERFORMANCE.md#separate-run-with-the-ghostty-command-line-launcher),
replace `macos-pty-throughput-v2.7.1` in the snippet with
`macos-pty-throughput-cli-v2.7.1`. Keep the two launch methods separate.

Each `process_cpu_ns` sample covers the AkiTTY process. For CPU time in
milliseconds per MiB, divide its median in nanoseconds by one million and
by the payload size in MiB. This excludes the child writing the stream.
Use the foreground probe separately to measure presentation and input.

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
