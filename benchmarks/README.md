# Reproducible Native/WASM VT benchmark

From the repository root, with the pinned Rust toolchain and Node installed:

```sh
bash scripts/benchmark.sh --samples 30 --rounds 64 --output build/quality/baseline.json
```

Output files are created exclusively; choose a new filename for another run. Both engines consume the same
[synthetic workload manifest](workloads.json): ASCII, ANSI colors, Unicode, long logical lines and alternate-screen
changes. Each sample starts from a fresh 120x40 terminal with 1,000 history rows, feeds repeated approximately
8 KiB chunks, then measures a narrow/restore resize pair. Three warmup samples are discarded per workload/engine.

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

From the AkiTTY root, run the comparison on an otherwise idle machine.

```sh
python3 benchmarks/reference/compare.py build/ghostty-vt-1.0.1.xcframework.zip \
  build/reference.json --dev /path/to/ghostty/zig-out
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
for the workload definitions and limitations.

## Pooling macOS PTY runs

The [development comparison](../docs/PERFORMANCE.md#macos-pty-throughput)
includes raw per-launch nanosecond timings for two balanced blocks on the
same host. To reproduce the table from the repository root with Python 3,
pool the timed samples for each workload **before** taking its median.
`akitty` identifies the development executable and `akitty_v270` the signed
release. The comparison uses the fastest other application's geometric
mean across all four workloads. An individual row can have a different
leader.

```sh
python3 - <<'PY'
import json
from pathlib import Path
from statistics import geometric_mean, median

base = Path("benchmarks/results")
blocks = [json.loads((base / f"macos-pty-post-270-2026-12-15{suffix}.json").read_bytes())
          for suffix in ("", "-repeat")]
a, b = blocks
assert a["apps"] == b["apps"] and a["host"] == b["host"]
runs = a["runs"] + b["runs"]
rates = {app: [] for app in a["apps"]}
for workload, fixture in a["workloads"].items():
    for app in rates:
        rows = [r["timings"][workload] for r in runs if r["app"] == app]
        assert all(row["payload_sha256"] == fixture["payload_sha256"] and
                   row["bytes"] == fixture["payload_bytes"] for row in rows)
        times = [ns for row in rows for ns in row["elapsed_ns"]]
        assert len(rows) == 12 and len(times) == 108 and min(times) > 0
        rates[app].append(fixture["payload_bytes"] * 1e9 / (2**20 * median(times)))
    print(workload, {app: round(v[-1], 2) for app, v in rates.items()})
means = {app: geometric_mean(v) for app, v in rates.items()}
print("MiB/s", {app: round(v, 2) for app, v in means.items()})
best = max((app for app in rates if not app.startswith("akitty")), key=means.get)
for ref in (best, "akitty_v270"):
    print(ref, f"{means['akitty'] / means[ref] - 1:+.2%}")
PY
```

Each `process_cpu_ns` sample covers the AkiTTY process. For CPU time in
milliseconds per MiB, divide its median in nanoseconds by one million and
by the payload size in MiB. This excludes the child writing the stream.
Use the foreground probe separately to measure presentation and input.
