# Performance measurements and history

This log records the machine, workload, result and decision for each
experiment. Check the commit and settings before comparing measurements.
The PTY and reference engine sections put recent measurements first.
Native Mac app and browser rendering need separate measurements.

**Current headline results**

- [Persistent workspace presentation](#persistent-workspace-presentation)
  measures local output and foreground input with eight busy panes on
  120 Hz and 30 Hz displays. [Workspace PTY and headless checks](#workspace-pty-and-headless-checks)
  cover two separate sets of 24 pairs against 2.7.3.
- [Hidden workspace CPU and memory](#hidden-workspace-cpu-and-memory)
  compares background updates at 1, 8 and 32 panes. The separate
  [shutdown test](#daemon-memory-after-workspace-shutdown) follows
  one daemon through 500 sets of 32 new shells.
- [macOS PTY throughput](#macos-pty-throughput) compares the signed 2.7.2 download
  with four other terminals. [Paired release checks](#paired-release-checks)
  measure the effect of upgrading with and without scrollback.
- [Ultra throughput](#ultra-throughput-with-several-busy-sessions) compares the
  Standard and Ultra settings with 1 to 32 sessions printing at once.
- [Several busy windows](#several-busy-windows-in-five-terminals) compares both
  settings with four other terminals, including simulated agents.
- [Reference engine throughput](#reference-engine-throughput) compares headless
  parsing and grid updates with libghostty-vt, Alacritty and Kitty.
- [Earlier foreground checks](#akitty-271-foreground-checks) measure
  CPU use and presentation times during typing and scrolling.
- [Idle cost](#idle-cost) covers CPU and context switches with several idle windows.
- [Escape-heavy output](#escape-heavy-output-one-filter-scan-and-csi-eviction-without-allocation)
  measures colour logs, synchronized status lines and cursor-addressed redraws,
  which the engine limits while plain output reaches the PTY limit.
- The [benchmark harness](../benchmarks/README.md) explains how to reproduce
  the native and WASM engine benchmark.

Rejected experiments are kept with their measurements so they are not retried
without new evidence, for example the
[rejected Unicode scroll experiment](#rejected-unicode-scroll-experiment).

## Persistent workspace presentation

On 18 December 2026 UTC, an Apple M3 Max with 128 GiB of memory ran
macOS 27.2.1, Xcode 27.3, Swift 6.4.4 and Rust 1.100.1. The
[raw traces](../benchmarks/results/workspace-macos-2026-12-18.json)
cover all 13 runs in order. Each sample follows `sample_columns`.
There are 2,080 measured presentations and 78 warmups, all matched to
the marker's snapshot revision. None was missing. The machine also ran a
separate 32-PTY endurance test throughout. These are local measurements
on one machine with five displays connected.

The [benchmark](../benchmarks/README.md#workspace-output-and-input) used
the same 1,200 × 800 point window, 2× scale, Menlo 13 and 512 lines of
history on both builds. **Output** measures a single PTY from the
producer's timestamp to Metal presentation. **Input** starts with a
synthetic Return at the foreground window while eight visible background
PTYs emit output. The foreground grid was 148 × 23, each background
grid 35 × 7. This excludes the physical keyboard and panel response.

The schema 1 traces in this section match the first visible frame to
the marked revision. The GPU timestamp comes from the first completion
callback for that revision. Two draws can share a revision, so the
difference between these timestamps cannot establish how long a
specific drawable waited for presentation. The output and input
percentiles use the presentation timestamp directly.

- `base` is 2.7.3 at `62e5da1` with the current measurement code.
- `single` is `dbdf123` with one PTY per workspace. Four 120 Hz pairs
  alternated which version ran first.
- `grouped` is the same candidate. In the input scene, seven producers
  share the foreground workspace. One uses a second workspace. The
  single-PTY output scene stays unchanged.

Each table entry is the median of the per-run values. Each run retained
80 measured samples per scene after three warmups. Latencies are
nearest-rank percentiles in milliseconds. CPU uses one logical core as
100% and excludes relays and producers. RSS adds the host and daemon
readings at the end of the timed interval. It can count shared pages twice.

| Hz | Build | Scene | Runs | P50 | P95 | P99 | Host CPU % | Daemon CPU % | End RSS MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | base | Output | 4 | 35.85 | 40.63 | 43.18 | 9.43 | 0.94 | 94.63 |
| 120 | single | Output | 4 | 22.97 | 27.28 | 30.22 | 4.86 | 0.34 | 94.10 |
| 120 | grouped | Output | 2 | 22.94 | 27.66 | 32.52 | 5.05 | 0.35 | 94.15 |
| 120 | base | Input | 4 | 29.10 | 37.10 | 40.88 | 37.77 | 9.18 | 111.15 |
| 120 | single | Input | 4 | 23.06 | 31.74 | 36.05 | 38.42 | 9.59 | 112.80 |
| 120 | grouped | Input | 2 | 24.51 | 32.85 | 46.25 | 38.32 | 8.72 | 111.97 |
| 30 | base | Output | 1 | 84.17 | 98.57 | 99.25 | 8.65 | 0.43 | 94.83 |
| 30 | single | Output | 1 | 52.49 | 66.78 | 68.77 | 6.74 | 0.34 | 94.50 |
| 30 | grouped | Output | 1 | 47.95 | 65.06 | 81.32 | 5.92 | 0.33 | 94.66 |
| 30 | base | Input | 1 | 55.74 | 85.75 | 100.39 | 35.30 | 8.33 | 111.31 |
| 30 | single | Input | 1 | 53.69 | 68.80 | 73.82 | 38.06 | 9.48 | 113.77 |
| 30 | grouped | Input | 1 | 50.08 | 66.85 | 69.24 | 32.57 | 6.96 | 113.38 |

Across the four 120 Hz pairs, output P95 fell by 32.2–33.2% and input
P95 fell by 5.3–21.8%. The median paired change in combined CPU was
−49.4% for output and +1.8% for input. Input CPU increased by up to
6.4% combined and 11.8% for the daemon alone. Median paired end RSS
changed by −0.3% for output and +1.5% for input. These short windows
cannot establish long-term memory behavior or energy consumption.
Candidate counters recorded no fallback transitions, snapshot failures
or queue rejections in these intervals.

The proposed P95 targets of 50 ms for output and 100 ms for input
held in all six 120 Hz candidate runs. **Both 30 Hz output runs missed
50 ms.** On the external display the grouped output run had a 5.4 ms
P95 to the first GPU completion callback from dispatch. Its difference
from the presentation timestamp had a 62.3 ms P95. These are separate
distributions.
A single run per configuration on this display is insufficient to
establish a regression or a general display guarantee.

Run `python3 scripts/test_workspace_benchmarks.py` to verify the sample
counts, presentation times, CPU ratios and table against the raw values.

### Repeat with direct notifications

A second [13-run series](../benchmarks/results/workspace-macos-2ab39d0-2026-12-18.json)
on 18 December 2026 compared `62e5da1` with `2ab39d0`. Both builds used
the measurement sources from `2ab39d0` with identical grids, pacing,
sample counts and alternating order. The machine and displays were the
same. Other workspace endurance runs, including the AppKit reattachment
and hidden resource tests, continued during this series. Compare the two
builds within each series. The baseline itself varied between series.

The test matched all 2,080 measurements and 78 warmups to their
presentations. It uses fixed visible grids. The grouped run checks PTY
grouping without exercising the split view's divider geometry.

| Hz | Build | Scene | Runs | P50 | P95 | P99 | Host CPU % | Daemon CPU % | End RSS MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | base | Output | 4 | 29.56 | 40.25 | 46.00 | 7.37 | 0.55 | 92.34 |
| 120 | single | Output | 4 | 20.78 | 28.00 | 45.64 | 3.77 | 0.13 | 93.71 |
| 120 | grouped | Output | 2 | 20.59 | 27.76 | 35.42 | 3.68 | 0.13 | 94.19 |
| 120 | base | Input | 4 | 27.67 | 33.16 | 39.48 | 29.28 | 4.86 | 114.05 |
| 120 | single | Input | 4 | 23.16 | 31.44 | 33.58 | 29.37 | 5.56 | 116.56 |
| 120 | grouped | Input | 2 | 23.42 | 30.98 | 33.39 | 30.66 | 4.91 | 117.83 |
| 30 | base | Output | 1 | 84.65 | 98.83 | 99.40 | 7.02 | 0.19 | 93.16 |
| 30 | single | Output | 1 | 50.48 | 66.59 | 75.07 | 5.26 | 0.14 | 94.28 |
| 30 | grouped | Output | 1 | 50.09 | 66.10 | 67.88 | 5.03 | 0.14 | 94.38 |
| 30 | base | Input | 1 | 53.40 | 70.00 | 98.80 | 27.11 | 4.59 | 114.89 |
| 30 | single | Input | 1 | 50.04 | 66.41 | 70.35 | 29.57 | 6.13 | 117.02 |
| 30 | grouped | Input | 1 | 51.68 | 66.71 | 73.37 | 29.20 | 5.26 | 119.66 |

At 120 Hz, paired output P95 fell by 25.8–36.0% and input P95 fell by
3.0–12.4%. The median paired change in combined CPU was −50.7% for
output and +2.9% for input. End RSS changed by +1.4% and +1.3%,
respectively. The input scenario has a cost worth tracking separately.
**Daemon CPU rose in all four pairs**, by a median +13.3% relative
to the baseline. The difference between the two medians was 0.70
percentage points of one core. Each of the eight background panes
received about 29 hints per second. No fallback, snapshot failure
or queue rejection occurred.

Every 120 Hz candidate run met both proposed P95 targets. At 30 Hz,
input stayed below 100 ms, but output again exceeded 50 ms in both
configurations. For grouped output on that display the P95 difference
between first completion and presentation was 64.3 ms. One run per
configuration cannot characterize all displays.

### Repeat with grouped frame writes

The [third series](../benchmarks/results/workspace-macos-ed62246-2026-12-18.json)
repeats the comparison on 18 December 2026 UTC with `62e5da1` and
`ed62246`. The latter includes the workspace reader and small reply
changes in `995b788`. Both builds used the same Rust 1.100.1 toolchain
setup and the measurement sources from `ed62246`. The baseline runtime
was unchanged. The first two series had warnings from `rust-objcopy`
while stripping debug information from optimized baseline libraries.
Both fresh builds in this series completed without those warnings.
The hardware, display modes, pacing and run order were unchanged.
Concurrent workloads included the ongoing PTY and AppKit endurance
tests. All 2,080 measurements and 78 warmups matched their presentations.

| Hz | Build | Scene | Runs | P50 | P95 | P99 | Host CPU % | Daemon CPU % | End RSS MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 120 | base | Output | 4 | 31.19 | 40.06 | 44.88 | 6.81 | 0.53 | 92.64 |
| 120 | single | Output | 4 | 21.05 | 27.17 | 35.19 | 3.77 | 0.13 | 93.74 |
| 120 | grouped | Output | 2 | 20.99 | 26.90 | 31.23 | 3.77 | 0.13 | 93.57 |
| 120 | base | Input | 4 | 27.44 | 32.96 | 34.48 | 28.05 | 4.98 | 113.30 |
| 120 | single | Input | 4 | 23.39 | 31.22 | 33.59 | 29.75 | 4.67 | 116.79 |
| 120 | grouped | Input | 2 | 25.52 | 33.12 | 34.50 | 31.38 | 4.35 | 116.22 |
| 30 | base | Output | 1 | 84.34 | 98.22 | 99.25 | 7.14 | 0.19 | 93.30 |
| 30 | single | Output | 1 | 48.08 | 63.26 | 66.69 | 4.99 | 0.13 | 94.42 |
| 30 | grouped | Output | 1 | 48.76 | 65.43 | 69.22 | 5.01 | 0.12 | 94.30 |
| 30 | base | Input | 1 | 54.24 | 73.42 | 100.05 | 25.84 | 4.70 | 115.14 |
| 30 | single | Input | 1 | 49.71 | 66.43 | 74.24 | 28.62 | 4.71 | 117.62 |
| 30 | grouped | Input | 1 | 52.89 | 68.71 | 73.77 | 28.87 | 4.44 | 118.83 |

Across the four 120 Hz pairs with one PTY per workspace, output P95 fell by 27.4–34.7%
and input P95 fell by 3.8–7.9%. Median paired combined CPU moved by
−46.7% for output and +5.0% for input. End RSS moved by +1.2% and
+2.3% respectively. For input under load, daemon CPU fell in every
pair (median −5.6%, a difference of 0.30 percentage points between
the two medians). Host CPU rose in every pair. The daemon's end RSS
rose by more than 10% in two pairs. Each background pane received
about 29 hints per second without a fallback, failure or rejection.
Several changes separate the candidates in the two series. These
measurements cannot isolate the effect of any one change.

Both 120 Hz configurations met the proposed P95 targets in each run.
At 30 Hz the two output results exceeded 50 ms. The grouped run had a
63.2 ms P95 difference between first completion and presentation. Input
stayed under 100 ms. Each 30 Hz configuration has only one run.

## Workspace output across displays

On 18 December 2026 UTC the same Apple M3 Max and optimized binaries
from the [third series](#repeat-with-grouped-frame-writes) repeated
the [two scenes](../benchmarks/README.md#workspace-output-and-input)
on two external displays and the built-in display. The
[full traces](../benchmarks/results/workspace-displays-ed62246-2026-12-18.json)
retain 6,720 measured presentations and 252 warmups, with no missing
markers. The machine was also running PTY, AppKit reattachment and
background resource tests.

Each pair compares v2.7.3 (`62e5da1`, base) with `ed62246` (single)
using one PTY per workspace. The build running first alternated.
Each display then ran two grouped checks on the candidate. Only the
input scene changes layout for grouped runs. The 30 and 120 Hz modes
used 2× scaling. The 75 Hz mode used 1×. All used a 1,200 × 800 point
window and a 148 × 23 foreground grid. The input scene adds eight
35 × 7 background panes. The modes also differ in hardware and test
order, so the results cannot isolate refresh rate or scale.

Each cell shows the median across runs. Latencies are in milliseconds,
CPU uses one logical core as 100%, and end RSS sums the host and daemon.

| Hz | Build | Scene | Runs | P50 | P95 | P99 | Host CPU % | Daemon CPU % | End RSS MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 30 | base | Output | 4 | 83.98 | 98.56 | 99.21 | 8.02 | 0.24 | 93.09 |
| 30 | single | Output | 4 | 51.37 | 66.39 | 72.93 | 5.77 | 0.17 | 94.08 |
| 30 | grouped | Output | 2 | 51.37 | 67.96 | 71.29 | 5.65 | 0.16 | 94.12 |
| 30 | base | Input | 4 | 59.10 | 89.69 | 130.16 | 29.34 | 4.97 | 116.98 |
| 30 | single | Input | 4 | 54.85 | 73.32 | 155.38 | 28.95 | 5.34 | 118.77 |
| 30 | grouped | Input | 2 | 56.32 | 85.19 | 178.27 | 30.25 | 4.95 | 121.84 |
| 75 | base | Output | 4 | 32.78 | 40.81 | 52.06 | 6.63 | 0.41 | 92.88 |
| 75 | single | Output | 4 | 22.22 | 29.01 | 34.65 | 4.26 | 0.18 | 93.59 |
| 75 | grouped | Output | 2 | 21.17 | 29.16 | 31.69 | 3.95 | 0.16 | 93.20 |
| 75 | base | Input | 4 | 26.72 | 57.43 | 119.80 | 29.05 | 5.39 | 117.39 |
| 75 | single | Input | 4 | 23.66 | 34.46 | 43.30 | 30.62 | 5.46 | 118.16 |
| 75 | grouped | Input | 2 | 24.02 | 33.40 | 41.27 | 30.52 | 4.79 | 119.99 |
| 120 | base | Output | 10 | 30.14 | 39.79 | 41.12 | 7.78 | 0.67 | 92.73 |
| 120 | single | Output | 10 | 21.08 | 26.90 | 35.84 | 4.13 | 0.17 | 93.69 |
| 120 | grouped | Output | 2 | 20.65 | 27.42 | 38.99 | 4.05 | 0.16 | 93.17 |
| 120 | base | Input | 10 | 27.94 | 33.87 | 39.86 | 29.94 | 5.73 | 115.04 |
| 120 | single | Input | 10 | 24.00 | 32.44 | 36.69 | 31.67 | 5.52 | 116.55 |
| 120 | grouped | Input | 2 | 24.05 | 31.75 | 90.01 | 30.91 | 4.95 | 118.77 |

Changes are relative to the matching baseline trial. Each column
summarizes changes within pairs. CPU sums host and daemon. The last
column counts pairs where the daemon alone ended more than 10% above
the baseline daemon's RSS.

| Hz and scene | Paired P95 | P95 range | Combined CPU | Combined RSS | Daemon RSS | Daemon RSS >10% |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 30 Hz Output | -32.8% | -33.0% to -31.3% | -28.4% | +1.1% | +1.8% | 0/4 |
| 30 Hz Input | -21.7% | -40.7% to +24.3% | +1.8% | +1.6% | +3.0% | 1/4 |
| 75 Hz Output | -30.2% | -34.1% to -24.3% | -36.7% | +0.8% | +2.2% | 0/4 |
| 75 Hz Input | -35.4% | -70.3% to -4.7% | +3.6% | +1.3% | +5.3% | 0/4 |
| 120 Hz Output | -32.5% | -34.1% to -30.2% | -49.5% | +1.1% | +1.4% | 0/10 |
| 120 Hz Input | -4.4% | -14.1% to -0.8% | +3.3% | +1.0% | +0.4% | 0/10 |

- **Output** met the proposed 50 ms P95 in all 18 candidate runs at
  75 and 120 Hz. All six 30 Hz runs missed it, ranging from 65.93
  to 68.67 ms.
- **Input** met the proposed 100 ms P95 in all 24 candidate runs.
  Some individual Return events still took over 100 ms. The counts
  were 7/480 at 30 Hz, 2/480 at 75 Hz and 2/960 at 120 Hz, counting
  both candidate layouts. The slowest took 260.63 ms at 30 Hz.
  With 80 samples, each trial's nearest-rank P99 is its maximum.
- **Resources** varied across pairs. For input the combined CPU rose
  by more than 10% in one 75 Hz pair (+10.77%) and one 120 Hz pair
  (+10.11%). Daemon RSS rose by more than 10% in one 30 Hz input pair
  (+10.5%). None of the ten 120 Hz input pairs repeated the earlier
  daemon increases above 10%. Short runs do not establish long-term
  memory stability.

## Workspace presentation by frame

The [follow-up traces](../benchmarks/results/workspace-frames-visible-ed62246-2026-12-18.json)
use the same M3 Max, display modes, window, grids and concurrent
endurance tests as the [previous comparison](#workspace-output-across-displays).
The host objects, helper and producer still come from the paired builds
of `62e5da1` and `ed62246`. The helper and producer digests match those
in the earlier records. Only the probe changed. To reproduce, use the
[workspace benchmark](../benchmarks/README.md#workspace-output-and-input)
from `0ddcf8a` with `benchmarks/workspace-producer.c` from `ed62246`.

The new probe matches the draw, command submission and GPU completion
callback to the **same frame ID** as the displayed marker. It waits for
outstanding callbacks that could change which frame appeared first. A
callback timestamp includes handler scheduling. It does not measure the
exact time the GPU finished. A negative difference is retained if the
callback ran after the reported presentation.

The run order was fixed in advance. There were eight alternating pairs
at 30 Hz and four pairs each at 75 and 120 Hz. Each set ended with two
grouped checks. The 38 runs on 18 December 2026 UTC returned 6,080
measured samples and 228 warmups.

The four stage columns show output P50 / P95 in milliseconds, using
the median of each run's nearest-rank percentiles. Each row counts how
often the last stage took longer than one nominal refresh period.
The final two columns give end-to-end P95 for output and for foreground
input with eight busy panes. Stage percentiles cannot be added together.

| Hz | Build | Producer → draw | Draw → submit | Submit → callback | Callback → display | Over one period | Output P95 | Input P95 |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 30 | base | 22.87 / 35.11 | 0.03 / 0.05 | 1.29 / 3.75 | 61.84 / 62.78 | 599/640 | 98.55 | 71.60 |
| 30 | single | 1.57 / 3.31 | 0.03 / 0.05 | 1.05 / 3.14 | 46.66 / 62.32 | 579/640 | 65.82 | 68.15 |
| 30 | grouped | 1.59 / 3.13 | 0.03 / 0.05 | 1.01 / 2.45 | 47.26 / 62.19 | 149/160 | 65.98 | 69.79 |
| 75 | base | 12.44 / 20.98 | 0.03 / 0.05 | 1.34 / 3.79 | 17.78 / 22.17 | 304/320 | 38.81 | 36.05 |
| 75 | single | 1.69 / 3.22 | 0.03 / 0.05 | 1.10 / 2.85 | 18.15 / 24.20 | 277/320 | 27.87 | 31.98 |
| 75 | grouped | 1.68 / 3.21 | 0.03 / 0.06 | 1.08 / 3.20 | 18.69 / 24.81 | 135/160 | 29.93 | 31.71 |
| 120 | base | 12.46 / 16.53 | 0.03 / 0.05 | 1.38 / 3.82 | 14.61 / 22.49 | 320/320 | 39.00 | 35.01 |
| 120 | single | 1.68 / 3.45 | 0.03 / 0.05 | 1.01 / 2.88 | 19.04 / 22.64 | 320/320 | 28.12 | 32.23 |
| 120 | grouped | 1.73 / 3.19 | 0.03 / 0.05 | 1.08 / 4.57 | 17.98 / 21.95 | 160/160 | 27.13 | 32.26 |

The paired columns compare single with base and exclude grouped checks.
CPU and RSS combine host and daemon. The last column isolates daemon
RSS. Changes are medians of within-pair percentages. At 30 Hz only, the
exploratory interval uses 20,000 bootstrap samples of eight whole pairs
with replacement. Each scene resets Python's `random.Random(6242026)`,
uses `choices` in round order and takes the 2.5th and 97.5th percentiles
of the resampled medians. This describes these pairs on one machine.

| Mode and scene | P95 change | P95 range | 95% interval | CPU | RSS | Daemon RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 30 Hz Output | -33.3% | -34.3% to -31.3% | -33.7% to -31.3% | -27.7% | +1.3% | +2.0% |
| 30 Hz Input | -4.9% | -15.9% to +4.7% | -11.2% to -1.2% | +6.9% | +2.3% | +3.6% |
| 75 Hz Output | -27.8% | -32.3% to -22.8% | — | -32.4% | +1.2% | +2.0% |
| 75 Hz Input | -11.9% | -18.5% to +0.8% | — | +5.0% | +2.0% | +6.6% |
| 120 Hz Output | -27.8% | -31.8% to -19.9% | — | -49.3% | +1.2% | +1.7% |
| 120 Hz Input | -7.1% | -14.7% to -3.5% | — | +3.7% | +2.0% | +6.3% |

- In all measured samples, the first observed draw and the first
  completion callback belonged to the frame displayed. None had a
  negative completion-to-display difference.
- **30 Hz still misses the 50 ms output target.** For the single
  candidate, output to the completion callback had a median P95 of
  5.83 ms. The callback-to-display interval alone had a median P95 of
  62.32 ms. This locates the delay after submission on this setup.
  It does not identify the cause or justify changing display settings.
- Every candidate run at 75 and 120 Hz met the output target. Input
  stayed within 100 ms in all candidate samples in this series. The
  earlier slow samples remain in the previous comparison. The two
  series ran at different times, so their differences cannot measure
  the effect of instrumentation alone.
- Combined CPU and RSS stayed within the proposed 10% increase in each
  pair. At 75 Hz the daemon alone used 13.43% more end RSS in the
  third input pair. No other pair exceeded 10% for daemon RSS.

### Presentation experiments at 30 Hz

The [26 development runs](../benchmarks/results/workspace-presentation-30hz-cd19926-2026-12-21.json)
on an external 30 Hz display produced **no output P95 within 50 ms**.
The window measured 1,200 × 800 points at 2× on the same M3 Max.
The output scene used one pane. The input scene added eight busy panes.
Other endurance tests were running. The first six trials on 18 December
used `d5a0418`. The remaining 20 on 21 December used `cd19926` with
per-frame timing. The experiments used private builds of the renderer
and benchmark driver. The eight confirmation runs shared one driver
and executable. Only those runs form matched pairs.

- Limiting drawable buffers to two, presenting with a transaction,
  disabling sync on the test layer, requesting an immediate draw or
  presentation time, and waiting for command scheduling all missed.
- Three display link trials returned no usable presentation timestamp
  for 110 measured markers per scene. They have no latency percentile.
  A different probe with repeated draws recorded 132.46 ms output P95.
  The trials did not isolate which change produced valid timestamps.
- The lowest initial output P95 was 59.92 ms. This path drew immediately,
  waited for scheduling, presented inside a transaction and requested a
  flush on the main queue. The test measured all four changes together.

Four alternating pairs repeated the last comparison. Each run recorded
80 samples per scene after three warmups. The first two numeric columns
show medians of the four P95 values in milliseconds. The last column
uses differences within each pair.

| Scene | Stock | With flush | Median paired difference |
| --- | ---: | ---: | ---: |
| Output | 64.53 | 65.01 | +1.11 |
| Input under load | 66.80 | 65.14 | −1.74 |

Flush changed output P95 by +2.31, -0.09, -1.21 and +3.74 ms in run
order. Two pairs favored each approach. The interval from GPU completion
callback to presentation had a P95 above 50 ms in every completed
per-frame output trial. Input improved slightly but the
median paired increase in host CPU for that scene was 11.21%.
Combined host and daemon CPU rose by more than 10% in two input pairs.
We kept the existing rendering path. The result applies to this setup.
It does not establish a minimum latency for other 30 Hz displays.

## Hidden workspace CPU and memory

These local AppKit measurements compare v2.7.3 (`62e5da1`) and development
builds on an Apple M3 Max with 128 GiB of memory, macOS 27.2.1, Xcode 27.3,
Swift 6.4.4 and Rust 1.100.1. The
[background probe](../benchmarks/README.md#hidden-workspace-resources)
uses one PTY per workspace so both versions can run the same workload.
Every pane has a hidden 98 × 20 grid, Menlo 13 and 512 lines of history.
After an idle interval, each synthetic PTY client writes 80 colored rows
per second. The active interval starts after ten seconds of warmup.
There is no agent inference or visible GPU presentation in these results.

The application totals include the native host, daemon and relay processes.
CPU is a percentage of one logical core. Memory columns show MiB and
take the median of the process sums sampled once per second. Summed RSS
can count shared pages multiple times. Schema 2 also records the synthetic
clients' costs separately. Their resource use is excluded from the tables.

**How to read the tables.** The two absolute values in each cell are
medians across trials, baseline first. Changes in parentheses are medians
of the percentage changes within matched pairs. They can differ from
dividing the displayed medians. The CPU range gives the smallest and
largest paired changes. Both build and pane-count order alternate.

### Background updates with tab status and pane labels

[All 36 pairs](../benchmarks/results/workspace-background-2026-12-18.json)
compare `4dda207` with the baseline. Each size has 12 pairs, with 30
seconds per phase. Label storage was off. Both probes include more specific
diagnostics for failed sample checks.

| Panes | Phase | CPU (% of one core) | CPU change range | Footprint (MiB) | RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | idle | 0.127 → 0.033 (-74.9%) | -79.6% to -69.7% | 20.07 → 20.41 (+1.5%) | 72.99 → 74.03 (+1.6%) |
| 1 | active | 0.241 → 0.174 (-26.9%) | -41.1% to +5.8% | 21.30 → 21.42 (+1.4%) | 74.66 → 74.63 (+1.5%) |
| 8 | idle | 0.912 → 0.138 (-84.8%) | -87.9% to -81.3% | 36.60 → 37.54 (+2.5%) | 118.08 → 120.18 (+1.7%) |
| 8 | active | 1.781 → 1.434 (-23.2%) | -45.1% to -9.9% | 48.18 → 48.71 (+1.4%) | 130.35 → 132.12 (+1.3%) |
| 32 | idle | 3.552 → 0.503 (-84.8%) | -88.4% to -75.2% | 91.42 → 94.23 (+3.1%) | 271.31 → 275.73 (+1.6%) |
| 32 | active | 7.837 → 6.369 (-21.4%) | -33.2% to +2.7% | 135.03 → 137.02 (+1.5%) | 315.92 → 319.48 (+1.2%) |

### Removing the extra notification process

The [exploratory build](../benchmarks/results/workspace-relays-2026-12-18.json)
at `03f810e` used two relay processes per pane, one for data and one for
output notifications. At 32 active panes, the paired medians increased
by 60.9% for CPU, 44.2% for physical footprint and 62.0% for summed RSS.
That first attempt used four pairs per size, 20 seconds per phase and
schema 1. The baseline toolchain failed to strip debug symbols. Use these
figures only to understand why the implementation changed.

In the [first direct subscription run](../benchmarks/results/workspace-direct-2026-12-18.json)
at `441a9fa`, the host received local updates directly and retained one
data relay per workspace. Both builds used matching toolchain scripts.
Each size has 12 pairs, with 30 seconds per phase.

| Panes | Phase | CPU (% of one core) | CPU change range | Footprint (MiB) | RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | idle | 0.177 → 0.041 (-77.9%) | -86.0% to +39.9% | 20.39 → 20.50 (+0.9%) | 73.04 → 74.10 (+1.4%) |
| 1 | active | 0.292 → 0.222 (-31.9%) | -63.2% to +16.6% | 21.69 → 21.83 (+0.8%) | 74.91 → 75.91 (+1.4%) |
| 8 | idle | 1.095 → 0.184 (-84.0%) | -87.1% to -80.8% | 36.65 → 37.52 (+2.4%) | 118.35 → 120.03 (+1.5%) |
| 8 | active | 2.333 → 1.587 (-25.5%) | -51.3% to +45.8% | 48.55 → 48.95 (+1.5%) | 130.62 → 132.41 (+1.4%) |
| 32 | idle | 4.106 → 0.559 (-86.1%) | -89.9% to -74.6% | 91.28 → 93.86 (+2.8%) | 271.25 → 275.38 (+1.5%) |
| 32 | active | 9.233 → 6.545 (-23.1%) | -49.4% to +32.8% | 135.35 → 137.24 (+1.5%) | 316.18 → 319.60 (+1.0%) |

### Longer background intervals with fixed layouts

The [pane movement build](../benchmarks/results/workspace-background-longer-2026-12-18.json)
at `97a04be` kept its layouts fixed and labels off. Both probes used a
continuous clock and checked sample spacing from the start of the idle
period. Each of 12 pairs per size used 100 seconds per phase. All 36
pairs used less application CPU during active output, with changes as
small as −0.1% for 32 panes.

| Panes | Phase | CPU (% of one core) | CPU change range | Footprint (MiB) | RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | idle | 0.136 → 0.028 (-78.4%) | -83.9% to -43.1% | 19.85 → 20.27 (+1.9%) | 72.94 → 74.17 (+1.9%) |
| 1 | active | 0.233 → 0.177 (-28.1%) | -40.5% to -7.0% | 21.13 → 21.53 (+1.9%) | 74.83 → 76.23 (+1.9%) |
| 8 | idle | 0.799 → 0.130 (-84.3%) | -85.3% to -75.1% | 36.29 → 37.21 (+2.5%) | 117.91 → 120.09 (+1.9%) |
| 8 | active | 1.705 → 1.380 (-21.8%) | -31.0% to -0.9% | 47.76 → 48.57 (+2.1%) | 130.05 → 132.81 (+2.0%) |
| 32 | idle | 3.436 → 0.493 (-85.7%) | -89.7% to -82.9% | 90.77 → 94.07 (+3.6%) | 270.88 → 275.88 (+1.8%) |
| 32 | active | 7.126 → 5.587 (-23.5%) | -35.4% to -0.1% | 133.87 → 136.23 (+2.1%) | 315.17 → 319.10 (+1.4%) |

To check whether application totals mask a larger daemon increase, the
next table isolates daemon RSS during active output. The full interval
uses samples 0 through 100. The last two columns compare the builds
within each half using the same paired method. No pair increased daemon
RSS by over 10% across the full interval.

| Panes | Daemon RSS (MiB) | Change | Range | Over 10% | Seconds 1–50 | Seconds 51–100 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 9.02 → 9.05 | +0.4% | -0.2% to +1.6% | 0/12 | +0.4% | +0.4% |
| 8 | 20.55 → 20.45 | -0.6% | -2.9% to +2.0% | 0/12 | -0.0% | -0.6% |
| 32 | 56.10 → 56.66 | +0.8% | -1.3% to +1.7% | 0/12 | +1.0% | +0.8% |

### Interrupted attempts and limits

Two attempts with the same `6bd4a64` probe stopped during an eight-pane
v2.7.3 baseline trial. The [first attempt](../benchmarks/results/workspace-background-interrupted-2026-12-18.json)
completed seven pairs. The [repeat](../benchmarks/results/workspace-background-repeat-2026-12-18.json)
completed 25 pairs. The older error message covered both pane state and
sampling cadence. It cannot identify which check failed. Both archives
preserve all returned measurements and the first failure separately.
Neither contributes to the completed runs above.

In the [first measurement with frame changes](../benchmarks/results/workspace-background-frames-latest-stopped-2026-12-18.json)
at `ed62246`, four pairs completed. The eight-pane candidate in the
second round reported a client exit in pane 1 at its first active
observation, following 100 seconds idle and ten seconds of warmup.
The old probe recorded no exit code. The available evidence cannot
identify why the client exited or when during the transition it did so.
These partial results are excluded from the complete comparisons.

The [second measurement at `ed62246`](../benchmarks/results/workspace-background-frames-late-wake-2026-12-18.json)
used the [producer diagnostics](../benchmarks/README.md#hidden-workspace-resources)
from `ef4ba16` for both builds. Five pairs finished. During the sixth
pair, the single-pane candidate finished and the **baseline** stopped
at active sample 83. The client exited with status 27. At tick 924 the
first clock reading at or after the deadline was already 138,812,541 ns
late. The reading after output was 138,829,625 ns late. The difference
was 17,084 ns. This tick had already missed the 100 ms limit before
writing. The offsets do not identify the cause or explain the earlier
candidate exit.

The archive retains the unpaired candidate, 101 idle endpoints and
83 active endpoints from the failed baseline. The reader checks the
order and progress of retained endpoints and excludes the whole
interrupted pair. Neither attempt qualifies a full comparison.

The follow-up plan, set before the final comparison, is to run the
same producer on plain PTYs once at each pane count during the busy
period. After the shorter endurance tests finish, run one more complete
comparison with the 72-hour runs and the 24-hour and 48-hour project fixtures
still in progress. Keep both app bundles, the 12-round order, 100-second
intervals, default scheduling priority and tick limit fixed. Stop on
the first failure. Do not replace pairs or combine attempts. If the
third attempt stops early, the comparison at this revision is inconclusive.
Separate control runs cannot by themselves identify the cause of a
scheduling delay.

The [plain PTY control](../benchmarks/results/workspace-plain-pty-2026-12-18.json)
ran on the same Mac between 20:21 and 20:33 UTC on 18 December. Other
endurance tests continued. One group ran at a time. The 41 clients used
the same executable digest as the second attempt. All exited with status
zero. The reader matched every byte and checked for trailing output.
Times in seconds cover the start trigger to the receipt of the final
marker, including warmup and the two extra seconds.

| PTYs | Rows | Matched bytes | Min | Median | Max |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 8,960 | 250,920 | 112.008 | 112.008 | 112.008 |
| 8 | 71,680 | 2,007,360 | 112.001 | 112.004 | 112.010 |
| 32 | 286,720 | 8,029,440 | 112.000 | 112.004 | 112.010 |

These checks exercised the producer directly, without a workspace
daemon, AppKit view or renderer. They cover 41 client runs over three
short intervals. The paired study schedules 984 client runs across 72
measurements. The control does not rule out occasional late wakes.

The [third and final attempt](../benchmarks/results/workspace-background-frames-final-stopped-2026-12-19.json)
ran on 19 December from 03:38 to 04:20 UTC after the shorter tests had
ended. The three 72-hour tests and both project fixtures were active.
The executable and driver hashes matched the second attempt. The archive
adds the time of each trial launch and the one-, five- and fifteen-minute
system load averages sampled at launch. The one-minute readings ranged
from 4.22 to 10.35. These observations do not measure the load at a
particular producer tick.

Five pairs and the next single-pane candidate finished. The single-pane
baseline stopped at active sample 15. At tick 242 the producer was already
127,181,958 ns late before writing and 127,200,166 ns late after writing.
The 18,208 ns difference again leaves the delay before output unexplained.
The archive includes the unpaired candidate, the baseline's 101 idle
endpoints and 15 active endpoints. **The 12-round comparison at `ed62246`
is inconclusive.** All three attempts remain separate and excluded from
the completed comparisons above.

On 21 December 2026, the [comparison with `d373439`](../benchmarks/results/workspace-background-stopped-d373439-2026-12-21.json)
ran from 18:40 to 19:34 UTC on the same Mac. Seven of 36 pairs finished,
three with one pane and two each with eight and 32 panes. One-minute
load averages at launch ranged from 3.46 to 18.49. In the third eight-pane
baseline trial, the probe reported that process accounting was unavailable.
It preserved 101 idle and 88 active endpoints. The message did not identify
the process or the failed system call. The cause is unknown. The runner
stopped at the first failure, leaving the comparison inconclusive.

A separate layout experiment used `d373439` on both sides. It compared
one pane per workspace with groups of eight for 30 seconds per phase.
Five of 12 pairs finished. In the next 32-workspace trial, the first
producer reported waking 233,135,250 ns late at tick 419 after the probe
had collected all 31 active endpoints. That trial failed the completion
check. Neither experiment contributes to the tables above.

Run `python3 scripts/report-workspace-resources.py` with an archive path
to recompute the statistics. Add `--include-interrupted` to inspect an
incomplete attempt. The archives preserve each one-second observation,
time, workload and executable digest. Some other qualification jobs were
running on this Mac, and individual CPU deltas vary substantially. These
short samples cannot establish 24–72 hour growth, energy use or behavior
on lower-memory hardware. For longer lifecycle tests see
[workspace qualification](WORKSPACE_QUALIFICATION.md).

## Workspace frame CPU

**Inconclusive.** On 18 and 19 December 2026 UTC the M3 Max attempted
four [daemon comparisons](../benchmarks/README.md#workspace-frame-cpu).
Each required 32 trials, rotating the order of four roles across eight
rounds. We compared `683897e` with the frame transport changes at
`995b788`, repeated `683897e` as a control and requested the same screens
from `62e5da1` without notifications (poll). The old app polled at a
different rate. Other endurance tests were active on this Mac.

In one schedule the client sent notification requests before triggering
output. In the other it sent them at collection time. Both requested eight
35 × 7 screens 29 times per second, with 20 warmup batches and 290 measured
batches per trial. All 52 completed trials had the same eight distinct
screen hashes. Each attempt stopped at the first timing violation.
The table gives offsets from the start of the affected batch in milliseconds.
The latest permitted trigger was 25.862 ms and the latest end was 51.724 ms.

| Attempt | Wait sent | Trials completed | Round and role | Batch | Trigger | End | Late by |
| --- | --- | ---: | --- | ---: | ---: | ---: | ---: |
| [18 Dec](../benchmarks/results/workspace-frames-incomplete-2026-12-18.json) | Before output | 22 | 6 repeat | 109 | 17.482 | 51.803 | 0.079 |
| [18 Dec](../benchmarks/results/workspace-frames-incomplete-2026-12-18.json) | At collection | 17 | 5 repeat | 7 | 40.871 | 44.774 | 15.009 |
| [19 Dec](../benchmarks/results/workspace-frames-incomplete-2026-12-19.json) | Before output | 9 | 3 poll | 269 | 28.156 | 35.672 | 2.294 |
| [19 Dec](../benchmarks/results/workspace-frames-incomplete-2026-12-19.json) | At collection | 4 | 2 repeat | 252 | 26.454 | 35.818 | 0.592 |

These four runs used the driver at `229a76b`. We assembled a JSON array
per date, before-output first and collection-time second. Each entry
contains all completed trial files in execution order. Its `incomplete`
object combines the round and role from the last progress line with
the batch number, time origin and single sample from the error message.
Earlier batches in the aborted trial were not saved. None of the
four attempts covered the full rotation. The partial data cannot establish
the effect of the transport changes on CPU or identify the cause of the
delays. The [hidden workspace measurements](#hidden-workspace-cpu-and-memory)
use a separate workload.

After changing the driver to retain the interrupted phase, we ran two
[one-second recording checks](../benchmarks/results/workspace-frames-capture-2026-12-19.json)
on 19 December. One round completed in the before-output check. In the
collection-time check the second trial stopped at measured batch 18.
The linked array contains the new driver's `paired.json` and
`incomplete.json` in that order. The second entry's `incomplete.samples`
includes all 17 earlier measured batches and the delayed trigger.
These short checks test recording and rejection of incomplete data only.

For a final check, wait until the endurance and project tests have ended.
Over one minute, record the one- and five-minute system load averages
every 15 seconds. Proceed only if both stay below eight on this 16-core
Mac for all five readings. Otherwise leave the comparison inconclusive.
Run the before-output schedule once, followed by the collection-time
schedule once. Keep the same binaries, timing limits, priority and trial
order. Record the interrupted phase through any missed batch. Only
interpret CPU if both schedules complete. Do not substitute trials,
combine attempts or retry.

## Memory during repeated workspace attachment

The [short debug runs](WORKSPACE_QUALIFICATION.md#moving-live-panes-between-tabs)
grew more than 10% in resident memory early on. To separate the effects
of attaching, updating a screen and retaining its previous contents,
we ran the same five workloads on debug and packaged release helpers
built from `10647a8`. Each run attached to 32 original PTYs in eight
workspaces 1,000 times. The
[raw measurements](../benchmarks/results/workspace-retention-2026-12-18.json)
include all 10,000 rounds on the M3 Max on 18 December 2026 UTC.

The [probe](../benchmarks/README.md#workspace-scrollback-and-memory)
checked every shell PID and history count on a fixed 100 × 30 grid.
`quiet` read a stationary screen, `rewrite` replaced three rows in place
and `clear` erased the display before writing the same three rows.
Erasing retained three lines per round up to the cap. All 320,000
checks agreed with the expected row counts. Only the daemon was sampled,
after detaching the writers. No AppKit host or renderer was running in
these fixtures.

Footprint values are medians in MiB for rounds 11–20, 91–100, 101–200
and 901–1,000 in that order. Early changes compare the first two
windows. Late changes compare the last two. Each build and workload
combination ran once.

| Build | Output | Cap per PTY | Footprint (MiB) | Early RSS | Late RSS | Late footprint |
| --- | --- | ---: | --- | ---: | ---: | ---: |
| Release | quiet | 100 | 13.23 → 13.23 → 13.23 → 13.28 | +0.00% | +0.26% | +0.35% |
| Debug | quiet | 100 | 13.95 → 13.95 → 13.95 → 13.95 | +0.00% | +0.00% | +0.00% |
| Debug | clear | 0 | 14.16 → 14.47 → 14.56 → 14.78 | +1.46% | +1.00% | +1.50% |
| Release | clear | 0 | 13.35 → 13.64 → 13.70 → 13.78 | +1.57% | +0.42% | +0.57% |
| Release | rewrite | 100 | 13.27 → 13.48 → 13.63 → 13.77 | +1.15% | +0.75% | +1.03% |
| Debug | rewrite | 100 | 14.13 → 14.42 → 14.47 → 14.58 | +1.39% | +0.50% | +0.76% |
| Debug | clear | 400 | 17.39 → 33.92 → 41.03 → 41.25 | +66.96% | +0.45% | +0.53% |
| Release | clear | 400 | 16.40 → 32.38 → 39.28 → 39.39 | +74.41% | +0.25% | +0.28% |
| Release | clear | 100 | 16.41 → 20.72 → 20.73 → 20.84 | +20.07% | +0.42% | +0.53% |
| Debug | clear | 100 | 17.26 → 21.64 → 21.69 → 21.84 | +17.87% | +0.54% | +0.72% |

The 100-line history filled in round 34. The 400-line history took
134 rounds, so even the 101–200 window includes some growth. Both
builds crossed the early 10% RSS threshold only when retaining cleared
lines. The quiet runs changed by at most 0.26% in late RSS. These
results show that filling bounded history can account for substantial
early growth. They cannot establish the cause of every earlier result
or rule out slower growth over days.

All detached samples had 294 descriptors and 67 threads, including one
open listing connection. After each run the daemon returned to six
descriptors. Three threads remained compared with two at startup.
The driver checked for a surviving original PID, a remaining child
and any listed workspace before terminating its private daemon.

## Daemon memory after workspace shutdown

**One Mac run exceeded the 10% RSS threshold.** The daemon's resident
set grew 52.177% between the specified windows while its physical
footprint fell 19.549%. RSS stayed between 68,080 and 68,224 KiB in
cycles 301–500. The original comparison still counts. On Linux both
resident and anonymous memory fell slightly.

On 19 December 2026 UTC each diagnostic used a fresh private daemon
from `8acf561` and started 16,000 shells in 500 groups of 32. The M3 Max
running macOS 27.2.1 used eight workspaces of four panes. The Linux ARM64
container used four workspaces of eight panes. Other tests ran at the
same time. The [records](../benchmarks/results/workspace-cleanup-8acf561-2026-12-19.json)
include the samples, executable and driver digests and UTC intervals.
Run `python3 scripts/test_workspace_benchmarks.py` to recompute the
summary from those records.

The diagnostics called `run` in [workspace-soak.py](../scripts/workspace-soak.py)
with 500 cycles, six seconds per cycle, a 0.5-second input interval and
reattachment every third batch. The ordinary command line caps cycles
at 100. After each group the same cleanup checks verified an empty
workspace list, no surviving child and settled thread and descriptor
counts. The driver then recorded `ri_phys_footprint` on macOS or
`RssAnon` from the daemon's proc status on Linux. Each group left five
descriptors and two threads, including the child reaper.

All memory values are in KiB. Each run has ten blocks of 50 cycles.
After the first 100 cycles, flag growth above 10% from the first
remaining median to the last, or an increase in six or more of the
seven steps. The peak covers all 500 post-cleanup samples.

| Run | Measure | 101–150 | 451–500 | Change | Rises | Peak |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Mac | RSS | 44,832 | 68,224 | +52.177% | 5/7 | 68,224 |
| Mac | Physical footprint | 6,384 | 5,136 | -19.549% | 3/7 | 22,560 |
| Linux | RSS | 22,988 | 22,810 | -0.774% | 2/7 | 30,560 |
| Linux | Anonymous RSS | 19,760 | 19,582 | -0.901% | 2/7 | 27,332 |
| Mac with vmmap | RSS | 41,360 | 42,768 | +3.404% | 5/7 | 42,784 |
| Mac with vmmap | Physical footprint | 5,840 | 6,016 | +3.014% | 5/7 | 21,328 |

All three runs verified 192,000 output samples each. The Mac runs
verified 16,000 workspace reattachments each and Linux verified 8,000.
The second Mac run also sampled `vmmap -pages -summary` after cycle 1
and every 50 cycles. The malloc zones reported 890 allocations and
about 85 KiB allocated at all 11 observations. From cycles 150 to 500,
resident pages in those zones rose from 2,179 to 2,268 and dirty pages
fell from 1,280 to 1,203. Pages were 16 KiB. No sampled malloc zone
total showed swapped pages. The `Malloc Small (empty)` category
rose from 1,810 to 1,896 resident pages in the same interval.

Inspecting the maps can briefly pause the daemon. This separate run
did not reproduce the first Mac's RSS increase or establish its cause.
These observations cannot rule out a leak or establish memory use
during a continuous 72-hour workload.

### Repeat after the hangup changes

On 21 December 2026 UTC we repeated the
[three runs](../benchmarks/results/workspace-cleanup-e5aa971-2026-12-21.json)
at `e5aa971` with fresh daemons. This build changed how AkiTTY waits for
foreground jobs and drains output when a pane closes. Other endurance
tests ran concurrently. The two systems used different split layouts,
so compare each run with its own early samples. Each run checked
192,000 output samples and 500 complete shutdowns. Each Mac run verified 16,000 reattachments.
Linux verified 8,000. Each daemon settled at five file descriptors and
two threads after every cycle.

| Run | Measure | 101–150 | 451–500 | Change | Rises | Peak |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Mac | RSS | 41,360 | 43,520 | +5.222% | 7/7 | 43,520 |
| Mac | Physical footprint | 5,712 | 5,008 | -12.325% | 4/7 | 20,448 |
| Linux | RSS | 23,382 | 22,942 | -1.882% | 3/7 | 34,732 |
| Linux | Anonymous RSS | 20,154 | 19,714 | -2.183% | 3/7 | 31,504 |
| Mac with vmmap | RSS | 39,952 | 43,744 | +9.491% | 5/7 | 43,744 |
| Mac with vmmap | Physical footprint | 5,384 | 5,168 | -4.012% | 1/7 | 22,368 |

In the first Mac run, RSS rose in all seven comparisons. The 5.222%
increase stayed below 10% and triggered the separate trend warning.
RSS stayed between 42,976 and 43,520 KiB in cycles 301–500. Physical
footprint fell by 12.325%. Linux recorded no growth or trend flags.

The separate Mac run with `vmmap` showed 890 allocations, about 85 KiB
allocated and no swapped pages in the malloc zones at all 11 readings.
Between cycles 150 and 500, resident pages rose from 2,129 to 2,330
and dirty pages rose from 1,232 to 1,525. The `Malloc Small (empty)`
category rose from 1,690 to 1,867 resident pages. These separate
observations do not explain the 52.177% RSS increase in the first study
or establish memory usage while the shells run continuously.

### Two thousand shutdowns on one Mac daemon

**The output count check failed.** On 21 December a private Mac helper
at `d373439` completed 2,000 shutdowns. Each cycle allowed six seconds
to start eight workspaces of four panes and verify output. The driver
expected 768,000 samples. It stopped at the count check before writing the actual count,
the reattachment total or the cycle timestamps. The workload can
produce fewer samples when startup or a reattachment takes longer.
The journal cannot identify the cause. Keep this run out of the
successful workload totals.

The [journal](../benchmarks/results/workspace-cleanup-d373439-2026-12-21.json)
retains all 2,000 resource observations, 41 allocator readings and eight
idle measurements. Each shutdown left no workspaces or child processes,
five descriptors and two threads. Other endurance tests ran at the
same time. Each row covers 500 cycles and compares median memory in
the third and tenth 50-cycle blocks, in KiB. The rise counts cover
all seven steps between those blocks.

| Cycles | RSS | Change | Rises | Physical footprint | Change | Rises |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1–500 | 42,848 → 45,280 | +5.676% | 5/7 | 7,536 → 4,944 | -34.395% | 2/7 |
| 501–1,000 | 45,328 → 57,136 | +26.050% | 4/7 | 4,960 → 5,248 | +5.806% | 2/7 |
| 1,001–1,500 | 57,344 → 57,408 | +0.112% | 2/7 | 5,088 → 5,152 | +1.258% | 2/7 |
| 1,501–2,000 | 57,408 → 57,440 | +0.056% | 1/7 | 5,152 → 5,184 | +0.621% | 1/7 |

**RSS crossed the 10% threshold.** The second group of 500 also
crossed the 5% advisory level for physical footprint. Between cycles
850 and 900, RSS rose from 47,456 to 57,120 KiB. In the same interval,
`vmmap` counted 2,153 then 2,754 resident pages in `Malloc Small (empty)`,
an increase of 601 pages of 16 KiB each. Dirty pages in that category
rose by 15. All 41 allocator samples reported 890 allocations and
about 85 KiB allocated.

From cycles 101–150 to 1,951–2,000, RSS grew 34.055% and physical
footprint fell 31.210%. Comparing the first and last 100 cycles of the
second half gave +0.518% and +2.208% respectively. Across eight idle
readings over 15 minutes, RSS held at 57,440 KiB and physical footprint
at 5,184 KiB. The smaller increases in the second half leave the earlier
growth unexplained. These counters alone cannot establish or rule out a leak.

This run used `ps` for RSS and a separate reader for physical footprint.
The [contributor diagnostic](../CONTRIBUTING.md#check-memory-after-workspace-shutdown)
starts a helper with a minimal environment, reads both counters with
the same program and timestamps the final shutdown before the idle
period. Keep its results separate.

### Repeating 2,000 shutdowns with one counter reader

The [repeat](../benchmarks/results/workspace-cleanup-1d8619d-2026-12-21.json)
on 21 December used the same helper bytes from the `1d8619d` app in a
fresh process. The diagnostic ran with `--cycles 2000 --vmmap` and
other endurance tests were active. All 768,000 output checks and
64,000 workspace reattachments completed. Each shutdown left five
descriptors, two threads and no child processes. The total of
13,774.541 seconds includes 15 minutes of idle observation.

**The memory check flagged both the first 500 cycles and the overall
increase.** The first eight medians used for comparison rose at every
step. From cycles 101–150 to 1,951–2,000, RSS grew 11.007% and physical
footprint fell 40.304%. The diagnostic exited with status 1. The
`result` field describes the shell checks. See `review.flags` for the
two memory findings. The table uses the same windows and units as above.

| Cycles | RSS | Change | Rises | Physical footprint | Change | Rises |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1–500 | 38,448 → 40,944 | +6.492% | 7/7 | 8,416 → 5,280 | -37.262% | 1/7 |
| 501–1,000 | 42,160 → 42,304 | +0.342% | 2/7 | 5,296 → 4,928 | -6.949% | 0/7 |
| 1,001–1,500 | 42,304 → 42,576 | +0.643% | 4/7 | 4,928 → 4,960 | +0.649% | 2/7 |
| 1,501–2,000 | 42,576 → 42,680 | +0.244% | 2/7 | 4,960 → 5,024 | +1.290% | 2/7 |

Comparing cycles 1,001–1,100 with 1,901–2,000 gave +0.756% RSS and
+0.974% physical footprint. All 41 allocator readings showed 928 live
allocations totaling about 91 KiB. During the idle interval, RSS went
from 42,736 to 42,720 KiB and physical footprint stayed at 5,072 KiB.
The later readings do not explain the early growth. This trial measures
an empty daemon between groups of shells. A continuous workload with
live shells has its own [duration checks](WORKSPACE_QUALIFICATION.md#review-a-72-hour-run).

### Five hundred shutdowns with the signed 2.8.0 helper

On 21 December 2026 UTC the same Mac ran [500 cycles](../benchmarks/results/workspace-cleanup-3483855-2026-12-21.json)
using the helper from the public archive at `3483855` and the same
counter reader as the 2,000-cycle repeat. This run omitted `--vmmap`.
Each cycle used eight workspaces with four shells each. All 192,000
output checks and 16,000 reattachments succeeded. After each shutdown
the daemon had five descriptors and two threads. The run took
4,110.462 seconds including 15 minutes idle.

**RSS rose on all seven comparisons.** The diagnostic returned status 1
with `rss_kib.1-500.trend`. The table shows the medians for cycles
101–150 and 451–500 in KiB, and counts increases between consecutive
50-cycle medians after the first 100 cycles.

| Cycles | RSS | Change | Rises | Physical footprint | Change | Rises |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1–500 | 40,512 → 42,352 | +4.542% | 7/7 | 6,888 → 4,960 | -27.991% | 1/7 |

At both ends of the idle interval, RSS was 42,352 KiB and physical
footprint was 4,960 KiB.

#### Allocator observations on a separate signed run

On the same day a [second daemon](../benchmarks/results/workspace-cleanup-3483855-2026-12-21-allocator.json)
ran the same workload with `--vmmap` enabled. All 192,000 output checks
and 16,000 reattachments succeeded. All 500 shutdowns returned to five
descriptors and two threads. The run took 4,128.142 seconds including
the idle period.

**Both memory measures exceeded the 10% threshold.** The diagnostic
returned status 1 for RSS growth and trend, physical footprint growth
and its 5% advisory. The table uses the same 50-cycle blocks as above.

| Cycles | RSS | Change | Rises | Physical footprint | Change | Rises |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1–500 | 37,768 → 78,608 | +108.134% | 7/7 | 8,704 → 9,600 | +10.294% | 3/7 |

Between cycles 400 and 500, RSS rose from 43,520 to 95,168 KiB, a
difference of 51,648 KiB. The `Malloc Small (empty)` category rose
from 1,908 to 5,122 resident pages of 16 KiB each, a difference of
51,424 KiB. All 11 allocator samples reported 932 allocations and
about 91 KiB allocated. Over the final 15 minutes without workspaces,
RSS changed from 95,168 KiB to 95,152 KiB. Physical footprint held at
9,120 KiB. The samples show where most of the resident pages were
counted. They do not determine why the runs differed or establish a
rate of growth for a live workspace.

## PTY reader allocation and shutdown

A follow-up on 21 December compared `cd19926` with the reader in
`7fd74f2`. The baseline allocates four 64 KiB buffers per PTY up front.
The new reader reserves the same four slots and allocates each buffer
on first use. It also drains short final reads by byte count and finishes
partial terminal replies within the shutdown deadline. The
[reader tests](../crates/akitty-core/src/session.rs) exercise buffer
reuse, fragmented reads, blocked writes and expiry separately.

The [individual timings and process samples](../benchmarks/results/pty-reader-7fd74f2-2026-12-21.json)
came from optimized builds on the same Apple M3 Max with 128 GiB of
memory, macOS 27.2.1 and Rust 1.100.1. We measured the candidate before
committing and compared the reader and harness hashes with the committed
files. Other long-running workspace tests continued on this Mac.
These results apply to development builds after 2.8.0.

For each of 24 pairs we ran the same `pty_throughput` test in both
builds. The first build alternated each round. Each workload contributed
11 measured durations per run after three warmups, for 1,584 timings.
Each run reports the sorted durations. The change column uses
the median of the paired throughput changes. The last column counts
individual pairs where throughput fell by more than 5%.

| Workload | Baseline MiB/s | Candidate MiB/s | Change | Slower pairs over 5% |
| --- | ---: | ---: | ---: | ---: |
| ASCII | 228.09 | 231.96 | +1.313% | 1/24 |
| ANSI | 208.91 | 211.53 | +1.487% | 0/24 |
| Unicode | 227.29 | 225.43 | -0.616% | 3/24 |

A second check started 32 quiet shells per build in each of 12
alternating pairs. We timed input to a matching marker in a workspace
snapshot, first with a short line and then with a 268,800-byte burst
in each shell. The driver checked each marker against its original
shell during the run. The timing record omits process IDs. The pooled
nearest-rank P95 across 384 observations per build changed from
4.3721 to 4.1523 ms for the first marker and from 201.1915 to
203.3290 ms for the burst. The measurement ends before presentation.

The daemon's median paired RSS change was -0.167% before the first
marker, +3.466% just after the burst and +3.894% after ending the
workspaces. The burst and shutdown samples were higher in all 12
pairs. Allocating fewer buffers does not guarantee lower resident
memory. The small timing differences do not show a repeatable speedup.
These short samples cannot establish a long-term trend.

### Allocation counters during repeated shutdown

A [separate experiment](../benchmarks/results/workspace-allocation-cd19926-2026-12-21.json)
compared two instrumented copies of `cd19926`. Only the second allocated
read buffers on demand. Neither included the later shutdown changes.
Both counted allocation requests and frees in the Rust helper. The
65,536-byte count includes requests from any allocation site.

The run order was AB, BA, BA, AB. A allocated all four buffers at
startup and B grew on demand. Each fresh helper completed 50 cycles
with 32 shells in eight workspaces and six seconds of output
per cycle. All 153,600 output markers and 12,800 reattachments passed.
For each run we took the median of samples with at least 74 threads
as the active value. This included 2,372 samples in total. The change
column uses the median percentage change within pairs.

| Active measure | Up front | On demand | Change |
| --- | ---: | ---: | ---: |
| Live requested bytes | 17,467,306 | 11,302,378 | -35.269% |
| Outstanding 65,536-byte allocations | 128 | 33 | -74.219% |

Active RSS changed by -21.771% and physical footprint by -3.906%.
Footprint changes ranged from -20.415% to +4.191% across pairs.
After closing all panes, all 400 samples had five descriptors, two
threads and 23 live Rust allocations requesting 5,722 bytes in total.
Median paired RSS after close changed by -23.292%. These longer cycles
and the large single bursts above used different workloads and builds.
Neither comparison establishes the absence of a leak.

### Fresh daemons and repeated bursts

A [follow-up experiment](../benchmarks/results/workspace-burst-7fd74f2-2026-12-21.json)
placed the 32 shells in separate workspaces. A was the original reader
at `cd19926`. B was `7fd74f2`. C was a private copy of B that allocated
one buffer per pane up front. D was a byte-identical copy of A. The
24 groups used every order of A, B, C and D once. The same Mac was
running other endurance checks.

Each fresh daemon handled one short line and one 268,800-byte burst
per shell. Times are pooled P95s in milliseconds for 768 snapshots per
arm. RSS changes are medians of the 24 differences relative to A. The
last column counts groups with higher RSS after closing all shells.

| Reader | First line | Burst | RSS after burst | RSS after close | Higher after close |
| --- | ---: | ---: | ---: | ---: | ---: |
| A | 4.2764 | 191.9853 | — | — | — |
| B | 4.5825 | 199.1230 | +2.679% | +3.038% | 23/24 |
| C | 4.5150 | 195.3572 | +3.079% | +3.460% | 21/24 |
| D | 4.3022 | 194.5224 | +0.198% | +0.279% | 13/24 |

B took 0.31 ms longer than A at P95 for the first line, reversing the
direction of the earlier comparison. Both series found higher RSS
after a single burst. Preallocating one buffer did not remove that
increase. We kept C out of the product.

We then repeated the same work for 50 cycles per daemon. Four groups
used the standard A, B and C helpers. Two more groups added allocation
counters to each helper. These 18 daemons completed 900 cycles with
28,800 shell starts and 57,600 verified markers. Before recording
each cycle, the [driver](../scripts/workspace-soak.py) required an empty
workspace list and no remaining children. Every sample after close
had five descriptors and two threads.

The table shows the median across runs of the first ten and last ten
post-close RSS medians, in KiB. The range uses each run's own percentage
change. A positive slope means the median of the RSS slopes between all
pairs of cycles was positive.

| Reader | Cycles 1–10 | Cycles 41–50 | Change range | Above 10% | Positive slope |
| --- | ---: | ---: | ---: | ---: | ---: |
| Standard A | 37,144 | 46,820 | +21.160% to +34.606% | 4/4 | 4/4 |
| Standard B | 34,524 | 37,904 | +7.747% to +11.655% | 2/4 | 4/4 |
| Standard C | 35,792 | 39,128 | +3.668% to +15.950% | 2/4 | 4/4 |
| Instrumented A | 38,640 | 47,480 | +16.998% to +29.282% | 2/2 | 2/2 |
| Instrumented B | 33,148 | 38,664 | +12.782% to +20.639% | 2/2 | 2/2 |
| Instrumented C | 34,052 | 42,944 | +23.577% to +28.749% | 2/2 | 2/2 |

B used less RSS than A in the last ten cycles of all four standard
groups. B still exceeded the 10% growth threshold twice. Physical
footprint fell between the same windows in all 18 runs. Each of the
300 instrumented cycles ended with 23 live Rust allocations requesting
5,721 bytes and no remaining requests of 65,536 bytes. This comparison
used a different fixture from the periodic output workload above.
Keep the RSS increases under review. These counts cannot establish
the cause of the resident memory changes.

## Paired 500-cycle shutdowns

Across [two experiments](../benchmarks/results/workspace-shutdown-pairs-7fd74f2-2026-12-22.json),
each run used a fresh daemon. Each cycle started 32 shells across eight
workspaces and allowed six seconds for 384 output markers and 32
reattachments. After each cycle the harness ended all workspaces and
checked for an empty registry and no remaining children. Each daemon
spent 900 seconds idle after the last cycle. The 5,500 cycles
account for 176,000 shell starts, 2,111,968 markers and 175,992
reattachments. All post-close checks found five descriptors and two
threads. The two sequences overlapped on one M3 Max with other tests
running. Each sequence ran in the order shown.

The tables compare medians in KiB for cycles 101–150 and 451–500.
A growth flag marks an increase over 10%. A trend flag marks at least
six increases across the last seven comparisons of 50-cycle medians.
These memory flags concern RSS. A cadence flag records fewer markers or
reattachments than scheduled. Each flagged run retains the nonzero exit
status from the [driver](../scripts/workspace-shutdown.py).

### Reader changes

We used the same optimized development helpers as in the
[throughput comparison](#pty-reader-allocation-and-shutdown). Neither
helper recorded allocator maps.

| Slot and build | RSS | Change | Footprint | Change | RSS rises | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 1 cd19926 | 40,384 → 43,632 | +8.043% | 6,128 → 5,264 | -14.099% | 5/7 | None |
| 2 7fd74f2 | 33,648 → 34,368 | +2.140% | 8,528 → 5,008 | -41.276% | 5/7 | None |
| 3 7fd74f2 | 23,440 → 33,280 | +41.980% | 12,448 → 4,832 | -61.183% | 7/7 | growth, trend |
| 4 cd19926 | 38,144 → 41,760 | +9.480% | 7,728 → 5,008 | -35.197% | 7/7 | trend |

Pair each earlier build with the adjacent updated one, reversing run
order for the second pair. The first column names the slots above.
Each cell gives the two measurements in KiB and the percentage change. The idle column uses the final sample.

| Before → after | Median RSS | Idle RSS | Median footprint | Idle footprint |
| --- | ---: | ---: | ---: | ---: |
| 1 → 2 | 43,584 → 34,288 (-21.329%) | 43,632 → 34,352 (-21.269%) | 5,264 → 5,104 (-3.040%) | 5,280 → 5,008 (-5.152%) |
| 4 → 3 | 40,240 → 30,488 (-24.235%) | 41,760 → 33,312 (-20.230%) | 5,544 → 11,600 (+109.235%) | 5,008 → 4,832 (-3.514%) |

The updated helper had lower median RSS in both pairs. Its run in
slot 3 still grew 41.980% between the two windows. The median footprint
in the second pair more than doubled while the final idle value fell.
No metric increased by more than 10% in both pairs. These results leave
the 10% memory target open.

### Signed helper and allocator observations

A and B used the signed 2.8.0 executable. B also recorded aggregate
`vmmap` samples after the first shutdown and every 50th shutdown.
C and D used one private instrumented build from that tag with the same
sampling schedule as B. Only the test build supported an extra step
after the 900-second idle period.

| Slot and build | RSS | Change | Footprint | Change | RSS rises | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 1 A | 37,888 → 84,432 | +122.846% | 9,320 → 5,120 | -45.064% | 7/7 | growth, trend |
| 2 B | 41,648 → 44,832 | +7.645% | 5,472 → 4,960 | -9.357% | 5/7 | None |
| 3 C | 38,816 → 40,240 | +3.669% | 8,272 → 6,288 | -23.985% | 4/7 | None |
| 4 D | 38,944 → 42,056 | +7.991% | 8,608 → 7,168 | -16.729% | 6/7 | trend |
| 5 D | 35,312 → 42,032 | +19.030% | 9,088 → 5,072 | -44.190% | 5/7 | growth |
| 6 C | 37,936 → 41,792 | +10.164% | 9,328 → 5,072 | -45.626% | 7/7 | growth, trend |
| 7 B | 34,704 → 43,600 | +25.634% | 10,352 → 5,344 | -48.377% | 7/7 | growth, trend, cadence |

Slot 7 verified 191,968 markers and 15,992 reattachments in 500 cycles.
The shortfall of 32 markers and eight reattachments stopped the study.
All markers actually sent were observed. The original counters cannot
identify the worker or the reason for the missed schedule. Slot 8 (A)
did not run. In the only complete signed pair, RSS grew 43,360 KiB
less in B than in A. The planned comparison required two pairs, so the
effect of collecting maps remains unresolved.

After all workspaces closed, the test compared a no-op (C) with a
request to release unused allocator memory (D). In slots 3 through 6
the empty small-allocation regions held 26,160 KiB, 29,568 KiB,
27,616 KiB and 25,408 KiB of resident pages respectively. Both calls
in D returned zero bytes. In all four trials the live allocation count
stayed at 954. The resident pages in those regions, RSS and footprint
did not change between the initial reading and checks at 1, 10 and
30 seconds. These observations leave the cause of the RSS increases
unresolved. No allocator changes shipped.

## Signed 2.8.1 shutdowns

On 22 December 2026 UTC, the [signed helper from `4fc8774`](../benchmarks/results/workspace-cleanup-4fc8774-2026-12-22.json)
completed 500 shutdowns on the M3 Max. **The driver exited with status 1**
for RSS growth and missed cadence. The workload matched the preceding
eight-workspace runs. The driver recorded all 4,000 per-workspace batch
counts, 11 allocator summaries and eight idle samples. The archive keeps
the original report under `report`. Its `result` covers the operations
issued. The separate `review` field records both warnings.

Each of the 191,904 markers sent matched the expected output and
shell PID in a snapshot. The run completed 15,984 reattachments.
It fell short of the schedule by 96 markers and 16 reattachments,
all in cycles 379 and 380.
In both cycles all eight workspaces completed fewer than 12 batches
of four markers each. The first send includes setup time. The gap
column measures the longest interval between batch starts.

| Cycle | Batches per workspace | Reattachments per workspace | First send (ms) | Longest gap (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 379 | 11 | 3 | 252–308 | 845 |
| 380 | 10 | 3 | 746–804 | 659 |

Each shutdown left five descriptors and two threads. The table compares
50-cycle medians in KiB for cycles 101–150 and 451–500. Each rise count
covers the last seven changes between successive medians.

| Run (cycles) | RSS (101–150 → 451–500) | Change | Rises | Physical footprint (101–150 → 451–500) | Change | Rises |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1–500 | 144,336 → 412,192 | +185.578% | 5/7 | 15,048 → 12,528 | -16.746% | 1/7 |

RSS measured 412,192 KiB at every shutdown from cycle 365 through 500
and at all readings through 900 seconds idle. During the same 136 cycles,
the same counter reader recorded 29 samples with workspaces active.
Their RSS had eight distinct values from 412,880 to 414,624 KiB.

At the individual endpoints of cycles 150 and 500, RSS rose from
174,464 to 412,192 KiB, a difference of 237,728 KiB. Resident pages
in `Malloc Small (empty)` rose from 9,834 to 24,634. At 16 KiB per page
the difference was 236,800 KiB, equivalent to 99.61% of that RSS
increase. All 11 allocator readings showed 932
live allocations and about 91 KiB in use. Other allocator counters varied.
A single run on a shared host cannot establish a leak or a regression
between releases.

## Workspace PTY and headless checks

On 18 December 2026 UTC the same M3 Max compared clean optimized builds
of 2.7.3 at `62e5da1` and the workspace changes through `0ae4889`.
[All 24 pairs](../benchmarks/results/workspace-core-2026-12-18.json)
include the actual order, start and end times, build and workload hashes,
and 36,144 measured durations in nanoseconds. The first build alternated
each round. Both versions ran on the same Mac while three unrelated
endurance checks were running. These measurements predate the later
changes to shutdown, tab focus and request cancellation.

- [PTY](../crates/akitty-core/tests/pty_throughput.rs) times feeding about
  8 MiB through a real shell until the session sees a unique title. Every
  sample checks the last payload marker in a snapshot afterwards. The
  harness reports eleven sorted samples per run.
- [Headless](../benchmarks/README.md) measures six workloads in native Rust
  and WebAssembly in Node 22.24.0. Every run agreed on final state between
  engines and the six state digests matched across both versions. The
  runner records 30 samples in collection order per operation. Both test
  programs discard three warmups per workload.

The first eight pairs showed a **5.02% median loss** for native
synchronized-screen feed. That prompted 16 more pairs, with a median loss
of 1.00%. Across all 24 the median loss was 1.68%, including seven losses
over 5%. The range was wide and the median varied with run order
(−3.28% baseline first, −0.95% candidate first). No workload's median
crossed 5% over all pairs. Several headless workloads did slow down by
1–2%. Keep this workload in future checks. The measurements cannot
establish production rendering speed or guarantee a maximum regression.

Each run uses nearest-rank P50 duration to calculate feed MiB/s or resize
pairs/s. Higher is faster. Baseline and candidate columns are medians of
the 24 run values. The change is the median of 24 paired percentage
changes. The next two columns give the middle twelve observations
(7th–18th sorted) and the full range in percent. These are descriptive
ranges. The last column counts individual pairs more than 5% slower.

| Operation | Workload | Baseline | Candidate | Change | Middle 12 | Range | Losses >5% |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| PTY feed | ascii | 277.45 | 277.52 | +0.16% | -0.55 to +0.54 | -5.55 to +4.60 | 1 |
| PTY feed | ansi | 247.63 | 246.99 | -0.25% | -1.21 to +0.43 | -4.39 to +1.64 | 0 |
| PTY feed | unicode | 261.81 | 262.49 | +0.20% | -0.30 to +1.28 | -3.38 to +7.22 | 0 |
| Native feed | ascii | 1,060.61 | 1,051.09 | -1.36% | -2.14 to +0.61 | -10.88 to +5.58 | 1 |
| Native feed | ansi | 576.96 | 564.96 | -1.98% | -3.45 to -0.53 | -5.19 to +1.99 | 1 |
| Native feed | unicode | 185.51 | 181.68 | -2.08% | -2.73 to -1.09 | -5.80 to +1.54 | 1 |
| Native feed | long-lines | 860.41 | 859.86 | -0.06% | -0.72 to +0.65 | -3.39 to +3.31 | 0 |
| Native feed | alternate-screen | 217.37 | 213.43 | -1.63% | -2.17 to -1.15 | -3.19 to +2.73 | 0 |
| Native feed | synchronized-screen | 1,303.44 | 1,284.47 | -1.68% | -5.97 to +0.38 | -14.62 to +5.77 | 7 |
| Native resize | ascii | 772.29 | 789.36 | +2.60% | +0.79 to +3.46 | -7.25 to +6.57 | 1 |
| Native resize | ansi | 742.86 | 758.44 | +2.05% | +1.37 to +2.71 | -1.64 to +3.72 | 0 |
| Native resize | unicode | 737.58 | 748.33 | +1.85% | +0.65 to +2.73 | -2.66 to +5.37 | 0 |
| Native resize | long-lines | 785.19 | 794.94 | +1.09% | +0.52 to +2.07 | -3.01 to +4.13 | 0 |
| Native resize | alternate-screen | 711.30 | 720.93 | +1.34% | +0.46 to +2.25 | -1.97 to +4.24 | 0 |
| Native resize | synchronized-screen | 21,827.98 | 21,887.87 | +0.97% | -0.64 to +2.61 | -9.15 to +5.13 | 1 |
| WASM feed | ascii | 592.05 | 589.47 | -0.57% | -1.83 to +0.95 | -2.53 to +5.01 | 0 |
| WASM feed | ansi | 322.92 | 314.56 | -2.28% | -3.18 to -1.82 | -6.75 to -0.08 | 1 |
| WASM feed | unicode | 95.31 | 93.60 | -1.59% | -2.15 to -0.58 | -4.30 to +2.09 | 0 |
| WASM feed | long-lines | 465.35 | 464.24 | -0.29% | -0.49 to +0.14 | -1.30 to +1.74 | 0 |
| WASM feed | alternate-screen | 140.30 | 137.21 | -2.09% | -2.44 to -1.29 | -3.78 to -0.41 | 0 |
| WASM feed | synchronized-screen | 769.15 | 768.00 | -0.12% | -1.08 to +1.67 | -2.46 to +5.34 | 0 |
| WASM resize | ascii | 644.12 | 640.42 | -0.84% | -1.52 to +0.03 | -2.89 to +2.63 | 0 |
| WASM resize | ansi | 622.59 | 619.33 | -0.43% | -1.21 to +0.09 | -2.59 to +1.24 | 0 |
| WASM resize | unicode | 604.17 | 604.62 | -0.01% | -0.17 to +0.43 | -2.44 to +1.86 | 0 |
| WASM resize | long-lines | 649.76 | 634.84 | -2.51% | -3.53 to -1.35 | -5.31 to +2.55 | 1 |
| WASM resize | alternate-screen | 612.72 | 610.80 | -0.38% | -0.46 to -0.17 | -2.15 to +0.85 | 0 |
| WASM resize | synchronized-screen | 18,561.48 | 18,590.30 | +0.00% | -0.15 to +0.70 | -2.06 to +5.55 | 0 |

### Repeat after workspace transport changes

On 19 December 2026 UTC, [another 24 pairs](../benchmarks/results/workspace-core-ed62246-2026-12-19.json)
compared clean release builds of `62e5da1` and `ed62246`. This repeat
used the [same procedure](../benchmarks/README.md#paired-workspace-throughput)
on the same Mac, alternating the first build in each pair. Three endurance
tests and two project recovery tests were active. Both builds ran the same
workloads and agreed on the resulting terminal state. Each side's VT source
and WASM hashes matched its own 18 December hashes. Native executables
were rebuilt. The numbers below use the units and paired calculation above.

All three PTY medians declined by less than 1%. The largest median
loss among the 27 comparisons was 3.96% for native synchronized-screen
feed. Eleven of 24 pairs lost more than 5%. Splitting at the same point
as on 18 December gives a 7.44% median loss for the first eight pairs
and a loss of 3.55% for the remaining sixteen. Grouping all pairs by
run order gives −4.99% baseline first and −3.12% candidate first.
The repeat reinforces the need
to track that workload. The native ANSI feed also slowed by 3.14%.
The PTY test and the headless test measure different paths.

| Operation | Workload | Baseline | Candidate | Change | Middle 12 | Range | Losses >5% |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| PTY feed | ascii | 234.08 | 232.36 | -0.80% | -2.38 to +0.76 | -5.56 to +4.31 | 1 |
| PTY feed | ansi | 212.05 | 210.97 | -0.59% | -1.20 to +0.55 | -5.46 to +4.20 | 1 |
| PTY feed | unicode | 228.36 | 227.28 | -0.29% | -1.35 to +1.55 | -4.85 to +8.81 | 0 |
| Native feed | ascii | 999.84 | 999.39 | -0.32% | -2.84 to +1.04 | -7.70 to +3.29 | 1 |
| Native feed | ansi | 547.81 | 530.84 | -3.14% | -3.90 to -1.51 | -8.31 to +2.41 | 3 |
| Native feed | unicode | 173.30 | 172.81 | -0.29% | -1.32 to +0.59 | -2.98 to +2.89 | 0 |
| Native feed | long-lines | 826.33 | 812.68 | -1.45% | -3.46 to +0.46 | -5.05 to +2.98 | 1 |
| Native feed | alternate-screen | 204.80 | 200.03 | -2.63% | -3.32 to -1.47 | -4.15 to +0.89 | 0 |
| Native feed | synchronized-screen | 1,271.46 | 1,209.35 | -3.96% | -7.66 to -1.90 | -10.70 to +7.36 | 11 |
| Native resize | ascii | 748.01 | 751.44 | +0.61% | -0.99 to +2.09 | -2.45 to +4.66 | 0 |
| Native resize | ansi | 716.60 | 719.91 | +0.62% | -0.96 to +1.83 | -5.59 to +5.72 | 1 |
| Native resize | unicode | 692.51 | 702.56 | +1.51% | +0.37 to +2.10 | -2.77 to +5.47 | 0 |
| Native resize | long-lines | 746.14 | 750.69 | +0.62% | -1.00 to +2.63 | -4.07 to +4.69 | 0 |
| Native resize | alternate-screen | 670.88 | 678.04 | +1.00% | -0.04 to +3.33 | -2.98 to +5.12 | 0 |
| Native resize | synchronized-screen | 22,048.89 | 22,008.13 | +0.80% | -2.34 to +4.61 | -4.59 to +7.99 | 0 |
| WASM feed | ascii | 550.47 | 554.43 | +0.21% | -0.75 to +3.25 | -3.68 to +4.07 | 0 |
| WASM feed | ansi | 303.25 | 297.67 | -2.16% | -2.92 to -1.10 | -6.09 to +0.63 | 1 |
| WASM feed | unicode | 89.01 | 87.91 | -1.18% | -1.61 to -0.34 | -3.95 to +2.97 | 0 |
| WASM feed | long-lines | 445.56 | 443.21 | -0.68% | -1.13 to +0.58 | -2.68 to +6.51 | 0 |
| WASM feed | alternate-screen | 132.43 | 129.46 | -1.97% | -2.81 to -1.38 | -6.08 to -0.29 | 1 |
| WASM feed | synchronized-screen | 734.32 | 735.66 | +0.01% | -1.57 to +1.97 | -4.49 to +7.66 | 0 |
| WASM resize | ascii | 611.09 | 611.14 | -0.37% | -1.00 to +0.72 | -2.58 to +2.71 | 0 |
| WASM resize | ansi | 591.02 | 588.65 | -0.03% | -0.86 to +1.08 | -2.89 to +3.15 | 0 |
| WASM resize | unicode | 570.46 | 575.73 | +0.18% | -0.93 to +2.25 | -2.83 to +5.59 | 0 |
| WASM resize | long-lines | 620.08 | 606.18 | -1.54% | -3.65 to -0.12 | -5.81 to +1.43 | 1 |
| WASM resize | alternate-screen | 579.37 | 579.65 | +0.14% | -1.02 to +0.94 | -4.68 to +2.04 | 0 |
| WASM resize | synchronized-screen | 17,621.14 | 17,738.21 | +0.85% | -0.74 to +3.49 | -8.00 to +9.01 | 3 |

### Repeat after PTY write and shutdown changes

On 21 December 2026 UTC, [24 pairs](../benchmarks/results/workspace-core-9686e27-2026-12-21.json)
compared clean release builds of `62e5da1` and `9686e27` using the same
[procedure](../benchmarks/README.md#paired-workspace-throughput) on the
same Mac. Six PTY endurance runs, two AppKit recovery runs and a window
memory test were active. Native and WASM terminal states agreed in all
48 runs. The VT source and WASM hashes for each build still match those
from 18 December.

Native synchronized-screen feed again had the largest median decline
across 27 comparisons. Five pairs lost more than 5%. The first eight
pairs showed a 3.73% median loss and the remaining sixteen a loss
of 2.78%. By run order the medians were −3.41% baseline first
and −3.20% candidate first. Keep tracking this workload and native
ANSI feed. The median paired decline was under 1% for each PTY workload,
though individual Unicode pairs ranged from −38.83% to +37.03%. For
ASCII, median throughput rose from 228.37 to 229.20 MiB/s while the
median of the 24 paired changes was −0.23%. These measurements do
not isolate the effect of the write changes.

| Operation | Workload | Baseline | Candidate | Change | Middle 12 | Range | Losses >5% |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| PTY feed | ascii | 228.37 | 229.20 | -0.23% | -3.24 to +1.67 | -8.71 to +8.07 | 4 |
| PTY feed | ansi | 207.76 | 205.85 | -0.78% | -2.58 to +2.19 | -6.36 to +9.89 | 1 |
| PTY feed | unicode | 225.93 | 224.21 | -0.24% | -3.25 to +1.30 | -38.83 to +37.03 | 3 |
| Native feed | ascii | 1,011.54 | 993.05 | -1.49% | -3.03 to +0.61 | -6.96 to +3.16 | 2 |
| Native feed | ansi | 545.45 | 529.90 | -2.94% | -4.08 to -1.96 | -7.02 to +1.08 | 3 |
| Native feed | unicode | 171.49 | 170.67 | -0.12% | -1.76 to +0.56 | -19.00 to +2.64 | 1 |
| Native feed | long-lines | 830.86 | 813.11 | -1.61% | -3.42 to +0.32 | -22.29 to +2.05 | 2 |
| Native feed | alternate-screen | 201.84 | 198.71 | -1.59% | -2.28 to -0.82 | -12.88 to +0.13 | 2 |
| Native feed | synchronized-screen | 1,269.25 | 1,230.61 | -3.20% | -4.35 to -1.69 | -7.60 to +0.83 | 5 |
| Native resize | ascii | 751.34 | 755.43 | +0.74% | -0.07 to +1.88 | -4.14 to +4.90 | 0 |
| Native resize | ansi | 713.81 | 710.65 | -0.27% | -1.65 to +1.18 | -4.48 to +4.06 | 0 |
| Native resize | unicode | 686.24 | 698.79 | +0.98% | -0.52 to +2.46 | -15.59 to +4.50 | 1 |
| Native resize | long-lines | 752.73 | 752.96 | +0.15% | -1.31 to +1.04 | -21.39 to +2.25 | 2 |
| Native resize | alternate-screen | 663.60 | 662.26 | -0.81% | -1.59 to +1.64 | -10.55 to +4.83 | 2 |
| Native resize | synchronized-screen | 21,828.22 | 21,847.94 | +0.22% | -1.69 to +2.38 | -7.31 to +7.48 | 2 |
| WASM feed | ascii | 552.40 | 552.87 | +0.17% | -1.22 to +1.10 | -4.02 to +2.20 | 0 |
| WASM feed | ansi | 302.11 | 294.85 | -2.39% | -2.88 to -1.55 | -4.78 to +0.37 | 0 |
| WASM feed | unicode | 88.03 | 86.82 | -1.66% | -2.18 to -0.88 | -3.39 to +1.53 | 0 |
| WASM feed | long-lines | 442.97 | 444.60 | +0.29% | -0.26 to +1.08 | -3.16 to +2.17 | 0 |
| WASM feed | alternate-screen | 131.03 | 128.56 | -1.94% | -2.74 to -1.41 | -3.72 to +0.75 | 0 |
| WASM feed | synchronized-screen | 740.09 | 730.62 | -0.94% | -2.03 to +0.83 | -6.17 to +4.34 | 1 |
| WASM resize | ascii | 615.33 | 611.70 | -0.70% | -1.57 to +0.29 | -3.28 to +1.51 | 0 |
| WASM resize | ansi | 591.02 | 588.20 | -0.24% | -1.34 to +0.93 | -3.22 to +2.62 | 0 |
| WASM resize | unicode | 572.55 | 569.71 | -0.78% | -1.00 to +0.74 | -4.56 to +4.17 | 0 |
| WASM resize | long-lines | 617.07 | 605.95 | -2.07% | -3.08 to -0.97 | -4.71 to +2.82 | 0 |
| WASM resize | alternate-screen | 576.64 | 576.81 | +0.37% | -1.52 to +0.79 | -3.19 to +1.91 | 0 |
| WASM resize | synchronized-screen | 17,266.32 | 17,316.02 | +0.61% | -1.66 to +2.05 | -7.31 to +7.56 | 2 |

### Throughput at the 2.8.0 tag

On 21 December 2026 UTC, the same M3 Max ran [24 alternating pairs](../benchmarks/results/workspace-core-3483855-2026-12-21.json)
of clean release builds from 2.7.3 (`62e5da1`) and 2.8.0 (`3483855`).
The [procedure](../benchmarks/README.md#paired-workspace-throughput)
measures the core, PTY and WebAssembly workloads. Six other endurance
runs with live PTYs, two AppKit reattachment runs, a moving-window test
and a shutdown test continued in the background. The 48 runs agreed on
the terminal state across native and WASM for every workload. Between
`9686e27` and `3483855`, the only changed inputs in the
[VT manifest](https://github.com/defai-digital/akitty/blob/v2.8.0/packages/akitty-web/wasm-provenance.json)
were the workspace Cargo manifest and lockfile. The WASM digest also changed.

**No median paired loss exceeded 5%** across 27 comparisons. The largest
decline was 2.56% for WASM alternate-screen feed. Eleven individual
comparisons out of 648 lost more than 5%. PTY results varied widely.
For example, Unicode pairs ranged from −43.09% to +90.39% with a median
change of +0.54%. These samples do not establish a speedup in the app.

Native synchronized-screen feed had a 0.86% median loss in the first
eight pairs and a gain of 0.41% in the final sixteen. By order the
medians were +0.25% baseline first and −0.69% candidate first. Across
all 24 pairs the median change was −0.66%, with no loss over 5%.
The table uses MiB/s for feed and pairs/s for resize.

| Operation | Workload | Baseline | Candidate | Change | Middle 12 | Range | Losses >5% |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| PTY feed | ascii | 219.27 | 221.58 | +1.75% | -0.34 to +4.29 | -37.39 to +22.48 | 1 |
| PTY feed | ansi | 199.92 | 201.16 | +0.05% | -1.05 to +2.52 | -9.08 to +103.15 | 2 |
| PTY feed | unicode | 216.89 | 219.80 | +0.54% | -1.76 to +2.39 | -43.09 to +90.39 | 1 |
| Native feed | ascii | 999.84 | 987.48 | -1.54% | -2.25 to +0.58 | -4.22 to +59.97 | 0 |
| Native feed | ansi | 546.53 | 536.35 | -1.83% | -2.65 to -1.16 | -5.81 to +23.57 | 1 |
| Native feed | unicode | 171.11 | 170.60 | +0.17% | -0.56 to +0.76 | -3.30 to +31.32 | 0 |
| Native feed | long-lines | 817.78 | 812.86 | -1.40% | -2.46 to +0.11 | -6.39 to +7.80 | 1 |
| Native feed | alternate-screen | 201.50 | 199.27 | -0.83% | -1.98 to -0.11 | -4.54 to +3.12 | 0 |
| Native feed | synchronized-screen | 1,250.15 | 1,248.15 | -0.66% | -2.10 to +2.09 | -4.70 to +7.52 | 0 |
| Native resize | ascii | 747.84 | 746.75 | +0.11% | -1.54 to +1.49 | -3.11 to +34.10 | 0 |
| Native resize | ansi | 710.51 | 710.52 | -0.61% | -1.54 to +1.25 | -2.73 to +23.85 | 0 |
| Native resize | unicode | 687.55 | 693.76 | +0.95% | -0.46 to +2.18 | -3.78 to +35.68 | 0 |
| Native resize | long-lines | 745.84 | 747.98 | +0.32% | -0.95 to +1.56 | -4.73 to +11.83 | 0 |
| Native resize | alternate-screen | 660.05 | 657.74 | -0.82% | -1.84 to +1.26 | -6.40 to +6.57 | 1 |
| Native resize | synchronized-screen | 21,798.62 | 21,563.41 | -1.07% | -3.25 to +1.01 | -7.40 to +7.73 | 2 |
| WASM feed | ascii | 554.15 | 553.65 | +0.10% | -0.52 to +1.18 | -3.81 to +4.26 | 0 |
| WASM feed | ansi | 301.51 | 293.60 | -2.49% | -3.00 to -1.87 | -5.47 to +0.03 | 1 |
| WASM feed | unicode | 87.71 | 86.92 | -1.25% | -1.64 to -0.01 | -4.42 to +1.21 | 0 |
| WASM feed | long-lines | 442.31 | 444.10 | +0.42% | -1.09 to +1.16 | -2.93 to +12.57 | 0 |
| WASM feed | alternate-screen | 131.39 | 127.91 | -2.56% | -3.09 to -0.80 | -4.88 to +24.02 | 0 |
| WASM feed | synchronized-screen | 732.27 | 729.14 | -0.41% | -1.30 to +0.79 | -3.60 to +22.86 | 0 |
| WASM resize | ascii | 611.26 | 610.49 | -0.06% | -1.10 to +0.23 | -2.94 to +1.44 | 0 |
| WASM resize | ansi | 589.01 | 588.85 | -0.06% | -0.54 to +0.79 | -3.18 to +2.71 | 0 |
| WASM resize | unicode | 569.38 | 570.94 | +0.55% | -0.65 to +0.91 | -2.20 to +3.11 | 0 |
| WASM resize | long-lines | 616.26 | 600.52 | -2.02% | -3.10 to -1.37 | -4.48 to +12.26 | 0 |
| WASM resize | alternate-screen | 577.55 | 576.29 | -0.39% | -0.66 to +0.37 | -3.52 to +26.32 | 0 |
| WASM resize | synchronized-screen | 17,136.84 | 17,259.98 | +2.34% | -0.44 to +3.18 | -7.68 to +16.69 | 1 |

## First throughput pass

The November 2026 performance pass reduces work in AkiTTY's owned engine and
native PTY worker. It retains the existing ABI, terminal behavior and rendering
architecture.

### Plan and implementation

1. Measure the existing release-mode engine and native rasterizer before editing.
   Use the current checkout as the baseline, rather than an older release.
2. Pass borrowed printable ASCII runs from the parser to the terminal. Write
   ordinary width-1 spans per row, avoiding character-by-character dispatch,
   Unicode width lookups and repeated screen/mode access. Preserve row generations,
   cursor state, pending wrap, repeat-character state and the last grapheme target.
3. Keep insert mode, character-set shifts, hyperlinks, Unicode grapheme joins and
   wide-cell repair on the scalar path. Reassemble ASCII runs when the existing
   bounded synchronized-output action queue flushes, including timeout flushes.
4. Split the PTY worker into a reader and a parser over a fixed ring of four
   64 KiB slots. Gather every immediately available read into one slot and publish it
   when it is full, otherwise on would-block, EOF, a read error or a stop, so a tail
   is never held back and bytes read before a failure are still applied. The reader
   owns every `read(2)` and never takes the model lock; the worker applies one ring's
   worth per pass with each model lock covering at most 8 KiB, so the 256 KiB pass
   budget still yields to input and resize. Wake the host once per applied batch.
5. Compare full terminal state and ordered events against scalar processing,
   rebuild WASM and its provenance, run the canonical gate and build the app.

These changes are independently implemented in AkiTTY. No external terminal engine
or renderer is linked into the product.

### Measurements

Measured on Apple M3 Max / macOS 27.2.1, Rust 1.99.1 release mode, Node 26.9.0.
Baseline: `3b1d9cf3f8c36121e7ad8764e05050252744b22c` (1.3.26). Candidate identity
is recorded by source and artifact hashes in the [raw measurements](../benchmarks/results/ascii-runs-2026-11-14.json).
Both versions use the same workloads, settings and benchmark code. The new
synchronized-screen workload was also applied to the baseline checkout.

The engine benchmark uses 120 columns, 40 rows, 1,000 history rows, grapheme
support enabled, 8 KiB feed chunks, 128 rounds per sample, three warmups and 30
measured samples. Reported rates use nearest-rank p50; higher is better. The
baseline and candidate were measured sequentially after compilation completed.
Native and WASM final state hashes agree across versions for all six workloads;
this check covers the benchmark's text/cursor/history summary, not every cell
attribute. The differential Rust tests compare the complete terminal debug state
and event stream, including cell attributes, row generations and both screens.

| Workload | Native before MiB/s | Native after MiB/s | Ratio | WASM before MiB/s | WASM after MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 85.2 | 218.0 | 2.56x | 57.4 | 126.5 |
| ANSI color | 76.9 | 121.5 | 1.58x | 56.6 | 91.9 |
| Unicode | 30.9 | 31.2 | 1.01x | 23.9 | 24.5 |
| Long lines | 89.6 | 225.0 | 2.51x | 62.4 | 138.7 |
| Alternate screen | 50.4 | 61.9 | 1.23x | 35.6 | 43.7 |
| Synchronized screen | 73.5 | 93.3 | 1.27x | 62.7 | 77.9 |

The PTY benchmark separately exercises AkiTTY's actual worker/model through the
public request interface: an already-started `/bin/sh` runs `cat` on an 8 MiB
fixture, then sends an OSC title completion marker. Input echo and output newline
translation are disabled. Three warmups precede 11 samples; p50 includes command
dispatch, shell scheduling, file reads, PTY transport, model processing and
completion observation. The observer polls status every millisecond. Snapshots
outside timing verify the final payload marker and absence of a model error.
This is a throughput probe, not exhaustive byte-for-byte PTY conformance.

| PTY workload | Before MiB/s | After MiB/s | Ratio |
| --- | ---: | ---: | ---: |
| ASCII | 60.05 | 98.73 | 1.64x |
| ANSI color | 50.59 | 63.85 | 1.26x |
| Mixed Unicode | 53.41 | 58.43 | 1.09x |

Engine rates exclude the native model, PTY and GPU. PTY rates exclude snapshots,
font shaping, rasterization, GPU presentation and physical keyboard latency.
These results do not establish an overall app speedup or parity with Ghostty.
Ordinary desktop background activity was present; the small Unicode engine
differences should be treated as noise rather than a Unicode optimization.

The initial native rasterizer probe measured about 4.59 ms for a warm 200x50
full repaint at 2x scale, 0.46 ms for a typing update including its snapshot,
1.65 ms for a full texture upload and 0.03 ms for a one-row upload. These are
component timings, not visible frame latency. This pass therefore targets engine
and PTY throughput. Separate I/O/parser threads remain a candidate for a later
hot-path pass; the GPU glyph atlas landed in the rendering follow-up at the end
of this file.

### Reproduction and regression coverage

```sh
bash scripts/benchmark.sh --samples 30 --rounds 128 --output build/throughput.json
cargo test --release --locked -p akitty-core --test pty_throughput -- --ignored --nocapture
AKITTY_HOTPATH_PROBE=1 AKITTY_RUST_LIB_DIR="$PWD/target/release" \
  swift test --package-path macos -c release --filter HotpathProbe
scripts/verify.sh
scripts/build-app.sh release
```

Build the release Rust core before the native Swift probe. Timing benchmarks are
opt-in; deterministic correctness tests run in the canonical gate without speed
thresholds. Differential tests exercise narrow grids, history limits, split UTF-8
and escapes, styled runs, wrapping, insert mode, DEC graphics, hyperlinks, Unicode,
alternate screens, queries, bells and synchronized output. PTY pipeline tests
cover ring backpressure and slot ownership, a tail reaching the parser on
would-block/EOF/error, split Unicode and query sequences across slots, reply
ordering, one bounded model lock per parse batch, one host wake per applied batch,
post-exit reply delivery and bounded shutdown.

## Row-reset and CSI follow-up

The source review and CPU samples identified full recycled-row clearing, row
movement and ANSI parameter allocations as separate costs. This pass addresses
those costs before changing rendering or cell storage:

1. Retain the last blank background and a conservative modified-prefix bound.
   Track written spaces, styles, combining marks, hyperlinks and wide-cell repairs,
   rather than deriving the bound from visible text. Complex scalar writes
   conservatively invalidate the whole bound, avoiding per-scalar range tracking.
   Clear only that prefix when the requested background matches; changing backgrounds, resizing/reflowing or
   an untracked generation change requires a full reset. Recycling retains the
   bound and background along with the cell allocation. Full clears still release
   heap-owned cells and update history accounting and row generations. Wide writes
   skip pre-clearing a span only when no wide neighbour outside it needs repair,
   preserving generation advances.
2. Store visible rows in the standard library's deque. Full-screen scrolling
   rotates logical rows without shifting all row records. Region scrolling keeps
   its existing bounds, identities, history and event semantics.
3. Borrow a completed CSI during the terminal callback, retaining its bounded
   parameter allocations for reuse. The public parser action API still returns
   owned actions; synchronized output takes CSI data into its existing bounded
   queue. Semicolon RGB decoding uses three stack slots instead of a temporary
   vector. Parameter, subparameter and malformed-input limits are unchanged.
4. Differentially compare prefix resets against conservative full resets across
   background changes, written spaces, editing, Unicode, links, history, screen
   switches and resizing. Compare borrowed and owned CSI actions across byte
   boundaries, cancellation and overflow; retain synchronized-output tests.
5. Rebuild committed WASM/provenance, run the canonical gate and build the app,
   commit the implementation, then remeasure release-mode engine and actual PTY
   throughput against the pinned parent on the same machine.

The implementation is independently authored. Reference review informed the
reset-range and logical-row-rotation concepts; no external implementation is
copied or linked. Display-link changes, unfocused-pane pacing, texture damage
history and compact cells remain separate follow-up work; the GPU glyph atlas is
described at the end of this file.

### Committed-candidate remeasurement

Baseline: `12ddfbd473638b089ecd15c48fda71f3e534e1d6`.
Implementation: `63f835d7282db254801c7e598c37c1ac1dac1bd2`.
Both were measured from clean committed trees after the implementation commit,
with the same harness and fixture hashes on Apple M3 Max / macOS 27.2.1,
Rust 1.99.1 and Node 26.13.1. All raw samples, configuration, source/artifact
fingerprints and qualifications are retained in the
[measurement record](../benchmarks/results/row-reset-csi-2026-11-14.json).

The canonical native/WASM engine measurement uses the same 120x40 grid, 1,000
history rows, 128 rounds, three warmups and 30 samples per condition described
above. Grapheme support is enabled on both builds. Rates are MiB/s at p50:

| Workload | Native before | Native after | Ratio | WASM before | WASM after |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 219.5 | 319.9 | 1.46x | 130.2 | 183.0 |
| ansi | 123.7 | 218.5 | 1.77x | 92.2 | 149.9 |
| Unicode | 31.7 | 31.7 | 1.00x | 24.6 | 25.1 |
| long-lines | 226.5 | 230.5 | 1.02x | 139.9 | 144.4 |
| alternate-screen | 62.2 | 67.7 | 1.09x | 44.0 | 44.7 |
| Synchronized screen | 93.4 | 91.6 | 0.98x | 76.7 | 76.3 |

Unicode throughput is effectively unchanged. Long-line and small WASM differences
should not be read as broad gains. Native synchronized-screen throughput is
about 2% lower in this run; the pass does not improve every workload. All six
native/WASM final text/cursor/history/active-screen summary hashes agree across
versions. The deterministic tests separately compare cells, styles, generations,
history accounting and events. A cross-version replay also matched both screens,
cell contents/attributes, row identities/generations, public metadata and events
for six settings with 1,000 operations each; reset certificates and parser scratch
are excluded from that replay.

The actual product PTY worker uses native defaults, with grapheme support off.
It repeats the same 8 MiB transport probe with three warmups and 11 samples:

| PTY workload | Before MiB/s | After MiB/s | Ratio |
| --- | ---: | ---: | ---: |
| ASCII | 96.74 | 111.36 | 1.15x |
| ansi | 63.32 | 84.80 | 1.34x |
| Unicode | 58.55 | 61.27 | 1.05x |

These are worker/model throughput improvements, excluding snapshots and rendering.
The Unicode mode and fixture differ from the canonical engine measurement; their
absolute rates are not interchangeable.

A separate local benchmark links the official, pinned `libghostty-vt 1.0.1` only
into a benchmark executable. Both libraries receive identical inputs through the
same C host: 120x40, history disabled, grapheme support enabled, 256 rounds,
three warmups and 30 samples, with randomized paired execution order (seed
314159). Every sample compares active/history cell text, widths, styles,
wrapping and cursor metadata after feeding and after each narrow/restore resize.
All accepted comparisons match. Native-default mixed-emoji comparisons are
excluded because their cell-width policies differ.

| Workload | Ghostty/native engine ratio before | After | Ghostty/common PTY host ratio before | After |
| --- | ---: | ---: | ---: | ---: |
| ASCII | 5.60x | 3.66x | 1.19x | 1.11x |
| ansi | 2.57x | 1.44x | 1.57x | 1.04x |
| Unicode | 5.97x | 5.98x | 4.97x | 4.91x |

The common PTY host is not AkiTTY's actual worker or Ghostty's app. It isolates a
shared transport path, excluding both applications' rendering. The Unicode
comparison uses grapheme mode on and does not describe the Mac app's default
Unicode behavior. These results narrow ASCII/ANSI throughput gaps; they do not
establish full-app parity, physical input latency, or Unicode parity.

The canonical gate passed locally, including 55 VT unit tests, two shared
contracts, Rust workspace tests/clippy, WASM, TypeScript, ABI, Swift, release
tooling, installer and public-file checks. Chromium and WebKit passed. The
existing macOS Firefox startup failure caused the configured local Firefox skip;
Firefox CI qualification remains outstanding. Swift ran 382 tests with three
opt-in skips and no failures. Debug and clean committed release app builds,
three-second startup smokes and ad-hoc signature verification passed. No
notarization or release publication was performed.

## Native pipeline follow-up

This pass measures the native host before changing its scheduling. The opt-in
`scripts/benchmark-native.sh OUTPUT.json [SAMPLES=60]` builds a local AppKit probe
from the normal release testable modules. It opens a focused 1360x900-point
window, drives real PTYs, and exercises snapshot, raster, upload and GPU command
completion callbacks. The observer is internal and inactive in ordinary app use.
It records no terminal contents. Run it with an unlocked desktop and retain
keyboard focus in the probe window; losing focus fails the measurement.

The original four scenes cover single-pane typing, typing alongside three ASCII streams,
typing alongside three Unicode streams, and scrolling with three Unicode streams.
Each producer writes one numbered line every 8 ms with backpressure. Synthetic
Enter events have matching key releases. Three warmups precede the measured
samples, with a fixed sequence of 83/97/113/91/109/101 ms input intervals to avoid
locking to one display phase. Process CPU covers the probe's user/system CPU,
including its PTY workers, but excludes producer children and WindowServer.

The latency metric ends at the GPU completion callback for a revision containing
the input marker or the requested viewport change. It does not measure physical
key-to-photon latency. Drawable presentation timestamps are counted separately.
Initial trials returned zero; all six formal runs returned positive timestamps,
but the probe retains only availability counts, not input-correlated presentation
times. These data therefore cannot supply event-to-presentation latency.
Raw phase samples, raster counts and uploaded bytes help distinguish where the
work is spent. GPU completion and drawable presentation are never conflated.

The candidates are coalescing visible unfocused panes at 30 Hz while retaining
focused and local-interaction responsiveness, and reducing unnecessary texture
uploads if measured damage supports it. Hidden panes retain their 4 Hz policy.
Any cadence change must preserve the final update, events, focus transitions and
shutdown. Texture history is deferred when full uploads correspond to genuinely
changed bitmap rows. VT/grapheme optimization and a new glyph renderer remain
separate work; this pass changes neither the Rust engine nor the browser artifact.

### Native refresh implementation

`FrameRefresh` retains one automatic refresh deadline and re-evaluates the current
interval when it fires. Earlier deadlines replace later ones; generations reject
stale cancelled callbacks. A visible unfocused pane uses 1/30 second, on ticks
[shared with other such panes](#panes-that-redraw-together), a hidden
pane 1/4 second, and focused or recently interacted-with panes bypass pacing.
Local input and grid resizing keep the bypass for 100 ms. Explicit polls for
scrolling, selection and visibility continue immediately. Shutdown invalidates
pending work before closing the session; the one-second safety timer is unchanged.

Deterministic clock/scheduler regressions cover burst coalescing, the final update
without another wake, focus gain, visibility restoration, hiding before a deadline,
stale callbacks and shutdown. A headless native-view integration regression also
checks that a burst's final text/title/bell arrive and late work does not poll a
closed session. Existing image animation, focus, input and raster tests remain
part of the full gate.

The initial 60-sample native preflight met the CPU-improvement criterion in all
three multi-pane scenes. Texture history was deferred: the Unicode scroll path
repaints the full bitmap, so those uploads are real damage, not only stale texture
copies. This pass reduces unnecessary refresh work and leaves pixel rendering,
protocol handling and frame damage semantics unchanged. Committed-candidate
measurements below determine the accepted scope of the improvement.

### Native committed-candidate remeasurement

Product baseline: `a0babc4f82907c82175bc375504c5b810d06743f` (1.3.28).
The unchanged scheduling baseline includes instrumentation at
`e0f1835ed44ab9bbf7425e3f43d50cead488bdde`; the implementation is
`e47b0c8ad0f1422dde2fb7157e70d821e53f73d1`. The baseline probe was frozen before
implementation; the candidate was built after committing it. The measurement
source tree stayed clean at the candidate commit throughout the formal runs.
Both probes use identical harness, renderer instrumentation and Rust source.

Six runs execute before/after/after/before/before/after on Apple M3 Max,
macOS 27.2.1, Rust 1.99.1, Swift 6.4.2 and Node 26.13.1. Each scene has three
warmups and 60 measured inputs per run: 180 latency samples per version/scene.
CPU is the median of three process user-plus-system percentages, where one fully
used core is 100%. Latency quantiles pool the 180 samples using nearest rank.
These are short repeated measurements on one host, without confidence intervals.

| Scene | CPU before | CPU after | CPU reduction | GPU completion p95 before | After |
| --- | ---: | ---: | ---: | ---: | ---: |
| Single-pane typing | 15.14% | 14.27% | 5.7% | 14.77 ms | 14.36 ms |
| Typing with three ASCII streams | 56.63% | 35.48% | 37.3% | 12.85 ms | 11.72 ms |
| Typing with three Unicode streams | 64.10% | 44.83% | 30.1% | 14.60 ms | 11.13 ms |
| Scrolling with three Unicode streams | 64.35% | 46.71% | 27.4% | 14.92 ms | 11.77 ms |

The three multi-pane scenes exceed the planned 15-20% CPU-improvement gate.
Their foreground GPU completion p50 rises from 7.00 to 7.78 ms, 6.21 to 7.03 ms,
and 7.21 to 8.12 ms respectively, while p95 and p99 fall. This is a measured
tradeoff, not a claim that every input becomes faster. The single-pane control
shows a much smaller difference; it does not establish a general single-pane gain.

| Scene | Background raster builds before | After | Total upload GiB before | After |
| --- | ---: | ---: | ---: | ---: |
| Single-pane typing | 0 | 0 | 1.09 | 1.09 |
| Typing with three ASCII streams | 1824 | 510 | 8.05 | 2.44 |
| Typing with three Unicode streams | 1796 | 510 | 8.45 | 2.59 |
| Scrolling with three Unicode streams | 1807 | 510 | 8.52 | 2.60 |

Counts and bytes are median totals over each approximately 5.84-second measured
window; upload totals include the foreground pane. Background rasters fall about
72%, consistent with retaining only the latest output at the lower cadence.
Unfocused visible panes now update at about 30 Hz, which is an intentional
smoothness tradeoff. Focus, local input and explicit scroll/selection polls retain
immediate refreshes. This change improves the native host's work under concurrent
output; it does not change the Unicode/grapheme engine gap, browser performance,
or establish full-app parity with Ghostty.

[The machine-readable record](../benchmarks/results/native-refresh-2026-11-14.json)
retains all 1,440 critical latency samples, raw CPU windows, per-pane counts,
phase quantiles, geometry, source/binary fingerprints and original raw-file
hashes. Full phase arrays and build logs remain local benchmark artifacts.
Reproduce a single run with `scripts/benchmark-native.sh OUTPUT.json 60` from
each pinned tree, preserving focus and the same display geometry; alternate the
versions as above. `AKITTY_NATIVE_PROBE_SAVE_APP` can retain an immutable probe
app to repeat runs without rebuilding; its Sparkle dependency must stay unchanged.

The full local `scripts/verify.sh` gate passed, including 389 Swift tests with
three opt-in skips and no failures. Chromium and WebKit passed; the existing
Firefox startup error (`Could not find profile folder`) triggered its configured
local skip, so fresh CI Firefox qualification remains outstanding. Debug and
clean committed release app builds, three-second startup smokes and ad-hoc
signature checks passed. WASM provenance was verified and its artifact is
unchanged. No notarization or release publication was performed.

## Native scroll qualification plan

The next bounded pass starts from `263d509` (1.3.29), including the accepted
unfocused refresh policy. It first attributes native work before changing the
renderer. The candidates are Unicode full-scroll repaint and unchanged foreground
polling; elapsed phase times and callback counts alone do not establish CPU share.
Reference review remains ideas-only. No VT, WASM, cell-storage or ABI rewrite is
part of this pass.

The native probe now correlates GPU completion and drawable presentation
independently. Each input records a base revision, a matching snapshot target,
and the first qualifying callback timestamp at or after that target. Reordered
delivery is reconciled by timestamp, and GPU completion cannot consume a pending
presentation. Superseding revisions remain recorded, so a later frame is not
mislabelled as the exact target frame. This is synthetic input-submission latency,
not physical key-to-photon latency. Echo is disabled and the foreground helper
emits complete lines only, so typing markers cannot appear before Enter submits
the line. Missing presentation callbacks remain null with their denominator;
invalid times and callback-buffer overflow are reported, not treated as fast.

Two additional scenes emit eight lines every 8 ms with backpressure, alongside
the existing one-line scenes. `AKITTY_NATIVE_PROBE_SCENES` selects a comma-separated
subset. `AKITTY_NATIVE_PROBE_PROFILE` sets an output prefix for four-second macOS
`sample` captures during each scene's measured window. Profiled runs are labelled
and excluded from performance comparisons; original stack files remain local.
Deterministic correlation checks run through `scripts/test-native-trace.sh` in
the canonical gate. The same instrumented harness must be used for both versions.

Only a confirmed material hotspot proceeds to a small prototype. Unicode bitmap
scroll reuse must match full repaint bytes across fonts, scales, CJK, emoji,
decorations, cursor and selection, preserving fallbacks for unsafe geometry or
glyph placement. CPU bitmap scrolling changes all destination texture rows and
does not by itself reduce the required GPU upload region. Adoption requires at
least 15% representative process CPU reduction or a material reproducible
presentation-p95 improvement, without visual or foreground p50/p95 regression.
An unsuccessful candidate is discarded rather than expanding into a renderer
rewrite. After correctness gates and an implementation commit, alternating
committed-baseline/candidate runs determine the accepted result.

### Rejected Unicode scroll experiment

Fresh four-second sample captures on the instrumented baseline found raster
self-weight estimates of 28.4% (Unicode scroll) and 32.1% (Unicode burst) among
non-wait stacks, versus 5.1% for ASCII typing. Snapshot estimates were 4.0-7.6%,
including changed and unchanged calls. Scheduler/unattributed leaves remain in
the denominator; these are approximate stack shares, not measured thread CPU
fractions. Profiled runs are excluded from performance comparisons.

The first placement-phase-only prototype failed 14 pixel comparisons for Menlo
17.25 pt at 3x. Rejecting scaled glyph reuse fixed those mismatches but made the
mixed-emoji row path entirely conservative. The revised, subsequently rejected prototype moved
retained bitmap rows and redraws unsafe glyphs inside their existing cell clips,
provided those clip edges are whole device pixels. It reuses an unscaled cached
line only when source/destination placement has identical scale/x and an exact
integer y translation with matching `CGFloat` and `Float` pixel phases. Cache
misses and scaled lines redraw. Decorations still redraw their whole row;
fractional cell boundaries, images, composition, cropped and changed layouts
retain conservative fallbacks. Rendering and glyph-fitting rules are unchanged.

Repair spans use the same merged-cluster box as the ordinary per-glyph clip;
backgrounds and intersecting glyphs repaint within the union of those spans and
full dirty rows. Old/new cursor rows remain full repairs. Every actual bitmap
scroll still reports the entire grid as GPU damage, including all repaired spans.
This prototype targets CPU painting work, not the upload region required by a
scroll. A passing pixel matrix establishes correctness for its covered cases;
committed-candidate remeasurement must still satisfy the performance gate above.
For this evaluation, CPU acceptance requires at least 15% median reduction in a
target Unicode scene with improvement in all three before/after pairs. The
presentation alternative requires at least 10% and 2 ms pooled p95 improvement,
with improvement in every pair beyond concurrent single/ASCII control movement.
Neither route permits a visual mismatch or a foreground/control latency
regression outside the observed run variation. An inconclusive result rejects
the product candidate; no second optimization line follows in this pass.

The extended matrix compares 270 coalesced Unicode frames against stateless full
painting across Menlo/Courier, 13/13.5/17.25 pt and 1x/2x/3x, including selected
text, cursor visibility, fitted emoji, combining marks, box drawing and decorated
rows. Separate fractional-scale, cropped and IME cases check fallback equality.
Existing randomized raster, glyph batching, layered rendering and font tests
also remain required. `NativeInputTrace` rejects a new submission until the last
GPU completion identifies its target, while earlier presentations can remain
pending; overlapping submission rejection and stale-history eviction have
explicit regressions. External CLI advice is independently checked against the
unchanged full-grid damage and per-glyph clipping paths.

### Committed-candidate evaluation and rejection

The instrumented baseline is `a29537a`; the experimental implementation is
`7a89fe893d85897b2011e426550aa401fecb864f`. Six alternating runs used frozen
release probes, the same Rust sources, harness, geometry and dependencies, with
three runs per version, six scenes and 60 inputs per scene/run. All 2,160 inputs
had valid GPU and presentation samples. CPU values are medians of three process
user/system CPU percentages; presentation quantiles pool 180 samples per
scene/version. No sampler, build or test ran during timed comparisons.

| Scene | CPU baseline | Candidate | CPU change | Presentation p95 baseline | Candidate |
| --- | ---: | ---: | ---: | ---: | ---: |
| Single typing | 15.37% | 14.73% | -4.2% | 38.05 ms | 37.84 ms |
| ASCII streams + typing | 39.81% | 39.35% | -1.2% | 32.29 ms | 31.71 ms |
| Unicode streams + typing | 47.22% | 49.74% | +5.3% | 31.01 ms | 31.58 ms |
| Unicode streams + scroll | 48.06% | 49.08% | +2.1% | 31.58 ms | 33.76 ms |
| ASCII burst + typing | 49.17% | 48.68% | -1.0% | 31.54 ms | 32.65 ms |
| Unicode burst + typing | 46.05% | 53.25% | +15.6% | 30.97 ms | 32.80 ms |

The candidate failed both declared acceptance routes. No target scene reached a
15% CPU reduction; presentation p95 did not improve. Unicode scroll/burst tails
also regressed. Single/ASCII control movement is not evidence of a Unicode win.
The one-batch preflight's apparent 0-9% CPU reductions and shorter burst tail did
not hold in the committed-candidate comparison. The results do not identify a
single causal mechanism for the extra cost; eligibility scans, merged-cell
work and complex clip regions add work that component raster counts alone do
not capture. These remain hypotheses, not a second optimization plan.

The renderer experiment was reverted. The native refresh policy and renderer
therefore retain their baseline behavior. The benchmark-only independent
GPU/presentation correlation, burst scenes, overlap/overflow regressions and
expanded Unicode pixel-equivalence tests remain. The latter intentionally do
not require the rejected Unicode reuse branch: they protect the conservative
fallback and can reject future unsafe changes. No additional GPU, cell-layout,
VT or polling optimization follows in this pass.

[The evaluation record](../benchmarks/results/native-scroll-rejected-2026-11-14.json)
retains all critical latency samples, per-run CPU windows, phase quantiles,
geometry, source/binary fingerprints, approximate profile summaries and hashes
of full local raw files. Presentation is a drawable timestamp for a target or
later revision, not physical key-to-photon time. Process CPU excludes producer
children and WindowServer; no energy or full-app Ghostty parity claim is made.

Both the experimental and restored trees passed the full local canonical gate:
391 Swift tests, three opt-in skips and no failures, plus the standalone trace
regressions and Rust/ABI/WASM/TypeScript/release-tooling checks. Chromium and
WebKit passed. The existing Firefox profile-folder startup failure caused its
configured local skip; fresh CI Firefox qualification remains outstanding.
Experimental debug and clean committed release app builds, startup and signature
checks passed, as did the real four-PTY/two-tab `TerminalWindow` smoke. Final app
build/startup qualification follows the restoration commit. No release or
notarization was performed. Grok, agy, Muse and Kimi supplied substantive scoped
close-out reviews supporting rejection; their advice is not test evidence.

## GPU glyph atlas

`MetalText.swift` adds a second Metal path for ordinary terminal text. It exists to stop re-rasterising and
re-uploading a whole window bitmap when only a few rows of ASCII change; the software rasterizer stays the
reference and the fallback.

- A font glyph is shaped and rasterised by CoreText once, at the exact device-pixel position the rasterizer would use,
  and stored in one 2048x2048 R8 coverage texture (about 4 MiB). Font masks are keyed by style, text and foreground
  colour, because macOS font smoothing is colour-dependent: a colour-independent mask differed from the
  reference by up to ~50/255, while a mask rasterised in the text colour stays within 2/255. Box, block and braille
  scalars use `CellGlyphs` to rasterise colour-independent masks keyed only by scalar and device geometry.
- Shelf packing bounds the atlas in entry count as well as size. When it fills it is recreated and every row is
  re-encoded, so eviction costs work but never correctness. Rebuilds are rationed per font/scale/grid/theme epoch:
  a storm that would refill the atlas on every frame stands the path down to the software rasterizer instead of
  rasterising the whole window through CoreText each frame, and a frame that needs more distinct masks than the
  entry cap is refused outright rather than drawn with missing glyphs. Both cases redraw correctly through the
  renderer at its ordinary incremental cost.
- Instance rows live at a fixed per-row stride. While no frame is in flight, an update writes only the rows the
  core damaged and zeroes the unused tail of each row, so a row that shrank needs no second draw call. While a
  frame may still be reading the buffer, the upload instead publishes a complete replacement built from a
  one-buffer CPU mirror, and the retired buffer returns to a pool of at most two once the frame that owned it
  completes; no upload ever edits bytes the GPU may still read. The mirror, the draw buffer and that pool are the
  hard bound (about four buffers of `rows x (2 x cols + 4)` instances at most). Unused slots are zeroed degenerate
  quads. A row that would exceed the stride is an error that hands the frame to the rasterizer, never a truncation.
- New masks are appended at atlas coordinates that were never written before, so an atlas upload cannot disturb a
  texture a frame in flight is sampling; only a recreate allocates a new texture. The texture's lifetime matches the
  mask cache: a frame drawn by another path (IME, other non-ASCII text, an image) drops the instance buffers but keeps
  the atlas, so returning to the atlas reuses every cached mask. Both are released together when the pane leaves its window.
- Glyph quads are clipped to their cell box, matching the rasterizer's per-cell clip, and solid quads (cell fills,
  selection and find highlights, cursor bands) are converted from `CGColor` through the same one-pixel device-RGB
  bitmap the CPU bitmaps and the Metal clear colour use.
- Frames with Kitty images keep the existing layered path, so image compositing is unchanged. IME composition,
  non-geometric non-ASCII text, wide cells, underlined or struck-through cells and backing scales outside 1x-3x
  keep the software rasterizer.

`MetalTextRenderingTests` compares offscreen GPU frames against `GridRasterizer` output for ASCII and geometric
cell glyphs at 1x, 2x and 3x, ANSI colours and highlights, all four cursor styles and a non-default theme. The worst channel difference is
2/255 with more than 95% of pixels byte-identical at every tested scale; the residual is blending rounding on
antialiased edges. The same suite covers atlas reuse, the entry cap and eviction path, dirty-row-only uploads,
layout invalidation and resource release. Component timings (raster versus atlas upload) are not yet measured,
so this is an equivalence and correctness result, not a speed claim.

## Native snapshot row certificate

A partial snapshot has always rehashed every visible cell to decide which rows changed, so even a quiet
poll paid for the whole grid. The certificate stage replaces that scan with a validity check: a row whose
cells cannot have changed keeps its previous hash and is never read.

- Each viewport position stores the row it held when its hash was sent, as `(row.id, row.generation)`
  (`RowStamp`). Row identity alone is not enough, because a recycled or reflowed row can keep an id;
  generation alone is not enough, because rows move between positions when the screen scrolls.
- Content identity is not the whole picture. A palette change (OSC 4, 10, 11, 12, 104, 110-112 or a host
  theme), DECSCNM reverse video, a selection drag and a search mark all repaint a row without moving any
  cell generation. Those fold into one appearance stamp per snapshot, built from the resolved palette
  (259 slots through `Palette::resolve`, plus `base_background` and `cursor`), the terminal geometry,
  `reverse_video`, the resolved selection range, the search ranges and the active mark, and the cell pixel
  size used to decode placeholder fragments. A row is reused only while that stamp is unchanged, and any
  uncertain change costs a rescan rather than a stale frame.
- Rows carrying placeholder cells are always rescanned. Decoding their image fragments reads the graphics
  state. A cell generation does not cover an image retransmit or a moved placement, so certifying those
  rows clean would silently drop visible image fragments.
- The dirty flag, scroll-shift detection, the partial/full decision, the bounded link table, the crowded
  table fallback, placeholder failure restoration and the one-shot event accounting are unchanged; the
  certificate only decides whether a row's hash has to be recomputed. A crowded table or an oversized
  build still drops the baseline, so the next poll is a full snapshot.
- Both passes now walk rows instead of cells: the hash pass visits only rows without a certificate, and the
  cell emitter visits only rows the comparison marked dirty. A partial that changes one row reads one row.

`Model::scanned_cells`, present in test builds, records how many visible cells a snapshot's hash pass read,
which is what makes the reuse observable instead of assumed. The tests assert that an unchanged screen reads
zero cells, that a single recoloured or retyped row reads one row, and that palette, DECSCNM, selection,
search, ED2, ED3 and RIS changes rescans rather than reusing a hash that would paint the old frame. Every
case also merges the partial into a client copy and compares it with a second model that saw the same bytes
and answers with a full snapshot, so the wire contract is checked alongside the fast path.

This stage is an algorithmic change with correctness coverage only. No timing or profile measurement of the
snapshot path was taken for it, so it carries no speedup figure and should not be read as one.


## Integrated I/O, VT, snapshot and renderer pass

Baseline for all controlled comparisons below is `dab8d910318034559b96b1525b4fca67ced3e51b`
in an immutable worktree; the candidate is the integrated uncommitted performance change. The
canonical `scripts/verify.sh` gate passed, including Rust, WebAssembly, TypeScript, ABI, release
 tooling, installer, public-file and 411 Swift tests. The debug app bundle passed ad-hoc signature
verification and a three-second startup smoke. The release bundle script itself requires a clean
commit and was not run; no commit or publication was made.

### Engine and real PTY throughput

The canonical native/WASM benchmark used 120x40, 1,000 history rows, 32 rounds and 15 samples,
with two baseline/candidate pairs. Rates are median MiB/s and final state agreement passed in every
run. ANSI is near baseline rather than a regression; synchronized-screen is also close to baseline.

| Workload | Native baseline | Native candidate | Change | WASM baseline | WASM candidate | Change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 296.26 | 368.17 | +24.3% | 175.55 | 195.60 | +11.4% |
| ANSI | 195.60 | 190.29 | -2.7% | 144.61 | 149.06 | +3.1% |
| Unicode | 31.67 | 39.19 | +23.7% | 24.74 | 29.76 | +20.3% |
| Long lines | 226.94 | 268.68 | +18.4% | 148.27 | 172.94 | +16.6% |
| Alternate screen | 65.13 | 68.12 | +4.6% | 42.18 | 52.38 | +24.2% |
| Synchronized screen | 90.45 | 88.35 | -2.3% | 74.07 | 78.03 | +5.3% |

The real PTY probe ran twice per version with the same 8 MiB fixtures. Reported values are the
median of the two p50 rates; these are host/model measurements, excluding rendering.

| Workload | Baseline MiB/s | Candidate MiB/s |
| --- | ---: | ---: |
| ASCII | 97.34 | 107.87 |
| ANSI | 58.95 | 105.83 |
| Unicode | 62.40 | 112.52 |

The VT implementation uses a 16-byte common cell, bounded four-slot prepared-style templates,
batched narrow/wide writes, conservative stateful-grapheme fallback, and parser-validated `&str`
runs that avoid a second whole-run UTF-8 validation. History charging remains exact: distinct side
records are counted once per row, with incremental common-path accounting and conservative full
recomputation for complex edits, reflow and more than four records. RGB blanks and combining/link
records cannot bypass the 64 MiB bound.

The PTY host uses a bounded two-stage reader/parser ring with four 64 KiB slots. Gathering fills
available bytes without waiting, publishes on full/would-block/EOF/error/stop, and preserves
backpressure, reply order, final drains and bounded shutdown. Host notification is once per applied
batch. Ordinary filter and parser event allocations are reused.

### Snapshot and native pipeline

Snapshot row certificates reuse a previous hash only while row identity, generation and appearance
are unchanged. Appearance covers palette resolution, reverse video, selection, search and cell pixel
state. Placeholder rows always rescan; dirty rows alone are emitted. Full-vs-partial reconstruction
covers palette changes, selection/search, scrolling, resize/reflow and failure recovery.

The native probe used 60 inputs per scene, with GPU completion and drawable presentation sampled
independently. It is synthetic input-submission latency, not physical key-to-photon time. CPU is
process user-plus-system time, excluding producer children and WindowServer.

| Scene | CPU baseline | CPU candidate | Upload baseline MiB | Upload candidate MiB |
| --- | ---: | ---: | ---: | ---: |
| Single typing | 13.50% | 11.77% | 1109.8 | 724.7 |
| ASCII streams + typing | 37.92% | 29.02% | 268.8 | 72.5 |
| Unicode streams + typing | 51.82% | 53.28% | 267.8 | 72.1 |
| Unicode streams + scroll | 54.01% | 53.83% | 280.2 | 280.2 |
| ASCII burst + typing | 52.56% | 30.89% | 269.3 | 73.2 |
| Unicode burst + typing | 51.80% | 52.68% | 267.0 | 71.8 |

ASCII multi-pane CPU falls 23-41% and upload volume about 73%. Single-pane CPU falls 13% and upload
volume 35%. Unicode raster work remains on the conservative CPU fallback and is not a CPU or latency
victory; upload savings there come from scheduling and upload behavior rather than a Unicode glyph
atlas. Presentation p95 is similar to baseline, with run-to-run variation, so this pass does not claim
a presentation-latency improvement.

The Metal text path rasterizes font and geometric cell masks once into a bounded atlas and keeps per-row instance
buffers. Idle GPUs accept partial row updates; busy GPUs receive a complete replacement buffer from
a bounded pool, never an in-flight rewrite. Non-geometric non-ASCII, wide, decorated, image, IME and unsupported
geometry cases retain the CPU rasterizer. CPU fall-through after an atlas frame repaints fully rather
than using a stale bitmap. Solid fills are byte-identical; antialiased glyph comparisons stay within
2/255 in the tested 1x/2x/3x matrix.

These results close the targeted ASCII/Unicode engine and PTY bottlenecks without claiming full-app
Ghostty parity, physical input latency parity, or identical performance for every terminal workload.

## Unicode grapheme hot path

A fresh matched-engine probe on Apple M3 Max measured the integrated candidate above at 41.21 MiB/s
against 190.37 MiB/s for `libghostty-vt 1.0.1` (4.62x). CPU samples identified repeated grapheme
classification, an unnecessary scalar fallback for every pictograph, repeated exact segmentation and
width measurement of the same clusters, and avoidable combining/spacer allocations. Reference review
informed the property-reuse and batching concepts; the implementation remains independently authored.

The print path now carries one classification into the next pair decision, batches standalone narrow
and wide codepoints, checks ordinary-script ranges before the mark table, prepares one style template
per printable run, and removes a temporary regional-indicator allocation. Grapheme joins take the cell
out of the grid rather than cloning its side record. Default-style wide spacers no longer allocate an
empty record, and a cell's first combining allocation reserves eight marks while retaining the 16-mark
limit and exact capacity-based history accounting.

A bounded 16-slot cache remembers exact break and unclamped width results for repeated candidate
clusters. Keys are complete UTF-8 strings in fixed 72-byte arrays (not hashes), so collisions cannot
change behavior. An eight-slot version thrashed on an 11-cluster emoji workload; 16 slots removed that
working-set eviction. Oversized keys are not retained. All column clamps, wrapping, row generations,
history accounting and event behavior still run through the original mutation path.

The direct comparison uses 120x40, no history, grapheme support enabled, 256 rounds, three warmups and
30 samples with randomized per-sample engine order. Every sample compares text, widths, styles,
wrapping and cursor metadata after feeding and both resize steps; all comparisons match. Rates are p50
MiB/s. Before/after drivers ran sequentially with ordinary desktop activity present.

| Unicode workload | Akitty before | Akitty after | Change | Ghostty after | Ghostty / Akitty after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mixed | 41.30 | 69.74 | +68.9% | 194.71 | 2.79x |
| CJK | 79.64 | 154.42 | +93.9% | 398.14 | 2.58x |
| Standalone emoji | 56.25 | 173.43 | +208.4% | 479.80 | 2.77x |
| Complex emoji | 21.96 | 42.52 | +93.6% | 129.49 | 3.05x |
| Combining text | 28.86 | 37.73 | +30.7% | 83.53 | 2.21x |

The canonical 15-sample/32-round engine benchmark retains native/WASM state agreement in all six
workloads. Its Unicode rates improve from 39.19 to 65.53 MiB/s native and 29.76 to 43.96 MiB/s WASM.
The real native PTY probe reports 111.90 MiB/s Unicode (112.52 before this pass), 106.20 ASCII and
107.27 ANSI; this is a different grapheme-default worker/model measurement, not a matched Ghostty
comparison. No rendering or physical input latency improvement is claimed, and Ghostty remains faster
in these engine probes. The [raw record](../benchmarks/results/unicode-hotpath-2026-11-17.json) retains
source/artifact hashes, configuration, direct-comparison samples and the canonical engine result.

### Unicode follow-up: boundary reuse, UTF-8 and symbols

A second profile found three decisions for one joining pair: the ASCII-run probe, the cell run and
the scalar grapheme fallback each classified both sides. The run now returns its first unconsumed
join verdict, and a non-ASCII first character skips the ASCII probe entirely. Complete-feed tests
count classifications through joins and split UTF-8 chunks. CR×LF also reaches its GB3 exception
before the general control-break rules; every scalar is checked as a tail against exact segmentation.

The parser validates a complete multibyte scalar with inline lead/continuation and overlong/surrogate
checks instead of calling the general UTF-8 decoder for every scalar. Tests compare this check with
the standard decoder over every three-byte input, a four-byte boundary matrix and every Unicode
scalar. Common punctuation and symbol blocks no longer fall through the full combining-range chain.
U+2100–2BFF is conservatively treated as possible pictographs: ordinary neighbours break directly,
while anything after ZWJ still requires exact segmentation. CJK, Hangul, regional indicators and
emoji answer before the broad range tables.

Stationary same-width joins append in place, retain the existing trailing cell and record the actual
modified prefix. Width changes and wrapping retain the complete wide-cell repair. Exact-analysis
break entries no longer measure an unused cluster width. A 64-slot direct-mapped hash cache was
measured and rejected because it regressed common complex-emoji and combining workloads; the bounded
16-slot exact-key cache remains.

Repeating the matched comparison above against the `8ac2953` candidate gives the following p50 rates.
All cell and resize comparisons match.

| Unicode workload | Akitty before | Akitty after | Change | Ghostty after | Ghostty / Akitty after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mixed | 69.74 | 102.53 | +47.0% | 193.91 | 1.89x |
| CJK | 154.42 | 172.23 | +11.5% | 387.06 | 2.25x |
| Standalone emoji | 173.43 | 188.73 | +8.8% | 479.78 | 2.54x |
| Complex emoji | 42.52 | 71.44 | +68.0% | 128.40 | 1.80x |
| Combining text | 37.73 | 51.70 | +37.0% | 82.87 | 1.60x |

A separate mixed punctuation, arrows, box drawing and symbol workload improves from 22.84 to 149.66
MiB/s (6.55x) after the classification expansion. Its baseline is the verdict-reuse candidate
immediately before that expansion, not `8ac2953`. The canonical 30-sample/128-round Unicode rate is
90.98 MiB/s native and 64.90 MiB/s WASM. The preceding section's 65.53/43.96 rates used 15 samples
and 32 rounds, so they are not a same-configuration baseline for these figures. The actual PTY worker
reports 107.97 MiB/s ASCII, 106.70 ANSI and 113.77 Unicode. These are engine and worker/model measurements,
not full-application or physical-input parity claims. The [follow-up raw record](../benchmarks/results/unicode-followup-2026-11-18.json)
contains source/artifact hashes, all direct samples, symbol samples, canonical results and PTY samples.

### Unicode follow-up: cached scalar properties and bounded wide repairs

A fresh profile and two independent source reviews found that each non-ASCII scalar paid for a
boundary classification and a separate width lookup. The run now reads both properties from one
byte. A bounded array of lazy 256-scalar pages supplies those bytes; each page is initialized from
AkiTTY's existing classifier and `UnicodeWidthChar`, rather than from a second hand-maintained
Unicode table. The payload is bounded at 1,114,112 bytes if every page is used, while ordinary text
touches only a few pages. `OnceLock` makes concurrent initialization safe. All scalar properties
match the original functions, including concurrent first use, and unknown widths retain the
original lookup. Full-cluster segmentation and width measurement are unchanged.

Width-changing grapheme repairs also invalidated the whole row's modified prefix even though their
writes cover at most the glyph and its neighbour. Those repairs now record their actual end column,
as same-width joins already did. Generation advances, wide-neighbour cleanup, wrapping and history
accounting are unchanged. A regression checks the bounded prefix, and the existing differential
prefix-reset, scalar/run, cell and resize comparisons pass. Two smaller experiments—carrying a few
hand-classified widths without page caching, and filtering the exact cluster cache by a tail
fingerprint—were rejected because they reduced throughput.

Repeating the matched comparison against `1c9cfac` gives these p50 rates. The candidate runs use
120x40, no history, grapheme support enabled, 256 rounds, three warmups and 30 randomized paired
samples; every cell and resize comparison matches.

| Unicode workload | Akitty before | Akitty after | Change | Ghostty after | Ghostty / Akitty after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mixed | 102.53 | 123.66 | +20.6% | 191.12 | 1.55x |
| CJK | 172.23 | 193.23 | +12.2% | 393.72 | 2.04x |
| Standalone emoji | 188.73 | 214.86 | +13.8% | 484.46 | 2.25x |
| Complex emoji | 71.44 | 84.81 | +18.7% | 128.00 | 1.51x |
| Combining text | 51.70 | 58.73 | +13.6% | 80.84 | 1.38x |

The canonical 30-sample/128-round Unicode rate is 104.00 MiB/s native and 74.43 MiB/s WASM,
compared with 90.98/64.90 under the same configuration before this pass. The final actual-PTY run
reports 102.45 MiB/s ASCII, 102.06 ANSI and 103.02 Unicode. That worker uses different grapheme
defaults and is not a matched Ghostty comparison; a prior run with severe scheduling outliers was
not used for the reported rates.

Ghostty remains faster in these engine probes. The results do not establish full-application,
rendering or physical-input parity. The [property-page raw record](../benchmarks/results/unicode-property-pages-2026-11-18.json)
contains the direct samples, source/artifact hashes and final canonical and PTY measurements.

### Unicode follow-up: inline combining storage

Profiling after the property-page pass still showed two allocations on a cell's first combining
mark: one for the shared side record and another for its vector buffer. Combining storage now holds
up to eight marks inside that record. The ninth mark moves the ordered sequence into a fixed
16-slot boxed array; the sixteenth is accepted and the seventeenth is rejected before mutation.
A fixed spill makes history charging deterministic even after copy-on-write. Debug output and
equality inspect only the visible mark slice. New records receive their first mark directly, while
existing shared style/link records still detach through `Arc::make_mut`. Spacers never inherit
marks, and the row charge includes the record and any spill exactly once.

The tradeoff is a larger side record, including style-only records, offset by eliminating the
separate allocation for the common one-to-eight-mark case. Tests cover ordered marks at 8/9/16,
the rejected seventeenth, inline and spilled clones, shared templates, links, spacers, exact history
charges and scalar/run agreement. A `strong_count` shortcut and a 64-slot identity scratch for
history recounts were both measured and rejected: neither improved the paired history-enabled runs.
Those history runs are Akitty-only because Ghostty's history row semantics differ, so they are not
reported as a cross-engine comparison.

Repeating the matched history-zero comparison against the property-page candidate gives the
following p50 rates, with every cell and resize comparison matching:

| Unicode workload | Akitty before | Akitty after | Change | Ghostty after | Ghostty / Akitty after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mixed | 123.66 | 126.82 | +2.6% | 193.02 | 1.52x |
| CJK | 193.23 | 191.81 | -0.7% | 382.68 | 2.00x |
| Standalone emoji | 214.86 | 216.20 | +0.6% | 472.56 | 2.19x |
| Complex emoji | 84.81 | 84.95 | +0.2% | 127.69 | 1.50x |
| Combining text | 58.73 | 65.35 | +11.3% | 82.80 | 1.27x |

Small non-combining differences are run-to-run variation, not claimed regressions or improvements.
The canonical Unicode rate is 110.19 MiB/s native and 76.27 MiB/s WASM, compared with 104.00/74.43
before inline storage. The [inline-combining raw record](../benchmarks/results/unicode-inline-combining-2026-11-18.json)
contains direct samples, paired history measurements, rejected-experiment results, source hashes
and the canonical result. Ghostty remains faster, and no full-application or physical-input parity
is claimed.

## Ultra throughput with several busy sessions

On 24 December 2026 we compared the Standard and Ultra settings on an Apple M3
Max with macOS 27.2. The [benchmark](../benchmarks/README.md#several-busy-sessions)
runs real shells, the PTY workers and the parser, without drawing. Each run
prints 64 MiB of ASCII, coloured and CJK text split evenly between the sessions.
One more shell answers with a few bytes or with a 3 KiB redraw. Values are
medians of six runs per setting in alternating order. Other apps were open.

| Busy sessions | Standard MiB/s | Ultra MiB/s | Standard CPU ms/MiB | Ultra CPU ms/MiB | Standard 3 KiB redraw p50 / p95 | Ultra 3 KiB redraw p50 / p95 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 263.9 | 266.3 | 7.5 | 7.5 | 0.17 / 0.26 ms | 0.17 / 0.21 ms |
| 2 | 300.0 | 302.6 | 12.9 | 12.6 | 0.19 / 0.29 ms | 0.27 / 0.53 ms |
| 4 | 140.7 | 286.3 | 46.0 | 14.4 | 0.36 / 0.39 ms | 0.59 / 0.87 ms |
| 8 | 107.7 | 271.3 | 94.5 | 17.4 | 0.54 / 0.66 ms | 1.12 / 1.47 ms |
| 16 | 79.6 | 283.2 | 171.8 | 19.6 | 0.71 / 2.19 ms | 2.23 / 2.70 ms |
| 32 | 75.2 | 267.3 | 182.9 | 23.9 | 0.74 / 4.17 ms | 4.54 / 5.15 ms |

CPU covers the shells, `cat` and AkiTTY's core, without the test's own polling.
Latency percentiles are taken per run, then the median across runs. A short echo
stayed at 0.09 ms p50 in Ultra at every count.

**Why.** XNU's PTY output queue holds 1 KiB, so each read returns at most that
much and wakes the writer. With four or more busy PTYs, those calls contend in
the kernel. A reader that only discarded the bytes showed the same drop, so the
parser is not the cause. Ultra lets two readers drain at a time, one 64 KiB slot
per turn, first in, first out. A reader publishes what it has before it waits.

**When the CPU is busy.** In an earlier version, one of six Ultra runs with 32
sessions fell to 109.4 MiB/s. The system load was not recorded, so its cause is
not proven. The run did not recur in 70 further runs on the same Mac. Starting 16
other busy processes gave runs that slow. The programs and readers then wait to
be scheduled, turns change hands after a few KiB, and a turn stands idle until
its next reader runs. Ultra now admits a third reader for 25 ms whenever a turn
starts 200 µs late. The table shows milliseconds to finish 64 MiB next to 16 busy
processes, from 24 interleaved runs each.

| Busy sessions | Mode | Median | p90 | Longest |
| ---: | --- | ---: | ---: | ---: |
| 4 | Standard | 527 | 632 | 861 |
| 4 | Ultra, always two readers | 719 | 889 | 1,081 |
| 4 | Ultra | 590 | 697 | 772 |
| 32 | Standard | 632 | 711 | 874 |
| 32 | Ultra, always two readers | 420 | 690 | 867 |
| 32 | Ultra | 355 | 477 | 672 |

So with four busy sessions on a Mac whose CPU is already full, Ultra is still
about 12% slower than Standard. A third reader all the time took 13% longer with 32
sessions on an idle Mac. Holding a turn 20 to 200 µs longer for a paused program
saved up to 9% on an idle Mac but was slower on a busy one.

**Limits.** One and two sessions show no gain. The total stays near 300 MiB/s
or below because each PTY still moves 1 KiB at a time. The redraw column is the cost: at
32 sessions the median grows by about 4 ms. Drawing was not measured.
Workspace daemons and other apps are separate processes and do not share turns.

**Rejected: longer spinning.** Retrying an empty read for 20, 50 or 200 µs
instead of 16 times gave no repeatable gain for one session (ASCII medians of
264 to 267 MiB/s in every variant). With four sessions, a discarding reader that
spun was slower than one that slept, about 157 against 240 MiB/s.

## Several busy windows in five terminals

On 25 December 2026 (UTC) we compared a release build of commit `24616c2`, which is
newer than 3.0.3, with Ghostty 1.4.0, cmux 0.65.2.2, Alacritty 0.17.0 and Kitty
0.51.0 on an Apple M3 Max with macOS 27.2.1. Each app opened 17 windows of 100×24
cells across three 1x displays, and no window covered another. The table shows
medians of five app launches.

| | AkiTTY Standard | AkiTTY Ultra | Ghostty | cmux | Alacritty | Kitty |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 busy window, MiB/s | 287.1 | 292.9 | 248.0 | 257.3 | 126.4 | 87.1 |
| 4 busy windows, MiB/s | 157.4 | 309.9 | 138.2 | 137.1 | 236.2 | 146.2 |
| 16 busy windows, MiB/s | 88.1 | 293.0 | 13.0 | 13.2 | 103.4 | 135.3 |
| 16 busy windows, app CPU ms/MiB | 77.5 | 12.4 | 1,086.4 | 1,096.2 | 44.4 | 13.2 |
| 4 busy windows, 3 KiB redraw p50 | 0.26 ms | 0.49 ms | 0.28 ms | 0.29 ms | 2.70 ms | 23.17 ms |
| 16 busy windows, 3 KiB redraw p50 | 0.71 ms | 2.07 ms | 6.37 ms | 3.68 ms | 20.35 ms | 87.34 ms |
| 16 busy windows, 3 KiB redraw p95 | 1.62 ms | 2.59 ms | 47.49 ms | 50.78 ms | 28.28 ms | 112.59 ms |
| 16 visible agents, app CPU | 62.7% | 61.8% | 86.2% | 84.9% | 49.9% | 38.5% |
| 16 visible agents, app CPU cycles, billions | 5.60 | 5.42 | 10.15 | 8.89 | 7.79 | 6.02 |
| 16 visible agents, app memory, MiB | 512 | 515 | 706 | 920 | 832 | 642 |
| 16 agents, app hidden, app CPU | 13.0% | 12.9% | 14.2% | 23.9% | 11.1% | 12.2% |
| 16 agents, app hidden, app memory, MiB | 329 | 328 | 240 | 512 | 539 | 605 |

**What this shows.** Ultra keeps its total with 16 busy windows, at 2.2 times
Kitty, the next highest. Standard does not: Alacritty is ahead of it with 4
windows, and Kitty and Alacritty with 16. To show 16 simulated agents, AkiTTY used
less CPU time than Ghostty and cmux, but 1.3 times Alacritty and 1.6 times Kitty.
It used the least memory of the five while its windows were visible; with the app
hidden, Ghostty used less.

AkiTTY used the most CPU time after Ghostty and cmux, yet the fewest CPU cycles. Its
work ran at a lower average clock speed. We did not measure energy, so we do not
claim that it uses less power.

**Change since the first run.** Earlier the same day we ran this test with commit
`d286e8a`, three launches per app. AkiTTY then used 80.1% CPU and 600 MiB for the
visible agents. With the three changes described in the next sections, it used 62.7%
and 512 MiB. The other four apps used about the same CPU in both runs: Ghostty 88.3% then 86.2%, cmux 82.5%
then 84.9%, Alacritty 50.3% then 49.9%, and Kitty 37.9% then 38.5%.

**Method.** Busy windows each write 32, 16 or 4 MiB of ASCII, ANSI colour or CJK
lines, starting together. The rate is all bytes divided by the time until the last
window answers a cursor position query. One more window alternates a cursor query
with an 18-row coloured redraw, and that redraw is timed to its cursor reply, not
to the display. Each simulated agent writes a two-row status update and two log
lines 30 times a second for 5 seconds. CPU is the main app process only, without
the writing programs, helper processes, WindowServer or GPU.

**Limits.** This is one Mac and five launches per app. A virtual machine and a remote
desktop app were running throughout. We rotated the launch order to spread their effect across the
apps. The agents are simulated, and separate windows were used because Alacritty has no split panes. Scrollback
was 5,000 lines, but this cmux release has no line limit, so it had a 5,000,000 byte
limit. Memory is the footprint of the main app process only.
[Raw results](../benchmarks/results/macos-multi-window-2026-12-25-update.json) ·
[First run](../benchmarks/results/macos-multi-window-2026-12-25.json) ·
[Rebuild the chart](../benchmarks/README.md#several-busy-windows)

## Glyph masks shared between text colours

A profile of the 16 visible agents above, taken with commit `d286e8a`, found about 30% of AkiTTY's background-queue
samples in drawing glyph masks. The cache kept one mask for every glyph and text
colour, because macOS smooths text differently by colour. A status line that
changes colour on every update therefore drew all its letters again each time.

macOS uses only a few smoothing strengths. In 4,292 colours we found four at 2x and
five at 1x. The rule is private, so AkiTTY does not assume one: it draws a small
probe for each new colour, in about 6 µs, and shares masks between colours whose
probes match. Across 13 fonts, 15 sizes, four scales and six glyphs, 4,017,312
comparisons between colours with matching probes found no different mask.

This is the cost of composing a frame with four changed rows on an Apple M3 Max, without
the GPU, window or snapshot work. Each value is the median of five 399-frame passes,
from the first of two test runs.

| Status line colour | Scale | Before | After |
| --- | ---: | ---: | ---: |
| Changes every frame | 1x | 195.8 µs | 23.6 µs |
| Changes every frame | 2x | 198.0 µs | 23.8 µs |
| Fixed | 1x | 18.1 µs | 17.7 µs |
| Fixed | 2x | 18.1 µs | 18.3 µs |

We also ran the 16 visible agents from the five-terminal test, alternating the two
versions over four launches each. These runs compare only AkiTTY with itself on
another day, so do not set them against the table above.

| Status line colour | App CPU before | App CPU after |
| --- | ---: | ---: |
| Changes on every update | 71.0% (69.3 to 74.2) | 56.6% (53.5 to 63.2) |
| Fixed | 52.5% (51.9 to 56.9) | 53.8% (53.0 to 55.7) |

Text with fixed colours gains nothing.

## Reading screen updates without a general JSON decoder

With masks shared, a profile of the same 16 agents with fixed colours found 18% of the
background-queue samples in `JSONDecoder`. It was reading the part of each screen
update that is not cells: about 1 KB of fields that are the same every time.

`SnapshotHead.swift` now reads those fields directly. If a reply holds anything it does
not expect, including a field it does not know, `JSONDecoder` reads that reply
as before. Tests compare the two on real replies that cover links, images, clipboard
requests, scrolling and program status, and on about 3,600 randomly damaged replies
per run. They also fail if the core starts sending a field the new reader does not know.

On an Apple M3 Max, reading one 954-byte update fell from 16.7 µs to 3.1 µs (best of 20
passes of 1,000 reads). For the whole app we alternated the two versions over four
launches each, with 16 visible agents. The "before" version already shares glyph masks.

| Status line colour | App CPU before | App CPU after |
| --- | ---: | ---: |
| Changes on every update | 55.6% (53.7 to 56.6) | 47.9% (47.1 to 54.7) |
| Fixed | 49.2% (46.3 to 53.5) | 46.2% (45.1 to 47.2) |

The ranges overlap slightly in both rows, so treat the medians as approximate. As
above, these runs compare AkiTTY only with itself.

## Panes that redraw together

Visible panes without focus refresh at most 30 times a second. Each used to count that
time from its own last refresh, so 16 windows woke the app at 16 different moments.
Each pane also had its own Metal command queue, and submitted its frames separately.

These panes now refresh on shared ticks, 1/30 second apart, and all panes use one
command queue. The first change after a pause is still drawn at once, and the focused
pane never waits for a tick. A later change in an unfocused pane can appear up to
17 ms later than before, or up to 17 ms sooner.

CPU time was too noisy to judge this: the same build ranged from 52% to 70% while other
apps ran. We counted CPU cycles, instructions and wakeups of the app process instead.
One binary with switches ran as three versions, in rotating order, for six launches each.
Values are medians, with the range in brackets.

| 16 visible agents, 5 seconds | Before | Shared queue | Shared queue and ticks |
| --- | ---: | ---: | ---: |
| CPU cycles, billions | 5.94 (5.73 to 6.15) | 5.71 (5.50 to 6.68) | 5.13 (5.06 to 5.32) |
| Instructions, billions | 5.31 (5.27 to 5.37) | 5.17 (5.09 to 5.28) | 5.01 (4.95 to 5.03) |
| Wakeups per second | 286 (239 to 302) | 257 (237 to 307) | 137 (127 to 143) |
| Memory footprint, MiB | 604 (592 to 613) | 509 (505 to 514) | 512 (509 to 519) |
| Slowest 5% of redraws, focused pane, from | 1.33 ms | 1.31 ms | 1.23 ms |

| 16 windows printing 16 MiB each | Before | Shared queue | Shared queue and ticks |
| --- | ---: | ---: | ---: |
| Total output, MiB/s | 90.4 (88.5 to 105.2) | 91.0 (87.2 to 95.1) | 90.1 (87.5 to 91.0) |
| CPU cycles, billions | 66.3 (55.6 to 67.7) | 64.7 (62.7 to 70.9) | 66.6 (64.1 to 68.5) |
| Slowest 5% of redraws, focused pane, from | 1.25 ms | 1.34 ms | 1.49 ms |

The shared queue saves memory, about 6 MiB per window. The shared ticks save most of the
CPU cycles and wakeups. Heavy output gains nothing, and the focused pane's slowest
redraws take about 0.2 ms longer there. These tests used the fixed-colour agents.

## PTY refill bridging and filter pass-through

Attribution came before any change. On Apple M3 Max, a single-thread C reader with
no processing drains `cat` through a raw macOS PTY at about 141 MiB/s, because the
kernel hands the master at most 1 KiB per read. The release model alone applied
the PTY benchmark's payloads at 372 (ASCII), 147 (ANSI) and 179 (Unicode) MiB/s.
The PTY path still delivered only 92–115 MiB/s. Two costs explained the gap:

1. The reader published a 64 KiB slot on every would-block, so each slot carried
   about 1 KiB. Four slots then made a 4 KiB backlog, and the reader, and with it
   the program, stalled behind every parse pass.
2. Any escape byte made the chrome and APC filters copy the whole chunk
   byte-by-byte into owned pass segments. That was 43% overhead over the engine
   for SGR-heavy output, which those filters pass through unchanged.

Changes:

1. Both filters accept a chunk as unchanged pass-through when it ends in ground state
   and every escape is followed, inside the chunk, by a byte that cannot start
   their sequences: OSC and a repeated ESC for chrome; APC, a repeated ESC and a
   whole or truncated `CSI 16 t` for graphics. The vectorized no-escape check
   still runs first. Exhaustive tests over short strings of state-driving bytes
   check that every accepted input comes back from `feed` unchanged, as one
   segment, in ground state, and mutation checks confirm that both tests catch a
   wrong condition.
2. A slot with at least 1 KiB that would block is treated as a saturated stream's
   refill gap. The reader re-reads up to 16 times, then polls for 1 ms while the
   parser still has published bytes, within 3 ms per slot. Under the ring lock,
   the parser writes a ring-owned idle pipe when it runs dry during a bridge.
   A short read, an idle parser, a quiet stream, a stop or a hangup publishes at
   once.

The refill-gap bridging approach was learned from reviewing Ghostty's macOS PTY
reader under `.internal/reference`. AkiTTY's implementation, names, structure and
tests are its own; no reference code was copied.

Results on a heavily loaded host (load average 15–25), rotated variant order,
median of all rounds ([raw measurements](../benchmarks/results/pty-bridge-2026-11-18.json)):

| PTY MiB/s | Base | Filters + re-reads | + bridge poll (shipped) |
| --- | ---: | ---: | ---: |
| ASCII | 114.8 | 171.5 / 135.9 | 148.8 / 174.3 |
| ANSI | 91.3 | 115.0 / 101.8 | 126.0 / 149.8 |
| Unicode | 107.6 | 132.3 / 111.8 | 153.6 / 149.6 |

The two figures per cell come from two separate rotated sets. The model probe
moved ANSI from 146.5 to 176.9 MiB/s, with ASCII and Unicode unchanged. User-initiated
QoS on the reader and worker threads showed no measurable gain on this host and
was not adopted; it should be measured again on an idle machine. These rates exclude snapshots and
rendering and make no Ghostty parity claim.

## Synchronized-output text runs

The fresh engine comparison after the PTY bridge showed synchronized-screen as the
largest remaining gap: 85.9 MiB/s against libghostty-vt's 887.8 (10.3x). AkiTTY
holds synchronized output in a bounded queue and replays it when mode 2026 ends,
so snapshots, the Web canvas and query replies never observe a half-drawn frame.
That queue stored one `Print` action per character, and the flush rebuilt ASCII
runs from them while dispatching every other character alone.

Reviewing Ghostty's handling under `.internal/reference` confirmed the cost is in
the queue, not in the mode itself: Ghostty applies synchronized output to the
terminal at once and only holds rendering. AkiTTY keeps its own queue semantics
and changes only how text is held:

1. A printable run that arrives during synchronized output is queued as one text
   entry, merged with a preceding text entry, and replayed through the same row
   writer as unsynchronized text. Non-ASCII text now takes that path too.
2. Each character is still charged the size of the scalar action it replaces, so
   the 2 MiB bound is reached on the same run as before. Where the overflow flush
   falls inside that run is not observable, because its characters print in order
   either way. A test sweeps runs ending just short of, on and past the bound,
   behind other queued actions and in multi-byte text, and mutation checks
   confirm it catches a wrong charge, a lost flush or a lost character.
3. The queue's entry storage is kept between ordinary frames and released after a
   frame larger than 1024 entries.

The text is owned by each entry rather than by a separate buffer on `Terminal`.
Adding one unused `String` field to `Terminal` alone slowed long-lines from 302 to
288 MiB/s with no sample overlap, a layout effect rather than a logic cost, so the
struct keeps its size.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/sync-text-runs-2026-11-18.json)):

| Synchronized screen, engine MiB/s | AkiTTY | libghostty-vt 1.0.1 |
| --- | ---: | ---: |
| Before, rotated against the change (5 passes) | 83.0 | |
| After, same set | 264.2 | |
| After, rotated against libghostty-vt (3 passes) | 268.2 | 897.7 |

The Ghostty / AkiTTY ratio moves from 10.3x to 3.35x.

The other five workloads were unchanged within noise on a host at load average
35–65; their fastest samples matched within 3%. Final viewport, cursor and screen
state agree with libghostty-vt. The remaining synchronized-screen cost is mostly
the parser and row writer that every workload shares, plus about a fifth in
allocation for queued runs and CSI parameters. These rates exclude snapshots and
rendering and make no Ghostty parity claim.

## Heap-free row stores and word-at-a-time ASCII scanning

After the synchronized-output change, plain ASCII remained 3.2x behind libghostty-vt.
A profile of the ASCII workload put about 37% of the time in the row writer, 22% in
the parser's text scan, 12% in blanking recycled rows and 14% in scrolling.

Reviewing Ghostty's batched print path under `.internal/reference` showed two ideas
that fit AkiTTY's own structures: a row known to be blank needs no inspection of its
old cells, and a store of a cell that owns nothing needs no per-cell branch. AkiTTY's
cell is 16 bytes with an optional shared side record, so every assignment ran its
destructor check. The changes are:

1. Each row already certifies, for history accounting, whether any cell may own a
   side record. When it does not, ASCII run writes and recycled-row blanking store
   cells without running a destructor (`Cell::store_heap_free`). This is safe code:
   a wrong certificate would leak a record, never corrupt memory, and debug builds
   assert the precondition on every store.
2. Columns past the row's blank certificate hold single-column blanks, so an ASCII
   run written there skips the old-cell width scan.
3. A scroll whose region ends at the bottom row appends the new blank row instead
   of taking `VecDeque::insert`'s general move path.
4. The parser skips whole eight-byte words of printable ASCII where a text run
   opens and after each multi-byte scalar, with an exact SWAR test. Other bytes
   keep the original one-test-per-byte loop. Testing words at every ASCII byte
   kept costing mixed Unicode text 2–5% even when no word matched, so words are
   only tried at those two points.

Tests check the word test against the byte test for every byte value in every lane
and across lane boundaries, compare runs over link, combining-mark and RGB-blank
rows with the scalar path, write over either half of a wide glyph behind a stale
blank certificate, and move rows for every scroll region against a reference
model. Mutation checks confirm each of those tests catches its targeted defect.

Engine results, rotated order, history 0, 7 passes against the previous commit and
3 against libghostty-vt 1.0.1 ([raw record](../benchmarks/results/ascii-heap-free-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 408.8 | 573.0 | 1.40x | 1298.3 | 3.18x → 2.27x |
| ANSI | 208.0 | 217.6 | 1.05x | 267.0 | 1.30x → 1.25x |
| Unicode | 126.5 | 125.9 | 1.00x | 194.6 | 1.56x |
| Long lines | 308.8 | 345.2 | 1.12x | 485.9 | 1.62x → 1.42x |
| Alternate screen | | 74.1 | | 168.2 | 2.27x |
| Synchronized screen | | 297.5 | | 903.4 | 3.35x → 3.04x |

Final viewport, cursor and screen state agree with libghostty-vt on every workload.
These rates exclude snapshots and rendering and make no Ghostty parity claim.

## Erasing rows that are already blank

The alternate-screen workload enters the alternate screen, erases it with ED 2,
writes two rows and leaves, so nearly every row it erases is already blank. A
profile put most of its time in `Screen::clear`, the per-row `erase` calls and the
cell fills they ran.

Ghostty's `clearRows` under `.internal/reference` resets only a row's metadata when
the row is already blank and keeps its dirty state. AkiTTY's rows carry a blank
certificate (the generation at which they were last fully blanked, and the colour),
so the same idea applies to its own structures:

1. A full-row erase of a row certified blank in the current background, with no
   wrap state, leaves the row untouched, generation included. The host compares
   row identity and generation to decide what a snapshot resends, so such rows are
   no longer resent either.
2. ED erases whole rows in one pass over the screen instead of one call per row.
3. Clearing the alternate screen on entry skips the cell reset for rows that are
   already blank, sets the blank charge once, and rebuilds tab stops only when
   they differ from the defaults.
4. Blank fills on heap-free rows use the destructor-free store from the ASCII path.

Tests check that repeated erases keep the generation of rows they erase whole,
that rows with content or wrap state still change, that a coloured partial erase
is not hidden by a later full erase, and that tab stops changed on the alternate
screen are reset on its next entry. Mutation checks confirm each one is caught.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/blank-erase-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Alternate screen | 73.8 | 131.7 | 1.78x | 169.1 | 2.27x → 1.29x |

The other five workloads were unchanged within noise. Final viewport, cursor and
screen state agree with libghostty-vt. These rates exclude snapshots and rendering
and make no Ghostty parity claim.

## Reused synchronized-queue storage and a CSI body fast path

Synchronized output still spent about a fifth of its time in the allocator: each
queued text run owned a `String`, and each deferred CSI took the parser's parameter
vectors, so the parser had to allocate new ones. CSI-heavy workloads also paid for
the byte state machine on every parameter digit.

1. The synchronized queue is boxed, so `Terminal` does not grow, and holds one
   shared text buffer that queued runs index into. A deferred CSI is copied into a
   recycled record with `clone_from` instead of being taken from the parser, and
   up to 64 records are kept for reuse. Mode 2026 set and reset with a single
   parameter are applied without taking the parser's storage. Every queued item
   is charged exactly as before.
2. When `ESC [` arrives whole in a chunk, the parser collects the CSI body in a
   tight loop: a leading prefix, digits, `;` and the final byte, with the current
   parameter's digits kept in a local. It applies exactly the byte machine's
   transitions for those bytes. Any other byte, the parameter limit or the end of
   the chunk stops it with the parser state the byte machine would have, and the
   byte machine continues from there.

Feeding one byte per call never sees an introducer whole, so it always takes the
byte machine. A differential test feeds 20,000 random CSI-heavy streams whole, one
byte at a time and split at a moving point, and compares actions and live parser
state, including at and past the parameter limit. Mutation checks confirm it
catches wrong digit arithmetic, a lost parameter, a missing parameter on a leading
`;` and an incomplete reset after the final byte.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/csi-fast-path-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ANSI | 217.6 | 286.9 | 1.32x | 271.9 | 1.24x → 0.95x |
| Synchronized screen | 297.4 | 456.3 | 1.53x | 903.5 | 3.01x → 1.93x |
| Alternate screen | 133.2 | 164.0 | 1.23x | 177.5 | 1.29x → 1.07x |

The queue change alone moved synchronized screen from 304 to 374 MiB/s. ASCII,
Unicode and long lines were unchanged. Final viewport, cursor and screen state
agree with libghostty-vt. These rates exclude snapshots and rendering and make no
Ghostty parity claim.

## Fewer passes per written line

Synthetic engine workloads split the remaining ASCII cost: rewriting one row with
carriage returns cost 1.19 ns per byte, and each line feed that scrolls about
17 ns. The row writer passed over each character three times: re-checking that
bytes the parser had already validated were printable, scanning the old cells'
widths with an early exit per cell, then storing.

1. A text run holds printable ASCII and whole multi-byte scalars only, so its ASCII
   prefix is found eight bytes at a time from the high bits.
2. The old-cell width check tests groups of eight cells without a per-cell branch.
3. A scroll of the whole screen that recycles its top row rotates the row deque and
   blanks the row where it lands. The deque is first trimmed to its length, so a
   rotation moves its head instead of copying a row; other scrolls blank the removed
   row in place rather than passing its cells through the spare slot.
4. A C0 control in text, other than the cancels and ESC, is emitted directly by the
   parser and applied directly outside synchronized output.

Rewriting a row now costs 0.81 ns per byte. Tests compare both prefix helpers with
their one-at-a-time forms at every stopping position, every C0 byte through the
fast path with the byte machine after text, a partial UTF-8 lead and inside
sequences, and the existing scroll-region and scalar-path tests cover the row
rotation. Mutation checks confirm each is caught.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/write-passes-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 579.2 | 758.5 | 1.31x | 1273.7 | 2.21x → 1.70x |
| ANSI | 285.1 | 327.6 | 1.15x | 272.5 | 0.95x → 0.82x |
| Unicode | 127.7 | 130.2 | 1.02x | 194.0 | 1.57x → 1.48x |
| Long lines | 343.8 | 377.1 | 1.10x | 494.4 | 1.44x → 1.32x |
| Alternate screen | 166.5 | 166.6 | 1.00x | 174.2 | 1.07x → 1.02x |
| Synchronized screen | 463.5 | 561.7 | 1.21x | 903.3 | 1.93x → 1.57x |

A vectorizable fill of recycled rows through a word image of the blank cell was
also measured. It showed no gain and was not adopted, since it needed `unsafe`.
Final viewport, cursor and screen state agree with libghostty-vt. These rates
exclude snapshots and rendering and make no Ghostty parity claim.

## Runs of characters that never join each other

Only printable ASCII skipped the grapheme pair decision in a text run; CJK, kana,
Hangul syllables and accented Latin each paid a property lookup and a pair decision.
Per-class synthetic lines put the remaining Unicode gap in those ordinary scripts
rather than in emoji sequences: a CJK line cost 190 ns against libghostty-vt's 98,
while a ZWJ sequence line cost 337 ns against 283.

A character is now simple when it is printable ASCII, in U+00A0..U+02FF other than
the two pictographs and the soft hyphen, or in the kana, CJK unified ideograph or
Hangul syllable blocks. Their classes are plain or a Hangul syllable, and no pair of
those classes joins, so a simple character after a simple character needs neither a
lookup nor a decision and takes its width from the range. Any other character, or
a simple character next to one, takes the existing path. A test walks every scalar
value and checks each simple character's width and class against the tables and
every class pair against the pair rules. Mutation checks confirm each range and the
run condition are caught, except edits that the range ordering makes unreachable.

| Synthetic line | Before ns | After ns | libghostty-vt ns |
| --- | ---: | ---: | ---: |
| CJK and ASCII | 189.6 | 150.3 | 98.4 |
| Hangul and ASCII | 173.5 | 137.5 | 87.8 |
| é and ASCII | 148.3 | 102.3 | 50.5 |
| Mixed Unicode workload line | 491.9 | 478.5 | 331.1 |

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/simple-runs-2026-11-18.json)):

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| ASCII | 733.2 | 747.7 | 1.02x |
| ANSI | 329.6 | 326.7 | 0.99x |
| Unicode | 131.8 | 136.8 | 1.04x |
| Long lines | 375.0 | 380.9 | 1.02x |
| Alternate screen | 166.9 | 166.1 | 1.00x |
| Synchronized screen | 564.3 | 563.7 | 1.00x |

The mixed Unicode workload is dominated by emoji, ZWJ and flag sequences, which
still take the pair path, so its gain is smaller than the per-script lines.

## Packed stores for wide runs and scalar cluster continuation

Two costs remained on Unicode lines after simple runs skipped the pair decision.

1. The general run writer built each cell through the template, cloning its side
   record, and built a wide cell's trailing half with `spacer()`. Without a side
   record the cells now come from three precomputed packed words, and over a row
   whose cells own no heap they are stored without a destructor, as ASCII runs are.
2. After a character joined the cluster before it, the rest of the text went back
   through the run writer, which set up a run only to stop again at the next
   modifier, joiner or regional indicator. Characters up to the next simple one now
   go straight to `print`, the scalar reference the run writer is tested against.

A test checks that the packed words build exactly the template's cells and spacer for
several presentations, and mutation checks confirm each word, the heap-free choice
and both store paths are caught.

| Synthetic line | Before ns | After ns | libghostty-vt ns |
| --- | ---: | ---: | ---: |
| CJK and ASCII | 152.3 | 147.3 | 98.4 |
| Hangul and ASCII | 139.2 | 125.9 | 87.8 |
| ZWJ sequences | 352.9 | 325.3 | 282.7 |
| Mixed Unicode workload line | 479.7 | 447.5 | 331.1 |

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/wide-runs-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 738.4 | 733.3 | 0.99x | 1280.4 | 1.75x |
| ANSI | 320.2 | 321.7 | 1.00x | 263.6 | 0.83x |
| Unicode | 132.7 | 142.8 | 1.08x | 190.2 | 1.48x → 1.33x |
| Long lines | 374.4 | 374.5 | 1.00x | 480.7 | 1.30x |
| Alternate screen | 161.0 | 165.9 | 1.03x | 169.5 | 1.02x |
| Synchronized screen | 546.3 | 550.9 | 1.01x | 897.0 | 1.63x |

The remaining cluster cost is the per-cluster side-record allocation and the exact
cluster cache comparison; libghostty-vt keeps grapheme data in page-owned storage.

## Single-store cell images for blank fills and ASCII runs

Removing parts of the line path one at a time, in throwaway builds, showed where
ASCII lines still lost to libghostty-vt. Its pure line feed was already slower than
AkiTTY's (21.7 against 17 ns), but refilling each recycled row with blanks cost
about 0.3 ns per written byte, and every cell store was two separate field stores.
libghostty-vt clears a row with a zero fill; AkiTTY's blank is not all zero bytes,
since it holds a space and a packed presentation.

1. A heap-free blank fill writes one 16-byte image of the blank per cell, which the
   compiler unrolls. `Row::fill_blank` and recycled-row refills share it.
2. A heap-free ASCII run writes one 16-byte image per cell, built from a base image
   and the character field's unit. Both come from reference cells, so no field layout
   is assumed, and the compiler widens the bytes in vector registers.

Both are `unsafe` writes guarded by the existing heap certificate: the source cell
has no side record (asserted), and no target owns one (debug-asserted; `has_heap`
certifies it). They apply on 64-bit targets, where a cell without a side record is
sixteen bytes with no padding (a compile-time assertion checks the size); the
WebAssembly build keeps the element-wise stores. Tests compare every fill length and every ASCII byte with the safe
element-wise stores for several presentations, and mutation checks confirm each
image term is caught. A 32-byte two-cell image was also measured and gave no
further gain.

| Synthetic ns per byte | Before | After | libghostty-vt |
| --- | ---: | ---: | ---: |
| One column rewritten (`x` wrap) | 1.128 | 0.876 | 0.483 |
| 54-byte lines with scrolling | 1.305 | 1.020 | 0.709 |

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/cell-images-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 744.3 | 931.6 | 1.25x | 1322.3 | 1.75x → 1.39x |
| ANSI | 326.7 | 326.7 | 1.00x | 272.8 | 0.84x |
| Unicode | 145.7 | 144.6 | 0.99x | 192.6 | 1.33x |
| Long lines | 382.5 | 408.9 | 1.07x | 500.3 | 1.30x → 1.21x |
| Alternate screen | 170.5 | 172.9 | 1.01x | 174.1 | 1.02x |
| Synchronized screen | 566.6 | 567.0 | 1.00x | 894.1 | 1.56x |

## Lighter synchronized-queue entries

The benchmark frame (`?2026h`, a cursor move, two rows of text with colour changes,
`?2026l`) cost 296 ns synchronized and 185 ns without the mode, against 189 and 140
ns for libghostty-vt. An empty mode pair costs about the same in both engines, so the
remaining difference is the queue: AkiTTY holds the frame's actions, replies included,
until the frame ends, where libghostty-vt applies them and holds only rendering.
That semantics is kept. Three costs in it were cut:

1. C0 controls were queued as full actions through the general dispatcher; they are
   now one-byte entries, charged the same, and replayed through the control handler
   after clearing the grapheme target as `apply` does.
2. Queued text counted its characters byte by byte for its charge; it now uses the
   standard library's word-at-a-time count.
3. A recycled CSI record whose parameter count differed from the sequence dropped or
   allocated parameter vectors; a bounded pool of 256 now supplies and keeps them.

The synchronized-output equivalence test now feeds controls followed by combining
marks and CSIs with changing parameter counts, and mutation checks confirm the
charge, the grapheme reset, the character count and the control routing are caught.

| Engine MiB/s ([raw record](../benchmarks/results/sync-entries-2026-11-18.json)) | Before | After | Change |
| --- | ---: | ---: | ---: |
| Synchronized screen | 561.0 | 578.7 | 1.03x |
| ASCII | 921.4 | 919.0 | 1.00x |
| Unicode | 141.4 | 141.8 | 1.00x |
| Long lines | 405.4 | 403.8 | 1.00x |

## Returning long ASCII stretches to the packed path

The long-lines workload wraps text that holds one wide glyph every 74 bytes. Once a
run reached that glyph, the general cell writer took it and then every ASCII byte
after it, one character at a time, until the run ended, so the packed ASCII path
handled only the very first stretch of each run. After writing a non-ASCII
character the cell writer now returns when the next 16 bytes are ASCII (one 128-bit
test of their high bits); the caller's next run starts on the packed path. Plain
ASCII never joins a non-ASCII character before it, so the handoff changes no
grapheme decision. Shorter stretches stay, as switching would cost more than it
saves. Placing the test after a non-ASCII write, instead of before each ASCII
character, kept the per-script lines within noise of their previous cost.

A test pins where the handoff happens and compares the resulting screens with the
scalar path; mutation checks confirm the condition, the mask and the window length
are caught. Enabling the test after ASCII characters as well is equivalent in
practice: a cell-path ASCII character followed by 16 ASCII bytes can only arise
after a non-ASCII character that already handed off.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/ascii-handoff-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Long lines | 406.4 | 737.3 | 1.81x | 498.3 | 1.21x → 0.67x |
| ASCII | 920.6 | 944.1 | 1.03x | 1343.3 | 1.42x |
| ANSI | 326.9 | 325.5 | 1.00x | 277.6 | 0.83x |
| Unicode | 142.7 | 143.5 | 1.01x | 198.4 | 1.35x |
| Alternate screen | 174.0 | 173.0 | 0.99x | 174.6 | 1.01x |
| Synchronized screen | 593.0 | 607.3 | 1.02x | 906.2 | 1.49x |

## Controls that own nothing

A C0 control from the parser's text fast path reached the terminal as
`Input::Action(Action::Control(_))`. `Action` has variants that own vectors, so
every line feed and carriage return ran `Action`'s drop glue, an out-of-line call
that was 6% of an ASCII profile. The fast path now emits `Input::Control(u8)`, which
owns nothing; the byte machine's controls are unchanged and both reach the same
handler. The control fast-path equivalence test maps the new input to the action it
stands for and still compares every C0 byte with the byte machine.

Two experiments in the same pass were measured and dropped: four-lane NEON stores of
sixteen ASCII cells (taken, but no gain, so stores are not the bound) and releasing
side records before a pattern refill of heap rows (no Unicode gain, 12% ASCII loss
from the refill no longer inlining). A probe timed the parser alone at 0.17 ns per
ASCII byte.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/owned-controls-2026-11-18.json)):

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| ASCII | 934.8 | 962.6 | 1.03x |
| Unicode | 146.2 | 146.1 | 1.00x |
| Synchronized screen | 603.9 | 604.4 | 1.00x |

## Grapheme pair decisions from a table

Every non-simple pair in a run went through an out-of-line chain of rule checks. The
rules depend only on the two class nibbles, apart from the regional-indicator
look-behind, so they are now a `const fn` evaluated once at compile time into a
16-by-16 table (unknown classes included). A pair is decided with one lookup;
only a regional indicator after a regional indicator still counts the run before it.
The rules keep a single source, and the existing segmentation tests, which compare
against exact segmentation, cover them. Mutation checks confirm the table index
order, the regional look-behind, the unknown verdict and the rule results are caught.
Marking the lookup `#[inline]` copied it into the ASCII run writer and cost 4% on
ASCII and the alternate screen, so it is left to the compiler; ASCII, ANSI and the
synchronized screen remain within 2% of their earlier rates.

One other experiment was dropped: letting a short ASCII stretch before non-ASCII
text stay in the cell writer cost 1-4% on ASCII, long lines and the alternate screen
without a Unicode gain.

| Synthetic line | Before ns | After ns |
| --- | ---: | ---: |
| CJK and ASCII | 130.3 | 132.5 |
| Hangul and ASCII | 121.4 | 125.1 |
| é and ASCII | 105.6 | 106.4 |
| Emoji and ASCII | 125.0 | 113.3 |
| ZWJ sequences | 312.3 | 297.8 |
| Flags | 297.0 | 281.0 |
| Mixed Unicode workload line | 451.6 | 424.8 |

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/pair-table-2026-11-18.json)):

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| Unicode | 145.4 | 151.2 | 1.04x |
| ASCII | 978.8 | 961.6 | 0.98x |
| ANSI | 329.3 | 321.4 | 0.98x |
| Long lines | 736.5 | 784.3 | 1.06x |
| Alternate screen | 172.5 | 173.6 | 1.01x |
| Synchronized screen | 610.6 | 599.4 | 0.98x |

## Synchronized frames that close within one chunk

A host reads the terminal only between `feed` calls, and a queued frame replays with
synchronized output already off, in order, emitting every held event in that order.
A frame whose `?2026h` and exact `?2026l` both arrive in one chunk therefore gives
the same state and the same events when its actions are applied as they arrive, so
such a `?2026h` no longer starts a queue. Frames that span chunks, eight-bit or
parameter-list ends, and timeouts keep the queue exactly as before.

Whether an end lies ahead is decided without parser positions: every literal
`ESC [ ? 2026 l` in a chunk is dispatched as an exact end, because ESC begins a new
sequence from every parser state (strings included), so the ends ahead are the
chunk's literal ends less the exact ends dispatched so far. An end the count cannot
see (eight-bit, or begun in the previous chunk) only lowers the estimate and makes
the frame queue. The chunk is counted once, on its first `?2026h`, by a word-at-a-time
search for `?`, which is rarer than ESC in escape-dense output; a queue with nothing
in it now returns from its flush at once.

A differential test feeds frames whole and one byte at a time (which always queues)
and compares events and the whole state after every part: replies and mode reports
inside frames, ends inside OSC and DCS strings, eight-bit and subparameter ends,
parameter lists, re-arming, combining marks across the frame edges, frames past the
memory bound, unclosed frames and splits inside a UTF-8 sequence. The end count is
compared with a window search over pseudo-random fragment mixes. Mutation checks
confirm the count, its start, both checked neighbours, the byte search and the
dispatched-end test are caught; dropping the "nothing queued" check, counting
subparameter ends as dispatched, and resuming the search inside a match are
equivalent and were left out or noted.

| Frame (ns) | Before | After | libghostty-vt |
| --- | ---: | ---: | ---: |
| Benchmark frame, synchronized | 275.9 | 220.6 | 186.0 |
| Same frame without mode 2026 | 174.7 | 178.5 | 124.5 |
| Sixteen empty mode pairs | 450.1 | 509.8 | 423.5 |

The empty-pair line is a worst case for the `?` search (a chunk of nothing but mode
pairs) and is about 12% slower; ordinary frames gain.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/closed-frames-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Synchronized screen | 603.6 | 744.9 | 1.23x | 906.7 | 1.21x |
| ASCII | 972.2 | 966.5 | 0.99x | 1335.2 | 1.38x |
| ANSI | 322.1 | 329.2 | 1.02x | 277.5 | 0.84x |
| Unicode | 153.9 | 148.7 | 0.97x | 196.2 | 1.3x |
| Long lines | 781.4 | 772.8 | 0.99x | 500.4 | 0.64x |
| Alternate screen | 172.3 | 173.3 | 1.01x | 176.0 | 1.0x |

## ASCII runs flagged by the parser

The parser finds the end of every text run, and knows on the way whether it took a
multi-byte scalar; the run writer then scanned the same bytes again for their ASCII
prefix. `Input::Text` now carries that flag, and an all-ASCII run, or any suffix of
it left after a row end, skips the second scan. Queue replay passes no promise. The
parser tests assert the flag equals `str::is_ascii` for every run they produce, the
run writer debug-asserts the promise, and mutation checks confirm a flag that is
never cleared, an ignored flag and a writer that trusts every run are caught.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/ascii-flag-2026-11-18.json)):

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| ASCII | 965.6 | 1040.1 | 1.08x |
| Synchronized screen | 745.7 | 762.0 | 1.02x |
| ANSI | 327.1 | 341.7 | 1.04x |
| Unicode | 150.7 | 147.8 | 0.98x |
| Long lines | 782.6 | 783.9 | 1.00x |
| Alternate screen | 175.0 | 174.3 | 1.00x |

## Exact printable prefixes where a run opens

Where a text run opens, the parser skipped whole eight-byte words of printable ASCII
and left the bytes before the first control or escape to its byte loop, up to seven
per line. The word test's mask already marks that byte: a borrow starts only at a
byte below 0x20 or at a 0x7f and only reaches the bytes above it, so the lowest
flagged byte is exactly the first one that is not printable ASCII. The scan where a
run opens now returns that exact length. The scan after a multi-byte scalar keeps
whole words: there the ASCII stretches are short, and the exact form measured about
3% slower on the Unicode and ANSI workloads.

The word test now asserts that the lowest flagged byte equals the first
non-printable byte for every byte value in every lane, boundary pairs and random
words, and a new test checks the prefix length for every edge byte at every
position. Mutation checks confirm the wrong end of the mask, an off-by-one, a wrong
space bound and a dropped 0x7f test are caught.

A per-line split against libghostty-vt shows where ASCII time remains: about 9 ns of
fixed cost per text run and carriage return (two-character lines: 19.6 against
10.5 ns), and 0.37 against 0.26 ns per character. Checking the overwritten cells'
widths while storing, instead of in a vector pass before, measured slower and was
not kept.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/exact-prefix-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 1020.4 | 1078.1 | 1.06x | 1286.5 | 1.19x |
| ANSI | 341.4 | 336.2 | 0.98x | 264.6 | 0.78x |
| Unicode | 148.4 | 148.9 | 1.00x | 195.1 | 1.3x |
| Long lines | 749.8 | 782.4 | 1.04x | 501.2 | 0.64x |
| Synchronized screen | 743.9 | 754.3 | 1.01x | 878.0 | 1.19x |
| Alternate screen | 173.1 | 178.4 | 1.03x | 173.8 | 0.98x |

## The current presentation without a lookup

Every text run asked the style cache for its presentation, comparing the current
style and hyperlink with each retained slot. Short runs paid that in full: on
two-character lines it was about 18% of the samples. The terminal now remembers which
slot holds the current presentation and forgets it at each site that changes the
style or the hyperlink: SGR, cursor restore, the OSC 8 handler, soft reset and full
reset. The style field became crate-private so no other code can change it without
passing one of them. Remembering the slot, not a copy of the template, keeps a style
change from costing an extra reference count on a side record.

In debug builds every remembered answer is compared with a freshly built template.
Mutation checks remove each of the five forgetting sites in turn and point at the
wrong slot; all are caught, the soft-reset site by a new test that prints, changes
the style without an SGR, and prints again.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/current-template-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 1069.2 | 1094.1 | 1.02x | 1282.8 | 1.17x |
| ANSI | 330.0 | 328.0 | 0.99x | 266.5 | 0.82x |
| Unicode | 145.9 | 149.1 | 1.02x | 192.6 | 1.31x |
| Long lines | 775.5 | 781.9 | 1.01x | 490.2 | 0.63x |
| Synchronized screen | 742.2 | 735.1 | 0.99x | 898.7 | 1.22x |
| Alternate screen | 175.5 | 172.9 | 0.98x | 170.0 | 0.99x |

## Single-column certificates for rewritten rows

An ASCII run over cells that are not certified blank first checks that none of them
is a wide glyph or its spacer, because writing over half of one needs repair. Rows
that a program redraws in place, as the synchronized-output frame does, paid that
check on every frame. A row now also records the column before which every cell is
single-column, valid while the row's generation is unchanged: the same invariant the
blank certificate relies on, since every cell mutation advances the generation.
Only single-column ASCII stores over older cells extend it, so a redrawn row earns it
on its first rewrite and later rewrites skip the check up to it. Stores over blanks
leave it alone, which keeps the common blank-row path as it was; keeping that path
untouched was worth about 3% on the ASCII and long-line workloads in earlier drafts.
Resize, the one mutation that does not advance the generation, empties it.

The same work found that the scalar print path recorded a full-row write for every
character it placed without wide repair, which discarded the blank certificate of
each wrapped row and sent the rest of the row through the overwrite checks. It now
records the columns it actually changes.

In debug builds every use of the certificate is checked against a full scan. A new
differential test rewrites rows in place and then edits them with wide glyphs inside
and past the certified columns, marks, inserts, deletes, erases and resizes between
widths, comparing with the scalar path after every chunk. Mutation checks confirm an
extension over a gap, an ignored generation, a too-short print record, a wrong count
and a certificate extended by blank stores are caught. Three are equivalent: leaving
a stale bound after a reblank (the cells are blank and the next write ends it), a
looser clamp (the certificate never passes the blank bound) and not emptying it on
resize (resize only truncates, pads with single-column cells or rebuilds rows fresh).

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/single-column-rows-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Synchronized screen | 746.5 | 798.8 | 1.07x | 919.2 | 1.15x |
| ASCII | 1114.7 | 1132.1 | 1.02x | 1296.6 | 1.15x |
| ANSI | 335.1 | 331.9 | 0.99x | 271.6 | 0.83x |
| Unicode | 151.5 | 151.6 | 1.00x | 191.8 | 1.3x |
| Long lines | 795.6 | 915.9 | 1.15x | 497.7 | 0.56x |
| Alternate screen | 175.0 | 173.3 | 0.99x | 177.2 | 1.02x |

## Reused side records

Every joined cluster (a marked letter, an emoji family, a flag) allocates one side
record, and blanking its row frees it again, so output that scrolls such text paid
an allocation and a free per cluster per line. A probe that made small allocations
nearly free measured about 7% on the Unicode workload. Each screen now keeps up to 16
empty records: blanking a row moves the records only its cells own into the pool,
emptied on the way in so a pooled record holds no marks and no hyperlink, and a cell
that needs a record takes one from the pool before allocating. Records shared with a
style template are only released, after a plain reference-count load rules them out.
Once the loop has taken every record, the row is refilled with the pattern fill that
needs no destructor checks.

A unit test checks that shared records stay with their owner, that a pooled record
releases its link and comes back empty, and that the pool stays bounded; a terminal
test scrolls marked, linked and wide clusters away and checks that the clusters
written next hold exactly their own text, no link, the same cells as a fresh
terminal and an exact history charge. Mutation checks confirm that a record kept
with its contents, a record kept with only its marks cleared, an unbounded pool, a
missing hand-off before the fill and a pool that is never drawn from are caught;
dropping the reference-count pre-check is equivalent because the uniqueness check
still guards it.

The ANSI workload, whose colored cells share their template's record, measured about
2-3% slower from the extra pass; it remains faster than libghostty-vt.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/record-pool-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 145.9 | 156.8 | 1.07x | 191.7 | 1.24x |
| ANSI | 320.7 | 311.3 | 0.97x | 263.1 | 0.84x |
| ASCII | 1087.5 | 1096.6 | 1.01x | 1211.1 | 1.13x |
| Long lines | 881.4 | 898.6 | 1.02x | 464.2 | 0.52x |
| Synchronized screen | 789.2 | 793.8 | 1.01x | 900.1 | 1.13x |
| Alternate screen | 167.4 | 172.7 | 1.03x | 171.8 | 1.0x |

## A cluster's text kept between its characters

Each character that joins a cluster rebuilt the candidate text from the cell (lead,
every mark so far, then the new character) before looking it up, so a family emoji
rebuilt its text three times. The terminal now keeps the text of the cell it last
joined into, with that cell's position, row id and row generation. The next join
reuses it only while all three still match: every cell write advances the generation
and a recycled row gets a new id. Resize is the exception, because reflow gives a
rebuilt row its logical line's id while restarting the generation, so resize forgets
the text. In debug builds every reuse is compared with a rebuilt text, and mutation
checks confirm that a key without the generation, a key without the row id and a
resize that keeps the text are caught.

Two neighbouring ideas measured flat and were not kept: starting the cluster cache
search at the slot after the last hit, and a dedicated loop for runs of simple
non-ASCII characters (Unicode flat, ASCII and long lines 5% slower). A per-character
split shows where simple non-ASCII text stands: an accented letter costs about 5.7
against 1.1 ns in libghostty-vt, and CJK, Hangul and emoji about 2.7 times as much.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/kept-cluster-text-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 160.0 | 166.1 | 1.04x | 197.7 | 1.21x |
| ASCII | 1091.1 | 1116.8 | 1.02x | 1340.4 | 1.19x |
| ANSI | 320.3 | 314.9 | 0.98x | 270.0 | 0.84x |
| Long lines | 864.9 | 906.0 | 1.05x | 498.9 | 0.56x |
| Synchronized screen | 796.6 | 801.2 | 1.01x | 894.0 | 1.1x |
| Alternate screen | 175.4 | 176.1 | 1.00x | 174.2 | 0.98x |

## ASCII cells built in vector registers

A probe that parsed text and discarded it put the parser at 0.05 ns per ASCII
character; the cell writer took the remaining 0.35 ns. Its loop widened bytes in
vector registers and then moved each one back to a general register for an
eight-byte pair store. On aarch64 the writer now builds whole cells in vector
registers, sixteen characters at a time: each group of four characters is zipped
with the packed word and then with zero, giving four sixteen-byte cells. It runs only
when the cell images computed from two reference cells confirm that layout, and the
scalar loop takes the tail and every other target. The per-character slope fell from
0.395 to 0.345 ns. The existing store test compares exact images for 0 to 128
characters in two presentations, and mutation checks confirm swapped zips, a wrong
half, a wrong address, a wrong count and a wrong widening are caught.

The ASCII workload measured flat (0.99x over seven passes): its 54-character lines
get three groups and a six-character tail.

Engine results, rotated order, history 0 ([raw record](../benchmarks/results/vector-cells-2026-11-18.json));
this run was noisy, so the record also holds a seven-pass ASCII rerun:

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 1104.7 | 1046.7 | 0.95x | 1306.0 | 1.2x |
| Synchronized screen | 802.9 | 824.8 | 1.03x | 884.6 | 1.08x |
| Long lines | 885.0 | 901.5 | 1.02x | 464.1 | 0.51x |
| ANSI | 311.3 | 308.7 | 0.99x | 262.9 | 0.84x |
| Unicode | 158.1 | 162.0 | 1.02x | 189.1 | 1.18x |
| Alternate screen | 171.1 | 167.5 | 0.98x | 161.3 | 0.98x |

## Rows a line feed leaves for the next write

When a line feed scrolls the whole screen, the top row rotates to the bottom and is
refilled with blanks, and in ordinary output the next text overwrites those blanks
straight away. A probe that skipped the refill (wrong output, measurement only) put
the cost at 27% of ASCII throughput. A line-feed control now records the refill as
pending instead (`PendingBlank`: the row's id, how many cells hold stale text, the
background) when neither the old cells nor the blank own a side record. The row's
metadata is already that of the blank row. An ASCII store into the row refills only
the cells it did not write; every other access completes the refill first: CSI and
escape handling, the per-character and scalar print paths, deferred actions replayed
from a synchronized frame, any scroll, and the end of each `feed` and `expire_sync`,
so hosts never see a pending row. Wraps and other scrolls still refill at once,
since a cell write follows them directly. A one-flag test keeps the checks off the
other paths.

A new test feeds 56 follow-up sequences after a full-screen line feed (erases,
insertions, scrolls, scroll regions, the alternate screen, wide and combining text,
hyperlinks, insert mode, character sets, repeats, synchronized frames applied by
their end and by their timeout) at three widths, with and without history and
grapheme clustering. It compares state and events with a terminal that refills at
once. Mutation checks confirm that each completion point, the flag, both refill
ranges and both record conditions are needed. The control-byte check, the in-loop
scroll check and the resize check proved redundant and became debug assertions.

Rejected on the way: finding run ends with the standard UTF-8 validator (no
per-character gain; long lines 0.88x), a four-cell vector blank fill (0.99x
everywhere), and wrapping inside the run writer so wrapped rows also defer (ASCII
only 1.04x; Unicode and synchronized output 0.95x).

Engine results, rotated order, seven passes, history 0
([raw record](../benchmarks/results/pending-blank-rows-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 1097.2 | 1255.6 | 1.14x | 1306.6 | 1.05x |
| Synchronized screen | 837.9 | 848.6 | 1.01x | 897.9 | 1.07x |
| Long lines | 932.5 | 896.6 | 0.96x | 496.5 | 0.55x |
| ANSI | 320.4 | 317.2 | 0.99x | 275.9 | 0.88x |
| Unicode | 165.6 | 163.0 | 0.98x | 197.7 | 1.19x |
| Alternate screen | 174.3 | 172.4 | 0.99x | 174.7 | 1.04x |

Long lines lost 4%: they wrap without line feeds, so they pay only for the checks.
They remain about 1.8 times Ghostty's throughput.

## Pending rows taken by the per-character writer

The previous step left a scrolled-in row's refill to the ASCII store only; a line
that starts with other text completed the refill and then overwrote it. A profile of
CJK-only lines put two thirds of the time in the run writer and a third in the
parser. The per-character writer now takes a pending row too. The row reads as
blanks, so its containment loads are skipped, and the refill is completed around
the cells written. It has its own copy of the loop (a const parameter), kept out of
line; a single loop with a per-character test of the pending flag cost Unicode 4%,
and two copies inlined into `write_run` cost ASCII 7% and synchronized output 9%.
The pending-row test now also starts from rows of stale wide cells and spacers.
Mutation checks: skipping the refill around the written cells is caught. Restoring
the containment loads is equivalent, since a stale cell read anyway only sends the
character to `print`, which completes the refill first. The guards for a pending
row elsewhere or a cluster target on the row cannot be reached after a line feed
and are debug assertions.

Per-character cost, median of three runs: CJK lines 7.22 to 6.20 ns, `é` lines
5.57 to 5.24 ns, CJK separated by spaces 5.52 to 4.79 ns. The Unicode workload is
flat (0.99x): most of its time is in the emoji, ZWJ and flag clusters that go
through `print`.

Engine results, rotated order, seven passes, history 0
([raw record](../benchmarks/results/pending-rows-for-wide-text-2026-11-18.json)):

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| Unicode | 164.5 | 162.8 | 0.99x |
| ASCII | 1238.6 | 1274.0 | 1.03x |
| Synchronized screen | 850.9 | 850.4 | 1.00x |
| Long lines | 892.3 | 898.9 | 1.01x |
| ANSI | 316.1 | 317.4 | 1.00x |
| Alternate screen | 170.7 | 172.1 | 1.01x |

## Escape sequences entered without a reset

A profile of the synchronized-screen workload put 8.5% of its samples in
`Parser::begin` and another 4% in `memmove`. `begin` runs twice per escape
sequence: on entry and on the return to text. It returned parameter vectors to
their pool with `Vec::append`, which calls a block copy for one or two entries; it
now pops and pushes them. And the reset on entry is skipped when the sequence
starts from the Text state, which only `begin(State::Text)` and `Default` enter, so
everything `begin` resets is already reset there; a debug assertion checks that
invariant on every entry in the test suite. Mutation checks: removing the state
change, the parameter return, the parameter clear or the prefix reset in `begin`
is caught.

Engine results, rotated order, five passes, history 0
([raw record](../benchmarks/results/escape-entry-2026-11-18.json)); the two steps
together, with libghostty-vt measured afterwards:

| Engine MiB/s | Pool step | Entry step | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: |
| Synchronized screen | 1.05x | 1.07x | 895.2 | 1.0x |
| ANSI | 1.01x | 1.03x | 267.2 | 0.83x |
| Alternate screen | 1.03x | 1.04x | 169.7 | 0.99x |
| ASCII | 0.99x | 0.99x | 1308.0 | 1.06x |
| Unicode | 0.99x | 1.00x | 191.6 | 1.21x |
| Long lines | 1.00x | 1.00x | 484.0 | 0.55x |

## Carriage returns applied where they are parsed

A longer profile of the ASCII workload put 26% of its samples in per-line dispatch:
the feed closure, `print_run` and `control`. Every line ending passes a carriage
return through the out-of-line `control`, which for it only clears the column and a
pending wrap. The feed closure now applies a carriage return itself and calls
`control` for every other control byte. A new test checks that a vertical tab and a
form feed still act as line feeds and a carriage return does not; mutation checks
confirm that a kept column, a kept pending wrap or the wrong byte is caught.

Rejected: rotating rows with `pop_front` and `push_back` instead of `rotate_left`
(ASCII 0.97x, long lines 0.96x).

Engine results, rotated order, history 0
([raw record](../benchmarks/results/inline-carriage-return-2026-11-18.json)); ASCII
and synchronized screen over seven passes, the rest over five:

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 1219.5 | 1286.7 | 1.06x | 1262.9 | 0.99x |
| Synchronized screen | 894.2 | 902.4 | 1.01x | 872.2 | 0.96x |
| Unicode | 159.0 | 158.2 | 0.99x | 187.5 | 1.18x |
| Long lines | 890.7 | 881.1 | 0.99x | 483.1 | 0.54x |
| ANSI | 320.3 | 322.7 | 1.01x | 266.5 | 0.83x |
| Alternate screen | 174.3 | 174.9 | 1.00x | 167.4 | 0.96x |

libghostty-vt's own ASCII result ranges from about 1210 to 1340 MiB/s between runs
on this host, so ASCII is level with it here, not ahead.

## Cluster tails joined in one step

A profile of the Unicode workload put about a fifth of its samples in the
per-character cluster path: each character after the first of a ZWJ sequence such
as 👩🏽‍💻 went through `print` on its own, with a cluster-cache lookup, a combining
push and the row's bookkeeping. When the run writer stops at a joining character,
`join_tail` now takes it and the non-simple characters after it in one step, if
`print` taking them one at a time is certain to append each to the target cell and
keep the cell's width. Then `print` would neither repair neighbouring cells nor
wrap, and the step leaves the same marks, generation (repeated `record_write` calls
of one advance equal one call of their sum), certificates, cluster scratch and last
printed character. The check simulates `print`'s rules: the run writer's verdict for
the first character, the pair rules for the rest, exact segmentation where they say
`Unknown`, the clamped width of every candidate and the combining bound. Its answer
depends only on the cell's text and the tail, so it is kept in eight slots keyed by
both, with the split between them. Anything else goes through `print` as before.

The run-versus-scalar corpus gained marks past the combining bound and longer
family and keycap sequences. Mutation checks catch a missing width check, combining
bound, generation count, scratch, last printed character, heap mark or charge
reset, and any change to the simulated rules. Survivors are equivalent: the first
verdict check (the pair rules agree with exact segmentation), the zero-width and
edge guards (a target is always a placed lead cell), the remembered scratch
position (a cache only), the split in the key (a wrong split fails the width
check) and the tail's end (a simple character fails the simulation). Two counting
tests now feed the family one character per call, so they still reach `print`.

The per-character writer also tests the next byte before loading sixteen to decide
on an ASCII hand-off, so non-ASCII text that continues skips the load: CJK and `é`
lines cost 2 to 4% less per character.

Rejected: deferring rows whose cells own side records by releasing the records
during the scroll (Unicode 0.97x, ANSI 0.91x: lines that start with an escape
sequence complete the refill at once and pay a second pass), and comparing cluster
keys as fixed-size arrays (Unicode 0.95x: padding the query costs more than the
`memcmp` calls it saves).

Engine results, rotated order, seven passes, history 0
([raw record](../benchmarks/results/cluster-tails-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 161.3 | 169.3 | 1.05x | 196.1 | 1.16x |
| ASCII | 1308.6 | 1320.5 | 1.01x | 1316.4 | 0.99x |
| Synchronized screen | 916.4 | 929.1 | 1.01x | 911.2 | 0.98x |
| Long lines | 891.3 | 910.7 | 1.02x | 496.1 | 0.54x |
| ANSI | 328.2 | 335.1 | 1.02x | 272.3 | 0.82x |
| Alternate screen | 179.5 | 177.7 | 0.99x | 173.4 | 0.97x |

Per line of the Unicode workload, the family sequence now costs 87 ns against
libghostty-vt's 80 ns; CJK (67 against 34 ns), the flag (70 against 45 ns), the
lone pictograph and `é` hold the rest of the gap.

## Clusters growing in place

A flag's second regional indicator, or an emoji presentation selector, grows its
cell from one column to two. `join_grapheme` sent every such change through the
general wide-cell repair: take the cell out, blank it and its neighbour, record
three one-step writes, then store the cell and its spacer. When the neighbour is an
ordinary narrow cell inside the row, the net effect is now stored directly: the
mark, the width, the spacer, and one write of three steps, which records the same
generation and certificates. Wrapping, wide neighbours, spacers and shrinking
widths still take the general repair.

Both the run path and the scalar reference reach this code, so the run-versus-
scalar tests cannot see it; a test-only switch forces the general repair, and a new
test compares the two over flags and selectors on blanks, text, wide glyphs,
spacers, styled and linked cells, at and near the edge, with and without autowrap,
whole and one character per feed. Mutation checks catch a missing neighbour or edge
condition, a wrong generation count or certificate end, a missing spacer, a wrong
pending wrap and a missing charge reset.

Engine results, rotated order, seven passes, history 0
([raw record](../benchmarks/results/clusters-growing-in-place-2026-11-18.json));
the host was noisy during the libghostty-vt run:

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 165.3 | 168.3 | 1.02x | 185.5 | 1.14x |
| ASCII | 1298.6 | 1281.0 | 0.99x | 1206.0 | 0.93x |
| Synchronized screen | 907.0 | 917.6 | 1.01x | 881.0 | 0.96x |
| Long lines | 893.9 | 896.9 | 1.00x | 488.1 | 0.55x |
| ANSI | 327.4 | 324.7 | 0.99x | 265.3 | 0.82x |
| Alternate screen | 173.7 | 174.0 | 1.00x | 165.3 | 0.95x |

## Rejected: a parser loop for scalars without constrained continuations

Two- and three-byte scalars whose lead is not 0xe0 or 0xed (Latin, Greek,
Cyrillic, most CJK, kana and Hangul) are valid exactly when their continuation
bytes have the top bits `10`, so a loop can take consecutive ones without the
general check. After each multi-byte scalar, it cut the parse-and-write cost per
character of CJK-only lines from 6.06 to 5.06 ns and of `é` lines from 5.18 to
4.45 ns. However, CJK separated by spaces rose from 4.73 to 5.11 ns. The Unicode
workload, whose CJK comes in short groups, measured 0.99x, as did ASCII and
synchronized output. Using the same check in place of the general one at every
scalar was worse everywhere: Unicode 0.94x, ASCII 0.96x, synchronized output
0.95x. Neither was kept.

## Releasing records only from cells that own one

Refilling a recycled row whose cells may own side records passed every cell to
`RecordPool::keep`, which also wrote `None` back into each cell before the fill
overwrote it again. `keep_all` now only reads the cells that own no record and
hands the others to `keep`. The end state is the same, since `keep` on a cell
without a record does nothing the fill does not redo. ANSI rose 4% (its rows hold
styled cells with records); the rest held. Trying the tail cache's last-hit slot
before the others was flat (Unicode 1.00x) and was not kept.

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| ANSI | 325.6 | 339.4 | 1.04x | 268.6 | 0.79x |
| Unicode | 168.3 | 169.7 | 1.01x | 191.6 | 1.13x |
| ASCII | 1300.2 | 1300.5 | 1.00x | 1290.9 | 0.99x |
| Synchronized screen | 922.9 | 926.4 | 1.00x | 898.7 | 0.99x |
| Long lines | 897.6 | 895.8 | 1.00x | 480.4 | 0.54x |
| Alternate screen | 174.6 | 174.6 | 1.00x | 171.5 | 0.98x |

Raw record: [record-release-scan](../benchmarks/results/record-release-scan-2026-11-18.json).

## Simple stretches in their own loop

An instruction-level profile of `é` lines (a Time Profiler trace, its samples
mapped to the binary by hand) put 64% of the time in the per-character writer.
That was about 60 instructions per character, spread evenly, with the loop's state
(the grapheme flag, the column count, the text length) reloaded from the stack: the
general loop is large enough that its state does not stay in registers. After a
simple character, a stretch of simple characters cannot join anything, so
`simple_stretch` now writes it in a small out-of-line loop when the template has
plain words and the row's cells own no record. It stops exactly where the general
loop would: before any other character, a character that does not fit, an
uncontained cell, or after the ASCII hand-off. The general loop then continues from
there.

The run-versus-scalar corpus gained simple non-ASCII text overwriting narrow cells,
wide leads and spacers after a simple character. Mutation checks catch a missing
edge, containment (narrow or wide), spacer or hand-off check, a hand-off that does
not stop, use without a simple predecessor or over cells with records, and a lost
last column or character. The width clamp is equivalent: it matters only for a
wide character at column 0 of a one-column grid, and a stretch never starts at
column 0.

Per character, median of three runs: CJK lines 6.06 to 5.36 ns, `é` lines 5.13 to
4.10 ns, CJK with spaces 4.75 to 3.92 ns. The Unicode workload, whose simple
stretches end at its emoji, measured 1.01x; nothing else moved. libghostty-vt
afterwards, per character: CJK 2.81, CJK with spaces 3.87, `é` 1.16, lone
pictographs 3.84 (ours 9.98), flags 15.58 (ours 24.53), and the family sequence
24.26 (ours 19.67).

| Engine MiB/s | libghostty-vt | AkiTTY | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: |
| Unicode | 189.4 | 168.2 | 1.13x |
| ASCII | 1296.4 | 1295.5 | 1.0x |
| Synchronized screen | 878.9 | 929.8 | 0.95x |
| Long lines | 491.2 | 895.3 | 0.55x |
| ANSI | 265.8 | 339.3 | 0.78x |
| Alternate screen | 173.6 | 175.9 | 0.99x |

Raw record: [simple-stretches](../benchmarks/results/simple-stretches-2026-11-18.json).

## Stretch entry and ASCII classes

A profile of lines of lone pictographs with spaces showed three avoidable costs.
The writer called `simple_stretch` for every pictograph that followed a space, and
the stretch returned at once without writing (11%); it now runs only once the
current character is known to be simple. The space after each pictograph called
`class_direct` out of line (3%); ASCII classes now come from a 128-entry constant
table that a test checks against the classifier for every ASCII character. And
`join_classes`, a single table lookup, was a call (7%); it is inlined, with the
regional-indicator count kept out of line. The stretch also keeps its result in
locals instead of writing the returned struct on every character.

Mutation checks catch each wrong ASCII table entry (CR, LF, DEL, the printable
width) and a table that is not used. Dropping the new simple check before the
stretch is equivalent, since the stretch writes nothing for a character that is not
simple; it is there for speed only.

Rejected: a parser scan with direct paths for two-byte leads and for three-byte
leads other than E0 and ED, moved out of line. CJK lines fell from 5.38 to 4.57 ns
per character, but the ASCII workload measured 0.93x.

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 170.5 | 176.4 | 1.03x | 194.4 | 1.15x |
| ASCII | 1275.8 | 1293.0 | 1.01x | 1306.1 | 1.01x |
| Synchronized screen | 928.7 | 921.1 | 0.99x | 895.1 | 0.96x |
| Long lines | 894.3 | 914.0 | 1.02x | 493.8 | 0.55x |
| ANSI | 336.5 | 340.1 | 1.01x | 272.6 | 0.80x |
| Alternate screen | 176.0 | 177.5 | 1.01x | 175.7 | 0.99x |

The Ghostty columns come from a separate run on the same build, in which
libghostty-vt's Unicode figure also rose (194.4 against 189.4 before); host noise
is about 3%. Per character against libghostty-vt: lone pictographs 8.16 against
3.87 (9.98 before), CJK 5.29 against 2.82, and flags 23.74 against 15.65.

Raw record: [stretch-entry-and-ascii-classes](../benchmarks/results/stretch-entry-and-ascii-classes-2026-11-18.json).

## Flags inside runs

A flag's second regional indicator always left the run writer: the pair verdict
was `Yes`, so the run broke to `print`, which grew the cell from one column to two
in `join_grapheme`'s direct branch, and the rest of the line started a new run.
Since every pair of regional indicators measures two columns (a test checks all
676), the run writer now does that growth itself when the first indicator was
written in the same run as a plain one-column cell and the next cell is narrow or
the row is pending. The net effect is the direct branch's: the indicator appended,
the width and spacer, three generation steps, the heap flag and charge, and the
flag's text left in the cluster scratch. The next character then consults the
flag's cell, as at the start of a run, so a third indicator is decided against the
whole cluster.

The first version did this inline in the loop. Flags got faster, but a line without
any flag lost 7 ns (229.8 to 237.1) because the extra loop state cost registers, and
the Unicode line got slower overall. `grow_flag` is now out of line and records its
own two generation steps, heap flag and charge, so the loop only carries the flag's
column.

The growth oracle test (in-run growth against the general repair, whole and one
character per feed) gained runs of indicators, a mark after an indicator written in
the run, a wide glyph after the first indicator, and pending rows. The run tests now
expect a flag to be written by the run, with the same three classifications.
Mutation checks catch dropping either indicator test, the edge, the narrow-cell
check, the generation steps, the heap flag, the charge, the width, the spacer, the
`previous` reset, the scratch text and the last character. Four mutants are
equivalent:
- checking a pending row's stale cell only sends some flags to `print`, which gives
  the same result;
- the growth's own end column is always covered by the run's final write;
- leaving the old target in place can only add breaks to `print`;
- a remembered scratch position, if not reset, can never match the new generation.

Per line, median of three: four flags 304.5 to 195.1 ns, the Unicode workload's line
317.6 to 294.8 ns, the same line without its flag 229.2 to 230.7 ns. Flags now cost
13.29 ns per character against libghostty-vt's 15.69 (23.74 before).

Also rejected: calling an out-of-line scan of scalars from the parser's multi-byte
branch, which kept ASCII flat but measured Unicode 0.93x (one call per short CJK
word).

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 173.7 | 182.2 | 1.05x | 188.9 | 1.04x |
| ASCII | 1295.2 | 1286.6 | 0.99x | 1269.9 | 0.99x |
| Synchronized screen | 930.2 | 914.6 | 0.98x | 900.5 | 0.97x |
| Long lines | 897.4 | 901.0 | 1.00x | 485.2 | 0.55x |
| ANSI | 337.1 | 334.7 | 0.99x | 264.7 | 0.78x |
| Alternate screen | 177.6 | 175.1 | 0.99x | 162.3 | 0.93x |

Raw record: [flags-in-runs](../benchmarks/results/flags-in-runs-2026-11-18.json).

## Decoding simple stretches by lead byte

`simple_stretch` decoded with the generic `chars()` iterator, asked `simple_width`
about each scalar and then recomputed its length. It now decodes by lead byte and
decides simplicity from the ranges each length can reach: printable ASCII (a run
holds no other ASCII), two-byte scalars below U+0300 other than the C1 controls, the
two pictographs and the soft hyphen, and the three-byte kana, CJK and Hangul blocks.
Four-byte scalars are never simple. Debug assertions compare each decision with
`simple_width` and each length with the scalar's.

A new test runs the stretch over every scalar up to U+2FFFF and checks that it takes
exactly the simple ones, at their width and length. Mutation checks catch a wider
two-byte lead range, a missing C1, pictograph or soft-hyphen exclusion, each block
edge, the three-byte width and the length. Handing off after an ASCII character too
is equivalent: it only changes which writer stores the following ASCII.

Accented Latin text gains (a French sentence 164.6 to 138.0 ns per line, `é` lines
110.2 to 102.8 ns). CJK lines (110.2 to 112.9 ns) and the Unicode workload's line
(289.0 to 292.3 ns) are flat within noise, so the CJK cost is not in decoding. All
six workloads are flat.

Rejected in this round, all measured against the build before:
- the stretch also taking plain and pictograph characters, with their classes passed
  back to the run writer: emoji lines 1.12x and box drawing 1.17x, but `é` 0.92x,
  flags 0.88x and Unicode 0.99x; as a const-generic variant only for stretches that
  start at such a character, flags 0.94x and the Unicode line 0.98x;
- the stretch reading such characters only from property pages already built, so it
  makes no call: the Unicode line 1.04x and Vietnamese 1.43x, but French 0.95x,
  German 0.93x and the Unicode workload 1.00x;
- a per-row lower bound on the columns that own records, so a refill releases
  records only from there: Unicode 1.00x;
- the parser trying an ASCII word after a scalar only when an ASCII byte follows:
  the Unicode line 1.00x;
- sending ASCII prefixes shorter than four bytes before other text straight to the
  cell writer: the Unicode line 0.99x, and 0.95x for a family-and-flag line;
- counting plain and pictograph characters as simple predecessors: the Unicode line
  1.00x, emoji 0.96x.

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 180.0 | 180.3 | 1.00x | 196.0 | 1.06x |
| ASCII | 1298.7 | 1299.1 | 1.00x | 1307.3 | 1.00x |
| Synchronized screen | 916.5 | 925.9 | 1.01x | 899.8 | 0.94x |
| Long lines | 912.9 | 916.8 | 1.00x | 497.8 | 0.53x |
| ANSI | 341.8 | 338.5 | 0.99x | 281.4 | 0.81x |
| Alternate screen | 176.7 | 177.6 | 1.00x | 173.0 | 0.94x |

Raw record: [stretch-decoding](../benchmarks/results/stretch-decoding-2026-11-18.json).

### Further rejected attempts after lead-byte decoding

Measured per line against the build with lead-byte decoding, and, where noted,
against libghostty-vt 1.0.1 on the same host:
- `join_tail`'s cell work as a free function over the borrowed row and pool: the
  family line 1.09x, but the Unicode line 0.97x and combining accents 0.94x;
- after a multi-byte scalar, finding the run end with an eight-byte control scan and
  the standard UTF-8 validator: French 0.88x, emoji 0.94x (the standard validator
  costs more per byte than the per-scalar check);
- checking pairs of three-byte scalars with one eight-byte load in the parser: pure
  CJK 1.12x, but the Unicode line 0.99x and emoji 0.95x, since its CJK runs are two
  or three characters long;
- simple stretches also taking E2 and four-byte characters whose property page is
  built (box drawing, arrows, pictographs): the Unicode line 1.03x, but German 0.95x
  and French 0.97x;
- an inline hit path for the style template: within noise.

Where the Unicode workload's gap sits, by adding one segment at a time to its line:
the CJK segment costs about 15 to 20 ns more than in libghostty-vt, `😀 ` about
14 ns more and the flag up to 30 ns more, while the family is about 54 ns cheaper. A
line holding only `x` costs about 4 ns more. A pure CJK line spends about 2.6 ns per
character in the stretch and 2.1 ns in the parser, against libghostty-vt's 2.9 ns for
both; the stretch stores 32 bytes per wide character, well under one cycle of store
bandwidth, so it is bound by instructions, and halving the cell size alone would not
close this.

## Validating text sixteen bytes at a time

The parser checked each multi-byte scalar on its own (`scalar_width`) and tried an
ASCII word after it. Once per run, after the first multi-byte scalar, it now takes
whole sixteen-byte chunks with NEON: a compare for C0 controls and DEL, and the
lookup-table UTF-8 validation of Keiser and Lemire ("Validating UTF-8 In Less Than
One Instruction Per Byte", 2021), whose three nibble tables give each byte's error
classes from the byte before it and its own high nibble, matched against the
continuation bytes that three- and four-byte leads two and three bytes back require.
A sequence cut by the last chunk is backed off, and the per-scalar scan continues
from there as before, so the run ends exactly where it did. Other targets take no
chunks.

Tests compare it with the per-scalar scan: every byte value at forty positions in
text of each sequence length, every pair of bytes across a chunk edge, and 200,000
random mixtures of valid and invalid sequences. The taken prefix is never past the
scan's end, is valid UTF-8, and holds every whole chunk inside the scan's prefix
except a backed-off sequence. Mutation checks catch the control and DEL compares,
the continuation requirement, the four-byte lead, single table entries (surrogates,
two-byte overlongs, too-large four-byte leads, the C0..CF row), the previous-byte
shift, the carried chunk and each part of the back-off.

The Unicode workload line falls from 295.2 to 263.7 ns, a CJK line from 115.0 to
106.0 ns, French from 137.7 to 124.8 ns and German from 128.5 to 113.0 ns. Emoji
and ASCII lines are flat.

Engine results, rotated order, five passes against the build before and seven
against libghostty-vt 1.0.1, history 0
([raw record](../benchmarks/results/neon-text-chunks-2026-11-18.json)):

| Engine MiB/s | Before | After | Change | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unicode | 183.2 | 199.7 | 1.09x | 192.4 | 0.97x |
| ASCII | 1294.4 | 1287.0 | 0.99x | 1302.5 | 1.01x |
| Synchronized screen | 938.0 | 922.5 | 0.98x | 897.2 | 0.98x |
| Long lines | 928.4 | 911.1 | 0.98x | 485.0 | 0.54x |
| ANSI | 341.9 | 335.4 | 0.98x | 268.2 | 0.80x |
| Alternate screen | 178.6 | 176.6 | 0.99x | 174.4 | 1.00x |

The ASCII, synchronized and ANSI workloads never reach the new code; their changes
are within the host's noise.

### ASCII chunks and the mixed scan out of line

The first version cost the ASCII and long-line workloads 2% (rotated, seven passes:
1290.0 to 1267.6 and 903.1 to 889.4 MiB/s). ASCII text never reached the chunks, but
the run-once flag and the call grew the ASCII scan. The scan after a run's first
multi-byte scalar now lives in its own out-of-line function (`mixed_text_end`): the
chunks, then the per-scalar loop as before, so the ASCII scan holds less than it did
before chunks. The long-line workload is one run with a wide character every 76
bytes, so nearly all of it went through full validation, which costs more per byte
than the ASCII words. A chunk with no high bit set now needs only the control
compare and a check that the chunk before did not end inside a sequence (a lead in
its last three bytes at or above F0, E0 or C0 by position).

A new test puts every lead byte at each of the last six positions of a chunk with
its continuation bytes cut by the chunk edge, before an ASCII chunk and before a
mixed one; mutation checks catch each of the three limits, the control compare and
the incomplete check. Not updating the previous chunk after an ASCII one is
equivalent (both end at a character boundary, so the next chunk's first bytes are
judged the same), as is leaving out the ASCII words in the mixed scan (only speed).

Against the build before chunks, rotated, seven passes: ASCII 1286.9 to 1310.0
(1.02x), long lines 906.6 to 936.7 (1.03x), Unicode 180.5 to 197.5 MiB/s (1.09x).

Against libghostty-vt 1.0.1, rotated, seven passes, history 0
([raw record](../benchmarks/results/neon-ascii-chunks-2026-11-18.json)):

| Engine MiB/s | AkiTTY | libghostty-vt | Ghostty / AkiTTY |
| --- | ---: | ---: | ---: |
| Unicode | 195.5 | 184.3 | 0.94x |
| ASCII | 1318.7 | 1250.9 | 0.95x |
| Synchronized screen | 932.3 | 857.3 | 0.92x |
| Long lines | 926.5 | 462.4 | 0.50x |
| ANSI | 343.0 | 267.1 | 0.78x |
| Alternate screen | 176.1 | 166.3 | 0.94x |

In that zero-history run, AkiTTY recorded the higher median on each workload.

## Escape-heavy output: one filter scan and CSI eviction without allocation

The chart workloads in the signed 2.7.2 download all finish near 300 MiB/s,
although the engine processes them at 160 to 1300 MiB/s. A reader that does
nothing but drain a macOS PTY reached about 264 MiB/s on the same M3 Max,
receiving 1 KiB per `read`. Those rows measure the PTY, not AkiTTY's
processing. The additional patterns in the
[2.7.2 paired checks](#additional-output-patterns) ran at 143 to 157 MiB/s
for RGB logs, synchronized status lines and cursor redraws. Feeding the same
bytes to `Model::feed` in 8 KiB pieces, as the PTY worker does, gave 149 to
168 MiB/s, so the engine set those rates.

A profile of those three patterns found two costs outside the parser:

1. The chrome filter and the graphics filter each checked every escape in a
   chunk, restarting the search after each one (8 to 17% of the time). If
   either refused the chunk, all of it went through the byte-by-byte filter
   path. One refusal was enough: an escape cut by the 8 KiB boundary, an OSC
   or an APC string. The following chunk then also took that path, because the
   filter was left inside the sequence.
2. When a CSI cache slot was evicted for a sequence with a different number of
   parameters, `clone_from` allocated or freed a parameter vector for each one
   (2 to 4%).

Changes:

1. `Model::feed` checks escapes for both filters in one scan. An exact SWAR
   mask finds each ESC in an eight-byte word, and the longest prefix that both
   filters would pass unchanged goes straight to the shell recorder and the
   parser. The scan stops at an escape followed by `]`, `_`, another escape or
   the chunk end, and at `ESC [` while it still matches `CSI 16 t`, including
   when an escape arrives before the query completes. The graphics filter
   reads what the chrome filter passes on, so an OSC that the chrome filter
   removes can join a query prefix to the bytes after it. Only a window
   starting at that escape goes through the filters. It doubles until both are
   between sequences, and it never ends on a held `ESC`, `ESC [`, `ESC [ 1` or
   `ESC [ 1 6`, so ordinary bold cannot hold them in a sequence.
2. An evicted cache slot swaps parameter vectors with the parser's scratch
   space, which returns them to the pool, and the pool keeps its bound.

The tests compare the prefix scan with the chrome and graphics filters
running in sequence. They cover every string of up to five bytes from an
alphabet of state-changing bytes, escapes in every byte of a word, and query
prefixes interrupted by removed, retained or held sequences. A model
comparison with the filters alone checks replies after every feed and the
final screen, shell and graphics state for 400 random streams. It also
covers an OSC 52 beyond the forwarding cap, an oversized shell OSC and a
5 MB graphics body at three chunk sizes. Budgets for filtered bytes and
windows ensure that a split escape uses one window and a long string uses
only a few. Another test checks that evictions with different parameter
counts reuse the same allocations. Mutation tests catch each stop condition,
the mask iteration, either filter's ground check, the window rounding and
doubling, `clone_from` in place of the swap, and a missing pool cap. Code
review found the query joined across a removed OSC in the first version. A
second review found no further defects.

Feeding 8 KiB pieces to `Model::feed` (98×25, 5,000 lines of scrollback,
median of nine passes). Before and after ran separately on the same host,
where changes below about 5% are noise:

| Engine MiB/s | Before | After | Change |
| --- | ---: | ---: | ---: |
| RGB log | 166.5 | 188.0 | 1.13x |
| Synchronized status | 149.7 | 204.8 | 1.37x |
| Cursor redraw | 148.8 | 187.9 | 1.26x |
| Color with CJK and emoji | 225.2 | 246.1 | 1.09x |
| CJK and accents | 354.0 | 356.9 | 1.01x |
| ANSI color | 530.4 | 572.1 | 1.08x |
| ASCII | 915.4 | 962.9 | 1.05x |

The filter scan alone accounted for most of the gain: RGB log 1.11x,
synchronized status 1.17x and cursor redraw 1.20x. The eviction change added
the remaining gain, mostly for synchronized status.

The [paired app run](../benchmarks/results/macos-pty-escape-heavy-2026-12-16.json)
compared local release builds of `0f507b6` (the 2.7.2 sources) and the change on
an Apple M3 Max with macOS 27.2.1. It used six pairs in alternating launch
order and 54 timed transfers per build and workload. Each launch discarded
two warmups and timed nine transfers. The app was hidden, used Menlo 12 pt
and 5,000 lines of scrollback, and had a 123×33 PTY rather than the chart's
98×25. Timing used the [PTY procedure](../benchmarks/README.md#macos-pty-apps-and-settings)
with the [mixed payloads](../benchmarks/pty-mixed.py). CPU is the app
process's time per MiB.

| Workload | Before (MiB/s) | After (MiB/s) | Change | Range across pairs | CPU ms/MiB change |
| --- | ---: | ---: | ---: | ---: | ---: |
| RGB log | 160.6 | 181.6 | +13.1% | +12.9% to +13.3% | −7.7% |
| Synchronized status | 144.0 | 197.3 | +37.0% | +35.1% to +37.8% | −18.2% |
| Cursor redraw | 144.2 | 177.9 | +23.4% | +23.0% to +23.8% | −12.9% |
| Color with CJK and emoji | 215.4 | 235.0 | +9.1% | +7.9% to +9.4% | −5.0% |
| CJK and accents | 307.8 | 305.8 | −0.6% | −3.4% to +1.7% | +0.3% |
| ANSI color | 305.3 | 307.3 | +0.7% | −1.7% to +2.4% | −2.9% |
| ASCII | 305.9 | 304.6 | −0.4% | −3.2% to +1.6% | −0.3% |

Across the five mixed patterns, the geometric mean rose from 185.73 to
214.88 MiB/s (+15.7%) and CPU fell from 8.64 to 7.87 ms/MiB (−8.9%). ASCII,
ANSI and CJK were at the PTY limit before and after the change, so their rates
did not change. These builds are unsigned local builds, not releases, and the
run does not measure drawing or input latency.

```sh
python3 - <<'RECOMPUTE'
import json
from statistics import geometric_mean, median
record = json.load(open("benchmarks/results/macos-pty-escape-heavy-2026-12-16.json"))
rates = {}
for workload, fixture in record["workloads"].items():
    for app in ("base", "candidate"):
        times = [t for r in record["runs"] if r["app"] == app for t in r["timings"][workload]["elapsed_ns"]]
        assert len(times) == 54
        rates.setdefault(app, {})[workload] = fixture["payload_bytes"] * 1e9 / (2**20 * median(times))
    print(workload, round(rates["base"][workload], 2), round(rates["candidate"][workload], 2))
mixed = ["rgb-log", "synchronized-status", "cjk-accents", "colour-cjk", "cursor-redraw"]
print({app: round(geometric_mean([r[w] for w in mixed]), 2) for app, r in rates.items()})
RECOMPUTE
```

## Reference engine throughput

### AkiTTY 2.7.1 and libghostty-vt on Apple M3 Max

Across six workloads, the VT engine at [2.7.1](https://github.com/defai-digital/akitty/tree/v2.7.1/crates/akitty-vt)
reached **468.39 MiB/s** by geometric mean, up 0.51% from 2.7.0 and
26.25% ahead of the faster libghostty-vt build overall. The largest
change between AkiTTY releases was in Unicode (+5.96%). Four other
workloads slowed by 0.22% to 1.61%.

| MiB/s | AkiTTY 2.7.0 | AkiTTY 2.7.1 | libghostty-vt 1.0.1 | libghostty-vt 1.0.2-dev | Change from 2.7.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 851.54 | 853.21 | 710.01 | 735.55 | +0.20% |
| ANSI color | 456.75 | 449.39 | 414.10 | 414.26 | −1.61% |
| Unicode | 152.04 | 161.10 | 138.60 | 139.52 | +5.96% |
| Long lines | 756.22 | 752.53 | 432.19 | 431.35 | −0.49% |
| Alternate screen | 174.67 | 174.28 | 159.09 | 156.46 | −0.22% |
| Synchronized screen | 1311.39 | 1303.50 | 884.91 | 908.78 | −0.60% |
| **Geometric mean** | **466.02** | **468.39** | **367.89** | **371.00** | **+0.51%** |

The [first run](../benchmarks/results/reference-engine-v2.7.1-2026-12-16.json)
and [repeat](../benchmarks/results/reference-engine-v2.7.1-2026-12-16-repeat.json)
used the sources at `a6ee743` and `a967847` with Rust 1.100.1, the 1.0.1
XCFramework and a 1.0.2-dev build at `f3e1f65bb`. Both libraries passed
the ReleaseFast and SIMD checks. The filenames use December 16 UTC.
The runner recorded December 15 in Toronto on macOS 27.2.1 (26B131).

Each run tested all 24 orders of the four engines. Each pass included
three warmups and 24 timed samples. A sample fed each of 32 new 120×40
grids four times with 1,000 rows of history. We divided the payload size
by the median duration for each pass and took the median of the 48 pass
rates per engine and workload. The [comparison runner](../benchmarks/reference/compare.py)
checked visible text and foreground colors, cursor, active screen and
retained row count. With grapheme clustering enabled, this test excludes
the unclustered text path used in the [PTY comparison](#macos-pty-throughput).
It also excludes PTY transport, native notifications and rendering.
[Reproduce the engine test](../benchmarks/README.md#headless-comparison-with-libghostty-vt).

### AkiTTY 2.7.1 native Rust and WebAssembly

The [portable benchmark](../benchmarks/results/native-wasm-v2.7.1-2026-12-16.json)
ran the native release build and the Web package's committed WASM module
under Node 22.24.0. The two implementations agreed on viewport text,
cursor, active screen and history length for all six workloads. These
timings include the WASM export call and exclude browser canvas drawing.

| Workload | Rust feed (MiB/s) | WASM feed (MiB/s) | Rust resize pair (ms) | WASM resize pair (ms) |
| --- | ---: | ---: | ---: | ---: |
| ASCII | 795.0 | 427.5 | 1.339 | 1.629 |
| ANSI color | 512.0 | 304.4 | 1.384 | 1.667 |
| Unicode | 174.0 | 92.7 | 1.407 | 1.700 |
| Long lines | 749.6 | 438.3 | 1.316 | 1.554 |
| Alternate screen | 189.3 | 126.3 | 1.473 | 1.653 |
| Synchronized screen | 1301.0 | 742.4 | 0.047 | 0.055 |

The [standard 30-sample run](../benchmarks/README.md) used three warmups,
64 feeds of roughly 8 KiB per sample and a 120×40 grid with 1,000 history
rows. The runner uses nearest-rank p50 for feed time and for the combined
time to narrow and restore the grid. Its chunk sizes and timing boundaries
differ from the four-engine comparison above.

### Post-2.7.0 reference run on Apple M3 Max

The [first run](../benchmarks/results/reference-engine-post-270-2026-12-15.json)
and [repeat](../benchmarks/results/reference-engine-post-270-2026-12-15-repeat.json)
compared the VT source from 2.7.0 (`a6ee743`) with `5ac17bc`,
libghostty-vt 1.0.1 and a local build of 1.0.2-dev (`f3e1f65bb`).
The filenames use 2026-12-15 UTC. The runner recorded 2026-12-14 local
time in Toronto. The two libraries passed the version, ReleaseFast and
SIMD checks. Both AkiTTY adapters used Rust 1.100.1, thin LTO and one
codegen unit on macOS 27.2.1 (26B131).

| MiB/s | 2.7.0 | Development | 1.0.1 | 1.0.2-dev | Change from 2.7.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 876.14 | 858.60 | 765.64 | 785.14 | −2.00% |
| ANSI color | 471.52 | 461.73 | 435.63 | 436.05 | −2.08% |
| Unicode | 157.47 | 168.73 | 148.73 | 149.97 | +7.15% |
| Long lines | 779.73 | 784.82 | 449.10 | 453.41 | +0.65% |
| Alternate screen | 178.60 | 179.54 | 164.45 | 164.16 | +0.52% |
| Synchronized screen | 1340.59 | 1332.45 | 906.27 | 924.32 | −0.61% |
| Geometric mean | 479.44 | 482.12 | 386.24 | 390.25 | +0.56% |

The development geometric mean exceeded the faster reference build by
23.54%. The [runner](../benchmarks/reference/compare.py) checked visible
text and foreground color, cursor, active screen and retained row count.
Each sample used 32 fresh 120×40 grids, four feeds per grid, a 1,000-row
history and grapheme clustering enabled. This exercises the history
accounting change and excludes the new unclustered writer. It also
excludes the PTY, native notification source and renderer.

The table takes the median of 48 pass rates per engine and workload.
Each run covered all 24 engine orders with three warmups and 24 samples
per pass. For each pass the rate uses the median raw duration. Use
`--baseline a6ee743` with the [reference comparison](../benchmarks/README.md#headless-comparison-with-libghostty-vt).

### Scrollback growth on Apple M5 Max, 2026-12-15

The development build led both libghostty-vt builds on all six medians.
The largest gains over the AkiTTY baseline were 71.1% for ASCII and 64.8%
for ANSI color. On this host the baseline trailed both reference builds
on those workloads, alternate screen and synchronized screen.

| Median MiB/s | AkiTTY 2.6.0 (`b11a2f4`) | AkiTTY after | Ghostty 1.0.1 | Ghostty 1.0.2-dev | Gain over baseline | Lead over faster Ghostty |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 626.0 | 1071.3 | 994.0 | 1014.7 | +71.1% | +5.6% |
| ANSI color | 368.2 | 606.8 | 568.3 | 580.8 | +64.8% | +4.5% |
| Unicode | 216.6 | 222.8 | 187.6 | 186.0 | +2.8% | +18.8% |
| Long lines | 855.6 | 998.1 | 566.3 | 570.8 | +16.7% | +74.9% |
| Alternate screen | 203.2 | 233.7 | 209.0 | 215.8 | +15.0% | +8.3% |
| Synchronized screen | 940.6 | 1306.9 | 1133.1 | 1146.8 | +38.9% | +14.0% |

AkiTTY now writes an ASCII prefix directly into a new row when a line feed
grows history. It initializes just the unwritten suffix with blanks. Plain
RGB foregrounds fit in the existing cell word. The parser scans printable
ASCII with NEON on little-endian ARM64 and caches up to eight complete CSI
sequences. Synchronized frames can use the position of the last literal end
in a feed to avoid counting every end in the buffer.

All four builds ran on the same Mac with macOS 27.2.1 (26B131). Both AkiTTY
builds used Rust 1.100.1, thin LTO and one codegen unit. The reference builds
were the official 1.0.1 XCFramework and a local build of
[`f3e1f65bb`](https://github.com/ghostty-org/ghostty/commit/f3e1f65bb602ac3d441ffdd5f9645bef66a39648)
with Zig 0.17.1 targeting baseline ARM64. Both reported ReleaseFast and SIMD.

Each sample timed four feeds on each of 32 new 120×40 grids with grapheme
clustering and a 1,000-row history limit. The [fixtures](../benchmarks/workloads.json)
repeat whole patterns up to 8 KiB. Each of two runs covered all 24 execution
orders per workload. Each pass discarded three warmups and divided bytes by
the median duration of 24 samples. The table uses the median of all 48 pass
rates and computes percentages before rounding. AkiTTY led on all six combined
medians. The first run showed substantial variation across all four builds
on the final two workloads. On alternate screen the development build led
AkiTTY by 0.6% in that run. AkiTTY led by 5.7% in the repeat and won 38
of the 48 passes against that build. Both runs are included in full.

The last grid of each sample matched across all builds for visible text and
foreground colors, cursor, history length and active screen. Separate probes
checked RGB, alternate screen entry and Unicode cursor advance. The timer
excludes setup, teardown and validation. These results cover headless feeds
before eviction. They do not measure sustained output with full history,
PTY transport, drawing or input latency. The November measurements below
used a different machine.

[First run](../benchmarks/results/reference-engine-throughput-2026-12-15.json)
· [Repeat](../benchmarks/results/reference-engine-throughput-2026-12-15-repeat.json)
· [Reproduction instructions](../benchmarks/README.md#headless-comparison-with-libghostty-vt)

### Five-engine comparison on Apple M3 Max, 2026-11-19

On 2026-11-19, five arm64 engine builds processed identical fixtures from
`benchmarks/workloads.json` on an Apple M3 Max running macOS 27.2.1 (26B131).

- AkiTTY 1.4.1 at `27ff1eac3650807bcaa76f1f63bba00988c85e31` and
  `alacritty_terminal` 0.26.1-dev at
  `aa5d942f46c40184a3f214830ff5f7989f4733a1` used Rust 1.99.1 release builds
  with thin LTO and one codegen unit. Alacritty used the dependency versions
  from its source snapshot. [Alacritty source revision](https://github.com/alacritty/alacritty/commit/aa5d942f46c40184a3f214830ff5f7989f4733a1)
- Ghostty used the official libghostty-vt 1.0.1 XCFramework and a local
  libghostty-vt 1.0.2-dev build from Ghostty source revision
  `f3e1f65bb602ac3d441ffdd5f9645bef66a39648`. Both reported ReleaseFast and
  SIMD. The latter used Zig 0.17.1 targeting baseline ARM64.
  [Official artifact checksums](https://release.files.ghostty.org/libghostty-vt/1.0.1/SHA256SUMS)
  · [Ghostty source revision](https://github.com/ghostty-org/ghostty/commit/f3e1f65bb602ac3d441ffdd5f9645bef66a39648)
- Kitty used the native engine in the signed arm64 macOS bundle for 0.50.0.
  [Kitty release](https://github.com/kovidgoyal/kitty/releases/tag/v0.50.0)

The AkiTTY, Ghostty and Alacritty adapters share a C timing loop. Kitty's test
feed times include Python calls and one input copy per feed. The timer covers
parsing, grid mutations and scrollback growth. Grid creation, teardown and state
extraction run outside it. PTY transport, font shaping, painting and input
latency are separate measurements. Each new grid is 120×40 with a 1,000-row
limit. AkiTTY and Ghostty explicitly enable grapheme clustering. Alacritty and
Kitty use their native Unicode behavior.

Each fixture repeats its complete UTF-8 pattern as many times as fit in 8 KiB.
Each sample sums feed time across 32 fresh grids, with four identical feeds
per grid to measure scrollback growth below the eviction limit. A pass takes
24 samples after three warmups. The engines rotate through five positions in
each of two sweeps. The reported rate is the median of the ten pass rates.
Each pass rate divides the sample byte count by the median elapsed time.

The harness compares the last grid of every sample with AkiTTY. It checks
visible text with trailing blanks and wide-cell placeholders omitted, cursor
position, active screen, retained history count and first-column foreground
colors. Separate probes check RGB color application, entry into the alternate
screen and cursor advance after successive Unicode clusters. Alacritty advances
four extra columns at the ZWJ emoji, so its Unicode timing appears only in the
raw record. The synchronized-screen fixture contains complete frames in each feed.

Headless feed throughput in MiB/s, using the median of the ten pass rates.

| Workload | AkiTTY 1.4.1 | libghostty-vt 1.0.1 | libghostty-vt 1.0.2-dev | Alacritty terminal | Kitty 0.50.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 492.4 | 655.6 | 691.6 | 114.9 | 103.7 |
| ANSI color | 271.1 | 397.4 | 395.7 | 109.5 | 93.8 |
| Unicode | 141.5 | 135.4 | 135.2 | — | 90.9 |
| Long lines | 635.3 | 416.7 | 424.1 | 114.5 | 183.7 |
| Alternate screen | 146.6 | 151.6 | 150.3 | 82.2 | 11.0 |
| Synchronized screen | 952.5 | 863.1 | 878.1 | 234.3 | 34.2 |

The dash marks the Alacritty Unicode case described above.

AkiTTY recorded the highest medians for long lines, synchronized output and
the matched Unicode workload. Both Ghostty builds had higher medians for ASCII,
ANSI color and alternate-screen output. The AkiTTY and Ghostty pass-rate ranges
overlap for synchronized output. The November 18 comparison above used zero
history and different batching.

The raw record includes every measured duration, pass order, pass-rate ranges,
state digests, the probe results and artifact fingerprints. The headless
comparison adapters were built locally outside the product build.
[Raw v1.4.1 engine measurements](../benchmarks/results/reference-engine-throughput-v1.4.1-2026-11-19.json)
· [Earlier v1.4.0 measurements](../benchmarks/results/reference-engine-throughput-2026-11-19.json)

## macOS PTY throughput

### AkiTTY 2.7.2 release comparison on Apple M3 Max

The signed [AkiTTY 2.7.2 download](https://github.com/defai-digital/akitty/releases/tag/v2.7.2)
(build `20702`, commit [`19f3a42`](https://github.com/defai-digital/akitty/commit/19f3a42367ed303a610f0b132f58fa102af3f0de))
reached **297.63 MiB/s** by geometric mean on December 16, 2026
(UTC). Ghostty led the other four apps at **258.94 MiB/s**. The largest
gap was in CJK and combining text, where AkiTTY led Ghostty by 35.10%.

| MiB/s | AkiTTY 2.7.2 | Ghostty 1.4.0 | cmux 0.65.2.2 | Alacritty 0.17.0 | Kitty 0.51.0 | vs fastest other app |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 299.90 | 274.28 | 279.71 | 134.87 | 129.49 | +7.22% vs cmux |
| ANSI color | 296.46 | 274.19 | 188.83 | 133.10 | 116.25 | +8.12% vs Ghostty |
| CJK and combining text | 293.27 | 217.07 | 166.96 | 128.14 | 99.11 | +35.10% vs Ghostty |
| Long lines | 300.95 | 275.39 | 279.47 | 134.50 | 132.17 | +7.69% vs cmux |
| **Geometric mean** | **297.63** | **258.94** | **222.81** | **132.63** | **118.50** | **+14.94% vs Ghostty** |

[![PTY throughput for AkiTTY 2.7.2, Ghostty 1.4.0, cmux 0.65.2.2, Alacritty 0.17.0 and Kitty 0.51.0. Each row shows 110 transfers. Rings mark throughput at the median elapsed time.](images/macos-pty-throughput.svg)](images/macos-pty-throughput.svg)

#### How to read the comparison

The [first block](../benchmarks/results/macos-pty-throughput-v2.7.2-2026-12-16.json)
and [reversed repeat](../benchmarks/results/macos-pty-throughput-v2.7.2-2026-12-16-repeat.json)
each include five rounds. Every app ran once in every launch position
per block. All 50 launches passed validation on the first attempt.
The lead over the fastest other app by geometric mean was
15.26% in the first block and 14.50% in the repeat. Omitting
one round at a time gave pooled leads of 14.71% to 15.11%.

All five apps ran as native arm64 processes on macOS 27.2.1 (26B131).
Launch Services started fresh instances with isolated home directories.
We checked the archive and executable hashes, actual 98×25 PTY size,
hidden window state, cursor width and wrapping probes, payloads and
cursor replies. All apps used Menlo 12 pt and zero scrollback. Physical
cell sizes varied. cmux release `v0.65.2.2` reports app version `0.65.2`
and build `113`.

Each launch discarded three warmups and timed 11 transfers per workload.
Each transfer wrote about 8 MiB, followed by a marker and a cursor
position request. Timing ran from the first payload write to the reply.
We divided payload bytes by the pooled median duration of 110 transfers
per app and workload, then computed percentages from unrounded rates.
The 2,200 timed transfers measure PTY output completion on this Mac.
They do not establish foreground drawing speed, input latency or power use.

[App builds and settings](../benchmarks/README.md#macos-pty-apps-and-settings) ·
[Recompute the table](../benchmarks/README.md#pooling-macos-pty-runs) ·
[Regenerate the SVG](../benchmarks/README.md#rebuild-the-pty-chart)

### Paired release checks

We ran the signed 2.7.2 and [2.7.1](https://github.com/defai-digital/akitty/releases/tag/v2.7.1)
downloads back to back, separately from the five-app comparison.
Comparing charts from different runs would also count changes in host
load. Each setting had 12 pairs with six in each launch order. The four
payloads matched the chart. Each release had 108 timed transfers per
workload and setting. Rates below are for 2.7.2 and changes are relative
to 2.7.1. The CPU column shows the change in app process CPU time per MiB
with 5,000 lines of scrollback. It excludes the writer.

| Workload | 5,000 lines (MiB/s) | Change | CPU ms/MiB change | Zero scrollback (MiB/s) | Change |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 295.13 | −0.89% | −4.87% | 298.99 | +1.21% |
| ANSI color | 296.33 | +0.02% | −1.46% | 295.58 | −0.15% |
| CJK and combining text | 298.71 | +16.33% | −9.82% | 294.69 | +0.24% |
| Long lines | 296.61 | −0.48% | −4.80% | 300.08 | +0.23% |
| **Geometric mean** | **296.69** | **+3.50%** | **−5.29%** | **297.33** | **+0.38%** |

With [5,000 lines of scrollback](../benchmarks/results/macos-pty-scrollback-v2.7.2-2026-12-16.json),
the default, the geometric mean rose from 286.65 to 296.69 MiB/s.
AkiTTY 2.7.2 led in all 12 pairs, with gains from 1.88% to 5.54%.
CJK and combining text accounted for most of the improvement.
The other three rates changed by less than 1% each. The geometric
mean CPU cost fell from 5.58 to 5.29 ms/MiB.

With [zero scrollback](../benchmarks/results/macos-pty-paired-v2.7.2-2026-12-16.json),
the geometric mean rose from 296.20 to 297.33 MiB/s. The difference
was small compared with the variation across pairs (−15.49% to +3.75%).
We kept all pairs, including the slowest. These timings come from
separate launches and do not enter the chart.

#### Additional output patterns

A [separate six-pair run](../benchmarks/results/macos-pty-mixed-v2.7.2-2026-12-16.json)
used 5,000 lines of scrollback and 54 transfers per release and workload.
The [generator](../benchmarks/pty-mixed.py) varies the colors, text,
cursor positions and update sequences within each payload. Compared
with 2.7.1, throughput rose **17.21%** by geometric mean across these
five patterns. They are separate from the four workloads in the chart.

| Workload | MiB/s | Change | CPU ms/MiB | Change |
| --- | ---: | ---: | ---: | ---: |
| RGB log | 157.23 | +24.63% | 9.73 | −14.40% |
| Synchronized status | 143.90 | +22.37% | 10.32 | −13.29% |
| CJK and accents | 294.95 | +13.59% | 6.41 | −10.48% |
| Color with CJK and emoji | 213.37 | +21.17% | 8.03 | −11.09% |
| Cursor redraw | 143.38 | +5.40% | 10.37 | −3.63% |
| **Geometric mean** | **182.81** | **+17.21%** | **8.83** | **−10.65%** |

[Reproduce the paired checks](../benchmarks/README.md#paired-release-checks)

## Earlier macOS PTY measurements

The following results describe earlier releases and development builds.
The current chart uses only the two five-app blocks linked above.

### AkiTTY 2.7.1 release comparison on Apple M3 Max

We tested the public, signed [2.7.1](https://github.com/defai-digital/akitty/releases/tag/v2.7.1)
(`a967847`) and [2.7.0](https://github.com/defai-digital/akitty/releases/tag/v2.7.0)
(`a6ee743`) downloads alongside four other released apps on December 16,
2026 UTC. On macOS 27.2.1 (26B131), AkiTTY 2.7.1 reached **305.61 MiB/s**
across the four workloads, 10.83% higher than 2.7.0. CJK and combining
text changed the most (+34.19%).

| MiB/s | AkiTTY 2.7.1 | AkiTTY 2.7.0 | Ghostty 1.4.0 | cmux 0.65.2.2 | Alacritty 0.17.0 | Kitty 0.51.0 | vs 2.7.0 | vs fastest other app |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 307.88 | 295.39 | 281.62 | 284.30 | 135.70 | 130.20 | +4.23% | +8.29% vs cmux |
| ANSI color | 303.65 | 293.56 | 279.34 | 189.80 | 133.92 | 116.76 | +3.44% | +8.70% vs Ghostty |
| CJK and combining text | 302.63 | 225.52 | 218.04 | 167.87 | 129.26 | 100.12 | +34.19% | +38.79% vs Ghostty |
| Long lines | 308.32 | 295.65 | 281.81 | 286.53 | 135.08 | 132.21 | +4.29% | +7.60% vs cmux |
| **Geometric mean** | **305.61** | **275.75** | **263.68** | **225.71** | **133.46** | **119.10** | **+10.83%** | **+15.90% vs Ghostty** |

#### The 20% target

The target was a 20% lead over the competing app with the highest
geometric mean. Ghostty led the other terminals at 263.68 MiB/s.
AkiTTY 2.7.1's 15.90% lead fell short of the target. If we choose the
fastest competitor separately for each workload, the lead drops to
15.15%. Only CJK and combining text cleared 20% individually.

The lead over Ghostty was 15.58% in the [first block](../benchmarks/results/macos-pty-throughput-v2.7.1-2026-12-16.json)
and 16.44% in the [reversed repeat](../benchmarks/results/macos-pty-throughput-v2.7.1-2026-12-16-repeat.json).
Across 12 rounds, the lead over the fastest competitor in each round
ranged from 6.10% to 29.59%. It reached 20% in 1 of 12 rounds.
Leaving out one round at a time gave pooled leads of 15.66% to 16.23%.
These ranges describe variation on this machine.

#### How we measured the release downloads

The [archived setup guide](https://github.com/defai-digital/akitty/blob/v2.7.2/benchmarks/README.md#macos-pty-apps-and-settings)
lists the macOS builds and payloads for this earlier comparison. For cmux, release `v0.65.2.2`
contains app version `0.65.2`, build `113`.

Each block put every binary in each launch position once and after every
other binary once. The repeat reversed the order and used six fresh
workload seeds. Each process had a separate home directory and a hidden
98×25 terminal with Menlo 12 pt and no scrollback. Actual cell sizes
varied. We calibrated window dimensions before timing and verified the
resulting PTY size, cursor and wrapping probes, payload hashes, visibility
and cursor replies. We requested DEC mode 2027 off.

These blocks use the same Launch Services launcher, PTY producer and
visibility probe as the post-2.7.0 development comparison. The console
was unlocked at each launch boundary. Ghostty requested 96×27 cells
to reach the measured 98×25 grid. The timed interval excludes startup.
All 72 launches in the two complete blocks passed validation on their
first attempt.

For each transfer the child cleared the display and history, wrote
about 8 MiB and waited for a cursor position reply after a final marker.
Timing started at the first payload write and ended at that reply.
Each launch included three warmups and nine timed transfers per workload.
That gave us 108 timings per binary and workload, or 2,592 in total.
We divided payload bytes by the pooled median duration and used the
unrounded rates to calculate percentages.
The raw records identify the app binaries, release archives and payloads.
The 2.7.1 ZIP SHA-256 is
`fe1378ce7eb727270bd1a4f99f9be0f7d847e699d759ae8ccb7580ba5940e69d`.
[Recompute the table](https://github.com/defai-digital/akitty/blob/v2.7.2/benchmarks/README.md#pooling-macos-pty-runs).

#### AkiTTY with 5,000 lines of scrollback

The [default scrollback run](../benchmarks/results/macos-pty-scrollback-v2.7.1-2026-12-16.json)
used the same two AkiTTY binaries and payloads. Six pairs alternated
the launch order. Each version has 54 timed transfers per workload.
Output fills the history and then evicts older rows. Before timing, the
executable check rejected a symbolic link. We resolved the path and
verified the executable before collecting the 12 launches. The original
2.7.0 setup process stayed open without a benchmark child during this test.
The zero-scrollback comparison had already finished.

| Workload | 2.7.0 MiB/s | 2.7.1 MiB/s | Change | 2.7.0 CPU ms/MiB | 2.7.1 CPU ms/MiB | CPU change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 292.97 | 304.12 | +3.80% | 5.23 | 4.83 | −7.67% |
| ANSI color | 291.01 | 305.43 | +4.95% | 5.92 | 5.48 | −7.44% |
| CJK and combining text | 172.29 | 259.28 | +50.49% | 9.18 | 7.10 | −22.58% |
| Long lines | 290.73 | 306.99 | +5.59% | 5.17 | 4.69 | −9.12% |
| **Geometric mean** | **255.64** | **293.23** | **+14.71%** | **6.19** | **5.45** | **−11.94%** |

With 5,000 lines of history, throughput rose 14.71% and CPU time per MiB
fell 11.94%. With zero scrollback, CPU time went from 5.53 to
4.92 ms/MiB (−11.08%). This counts user and system CPU time
in AkiTTY around each transfer and excludes the child writing the data.
These measurements cannot predict power use, SSH performance or visible
latency. See the [foreground checks](#akitty-271-foreground-checks) for presentation timing.

#### Separate run with the Ghostty command-line launcher

In a preliminary attempt, Ghostty did not create its PTY through Launch
Services while the Mac was locked. After four startup timeouts we stopped
and excluded that partial block, including its one AkiTTY launch. We
then ran two complete blocks using Ghostty's signed executable from the
command line. The console was locked at the start and unlocked before
the repeat ended. These measurements predate the Launch Services runs
above. We kept them separate because the launch path and session state
differed. The measurements cannot isolate the effect of either change.

| MiB/s | AkiTTY 2.7.1 | AkiTTY 2.7.0 | Ghostty 1.4.0 | cmux 0.65.2.2 | Alacritty 0.17.0 | Kitty 0.51.0 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 294.58 | 287.73 | 279.46 | 274.39 | 135.48 | 129.03 |
| ANSI color | 295.18 | 287.75 | 276.00 | 187.17 | 133.46 | 116.61 |
| CJK and combining text | 293.82 | 224.58 | 218.95 | 165.88 | 128.21 | 99.31 |
| Long lines | 298.71 | 285.15 | 279.67 | 274.38 | 134.73 | 131.56 |
| **Geometric mean** | **295.57** | **269.84** | **262.15** | **219.88** | **132.94** | **118.41** |

The [first block](../benchmarks/results/macos-pty-throughput-cli-v2.7.1-2026-12-16.json)
and [repeat](../benchmarks/results/macos-pty-throughput-cli-v2.7.1-2026-12-16-repeat.json)
used the same verified executables, grid, font, payloads and sample counts.
AkiTTY 2.7.1 led Ghostty by 12.75% and 2.7.0 by 9.53% on geometric
mean throughput. The [separate 5,000-line run](../benchmarks/results/macos-pty-scrollback-cli-v2.7.1-2026-12-16.json)
measured 282.38 MiB/s for 2.7.1 and 247.10 MiB/s for 2.7.0
(+14.28%). Only the two AkiTTY binaries ran in this control.

### Post-2.7.0 development comparison on Apple M3 Max

On 2026-12-15 UTC the target was 20% higher throughput than the fastest other
application by geometric mean across four workloads. The host ran macOS
27.2.1 (26B131). Each block included the signed, stapled [2.7.0 download](https://github.com/defai-digital/akitty/releases/tag/v2.7.0)
(`a6ee743`), a local ad-hoc release build and four pinned competitors.
The development build keeps the 2.7.0 bundle version. Its clean commit and
executable hash in the raw records identify it.

The first [five-app check](../benchmarks/results/macos-pty-throughput-v2.7.0-2026-12-15.json)
gave 300.95 MiB/s for 2.7.0 and 278.96 for Ghostty (+7.88%).
To control for changes in host load, each subsequent comparison included
both AkiTTY builds in the same block. Each six-round block places
every binary in every position once, and each binary follows each other
binary once. The repeat reverses the orders and uses fresh workload seeds.
Each launch used a fresh process and home, Menlo 12 pt, a hidden 98×25 PTY
and zero scrollback. The launch frame was calibrated for AkiTTY, so all
apps now use the same nominal font size. Actual cell pixels can differ.

For each workload, the child wrote the same roughly 8 MiB payload and
waited for a cursor position report after a completion marker. It checked
the grid, cursor width and wrap probes, payload hashes, visibility and
replies. DEC mode 2027 was requested off. Three warmups preceded nine timed
samples per workload and launch. Each table rate divides payload bytes by
the median of all 108 durations for that binary and workload across both
blocks. Percentages use unrounded rates. Each comparison pools only runs
of the same executables. [Recompute the aggregates](https://github.com/defai-digital/akitty/blob/v2.7.2/benchmarks/README.md#pooling-macos-pty-runs).

In the [first development block](../benchmarks/results/macos-pty-unicode-2026-12-15.json)
and its [repeat](../benchmarks/results/macos-pty-unicode-2026-12-15-repeat.json),
`5d80a51` led Ghostty by 19.02% and 15.83% respectively. Pooled it reached
328.14 versus 279.16 MiB/s (+17.55%). Its mixed Unicode writer uses fresh
blank suffixes when grapheme clustering is off, keeps marks on their lead
cell and hands long ASCII suffixes back to the bulk writer. History storage
recounts exclude only blank cells known to hold no side data. Compared
with the release, CJK gained 42.47% while ASCII fell 1.38%, ANSI fell 2.48%
and long lines fell 0.22%. This build missed the target.

The second [development block](../benchmarks/results/macos-pty-post-270-2026-12-15.json)
and [reverse-order repeat](../benchmarks/results/macos-pty-post-270-2026-12-15-repeat.json)
used `5ac17bc`. Its native view pauses notification delivery while a
background pane has a trailing refresh scheduled. Parsing continues. The
next poll drains outstanding hints. Input, focus and resize can rearm
the source earlier. All 72 launches qualified, giving 2,592 timed transfers.
The 2.7.0 column below uses the release binary measured alongside this build.

| MiB/s | Development | 2.7.0 | Ghostty 1.4.0 | cmux 0.65.2.2 | Alacritty 0.17.0 | Kitty 0.51.0 | Gain over 2.7.0 | Lead over fastest competitor |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ASCII | 351.96 | 345.33 | 306.71 | 314.89 | 138.30 | 137.96 | +1.92% | +11.77% |
| ANSI color | 358.50 | 332.82 | 304.79 | 192.42 | 136.71 | 120.86 | +7.72% | +17.62% |
| CJK and combining text | 328.80 | 228.76 | 221.23 | 170.12 | 131.78 | 102.53 | +43.74% | +48.62% |
| Long lines | 349.07 | 331.17 | 310.83 | 319.49 | 137.56 | 141.18 | +5.40% | +9.26% |
| Geometric mean | **346.90** | 305.47 | **283.16** | 239.56 | 136.06 | 124.64 | **+13.56%** | **+22.51%** |

Ghostty had the highest competing geometric mean. AkiTTY led it by
23.41% in the first block and 20.63% in the repeat. Across the 12 individual
rounds, leads ranged from 15.98% to 26.68% and eight reached 20%.
Omitting each round in turn gave pooled leads of 21.74% to 22.81%.
Selecting the highest competing median on *each row* before taking
their geometric mean gave a 20.88% lead. Only the CJK workload cleared
20% individually.

App CPU time per MiB fell from 5.07 to 4.46 ms by geometric mean
(−11.91%). These results cover output through the cursor reply under
the stated settings. They do not establish foreground latency, energy
use, SSH performance or a general ranking of terminals. See the separate
[foreground measurements](#post-270-foreground-checks-on-apple-m3-max).

#### Default scrollback

A separate [three-build comparison](../benchmarks/results/macos-pty-scrollback-2026-12-15.json)
used the same PTY workloads at the default 5,000 lines of history. All
six execution orders ran once. The producer cleared the display and history
before each sample. Each workload filled history and then evicted older
rows. Each column uses 54 timed samples per workload.

| MiB/s | 2.7.0 | Mixed writer (`5d80a51`) | With wake coalescing (`5ac17bc`) | Gain over release | App CPU ms/MiB, release → combined |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 316.39 | 313.37 | 324.79 | +2.65% | 4.90 → 4.58 |
| ANSI color | 313.08 | 312.80 | 324.09 | +3.52% | 5.59 → 5.24 |
| CJK and combining text | 174.93 | 261.20 | 264.02 | +50.93% | 8.91 → 6.87 |
| Long lines | 314.67 | 312.98 | 326.51 | +3.76% | 4.82 → 4.46 |
| Geometric mean | 271.74 | 299.20 | 308.64 | +13.58% | 5.86 → 5.21 |

Grouping wakeups added 3.16% throughput and reduced CPU time per MiB
by 5.85% over the mixed writer alone. Relative to the release the combined
changes reduced CPU time per MiB by 11.05%. These CPU measurements use
the AkiTTY process's user and system time bracketing each transfer. They
exclude the writer process and do not measure energy.

### 2026-12-14 AkiTTY 2.6.0 candidate

The local release-mode AkiTTY 2.6.0 build (build 20600, commit
`fbf1fb11eb373289a403d89766e86831272c0f6b`) used an ad-hoc signature.
Its executable SHA-256 is
`10652bec16182826153216a774f138cf2bc51ec49af7d88e7d9a8fcd827ae02e`.
The four comparator app archives and executables matched the released
binaries from the 2.5.5 comparison. All five apps were run again.

The ANSI change searches for ESC eight bytes at a time in the native filters
and leaves a row's deferred refill pending across an SGR color change. AkiTTY
measured 338.9 MiB/s against Ghostty's 296.0 MiB/s on this workload
(14.5% higher median). The earlier 2.5.5 round measured 303.2 MiB/s for
AkiTTY and 310.6 MiB/s for Ghostty.

The harness rotated the apps through five rounds. Each launch used a separate
process and home directory, a hidden 98×25 PTY, and zero scrollback. The
host was an Apple M3 Max with macOS 27.2.1 (26B131). AkiTTY used Menlo
16 pt and the other apps used Menlo 12 pt to match the previous setup.
Each workload reused the same roughly 8 MiB payload, three warmups,
and nine timed writes per launch. The harness checked the payload hashes,
grid, visibility, cursor widths and cursor-position replies before
including a launch's timings. The rates describe PTY output throughput
for these fixtures and settings.

| Workload (median MiB/s) | AkiTTY 2.6.0 candidate | Ghostty 1.4.0 | Alacritty 0.17.0 | Kitty 0.51.0 | cmux 0.65.2.2 |
| --- | ---: | ---: | ---: | ---: | ---: |
| ASCII | 330.1 | 303.5 | 140.1 | 138.8 | 311.9 |
| ANSI color | 338.9 | 296.0 | 138.3 | 121.7 | 192.5 |
| CJK and combining text | 233.2 | 223.5 | 134.2 | 102.7 | 170.8 |
| Long lines | 334.0 | 306.6 | 139.4 | 142.5 | 318.0 |

[Current README comparison](../README.md#performance) · [Raw timings and executable hashes](../benchmarks/results/macos-pty-throughput-v2.6.0-candidate-2026-12-14.json)

### 2026-12-14 five-app rerun

The public AkiTTY 2.5.5 ZIP (build 20505, commit
`21f9e028854a95a21c8171730be2d86350e08f3f`) was downloaded from the release
gateway. The harness verified the archive digest, notarization, signature,
and source build stamp. Ghostty, Alacritty, Kitty, and cmux used the same
released builds as the November 19 comparison below. Their archive and
executable SHA-256 hashes matched the previous record.

The harness rotated the five apps over five rounds on the same Apple M3 Max
and macOS 27.2.1 (26B131). Every launch used a fresh process and isolated home,
hidden windows, zero scrollback, and a 98×25 PTY. Menlo was 16 pt in AkiTTY
and 12 pt in the other apps. AkiTTY restored a calibrated window frame before
timing, and the harness recorded the accepted Ghostty window dimensions.
The workload order within each round matched the original comparison. Each workload used the original payload of about
8 MiB, three warmups, and nine timed writes per launch. The timer stopped
when the terminal replied to the trailing cursor-position request. Payload
hashes, geometry, and cursor checks qualified each run.

The raw record lists 27 rejected startup or visibility attempts (AkiTTY 7, Ghostty 20).
Only qualified launches contribute timings.

[Current README comparison](../README.md#performance) ·
[Raw timings and app hashes](../benchmarks/results/macos-pty-throughput-v2.5.5-2026-12-14.json) ·
[AkiTTY 2.5.5 release](https://github.com/defai-digital/akitty/releases/tag/v2.5.5)

### AkiTTY 2.3.1 rerun

On 2026-11-23, the public AkiTTY 2.3.1 arm64 app (build 20301, commit
`7c9a4eab0d991dcbfbb1fe6de380c4b15f8a9b85`) ran on an Apple M3 Max
with macOS 27.2.1 (26B131). The harness verified the published ZIP digest,
app build stamp, code signature, and Gatekeeper assessment.

Five isolated launches used the same 98×25 PTY, Menlo 16 pt, zero scrollback,
payloads, workload order, and cursor checks as the earlier measurement.
Each launch stayed hidden during measurement, with three warmups and nine
timed writes per workload. The [README](../README.md#performance) reports
the rate from the median of all 45 elapsed times per workload. The
comparator columns use the separate November 19 measurements.

[Raw AkiTTY 2.3.1 timings](../benchmarks/results/macos-pty-throughput-v2.3.1-2026-11-23.json)
· [AkiTTY 2.3.1 release](https://github.com/defai-digital/akitty/releases/tag/v2.3.1)

### AkiTTY 2.1.4 rerun

On 2026-11-20, the released AkiTTY 2.1.4 arm64 app (build 20104, commit
`f957c979ac2252f22f8df0e4940fd0faafcb91a6`) ran on the same Apple M3 Max
with macOS 27.2.1 (26B131). The harness verified the archive digest, app
build stamp, code signature and Gatekeeper assessment.

Five fresh launches repeated the AkiTTY 2.1.3 settings, workload order and
cursor probes. Each accepted launch stayed hidden during measurement,
with three warmups and nine timed writes per workload. Rates use the
median elapsed time of 45 timed writes per workload. The v2.1.3 and v2.1.4
per-launch median ranges overlap on all four workloads.

[Raw AkiTTY 2.1.4 timings](../benchmarks/results/macos-pty-throughput-v2.1.4-2026-11-20.json)
· [AkiTTY 2.1.4 release](https://github.com/defai-digital/akitty/releases/tag/v2.1.4)

### AkiTTY 2.1.3 rerun

On 2026-11-20, the released AkiTTY 2.1.3 arm64 app (build 20103, commit
`1c1f8b7f8493dda281685ed41c42970ec2ab68d1`) ran on the same Apple M3 Max
with macOS 27.2.1 (26B131). The harness verified the archive digest, app
build stamp, code signature and Gatekeeper assessment.

Five fresh launches repeated the AkiTTY 2.1.2 settings, workload order and
cursor probes. Each accepted launch stayed hidden during measurement,
with three warmups and nine timed writes per workload. Rates use the
median elapsed time of 45 timed writes per workload. The v2.1.2 and
v2.1.3 per-launch median ranges overlap on all four workloads.

[Raw AkiTTY 2.1.3 timings](../benchmarks/results/macos-pty-throughput-v2.1.3-2026-11-20.json)
· [AkiTTY 2.1.3 release](https://github.com/defai-digital/akitty/releases/tag/v2.1.3)

### AkiTTY 2.1.2 rerun

On 2026-11-20, the released AkiTTY 2.1.2 arm64 app (build 20102, commit
`791ea0f8b2f9aa3d4fcf1996ac0371522d544fe6`) ran on the same Apple M3 Max
with macOS 27.2.1 (26B131). The harness verified the archive digest, app
build stamp, code signature and Gatekeeper assessment.

Five fresh launches repeated the AkiTTY 2.1.1 settings, workload order and
cursor probes. Each accepted launch stayed hidden during measurement,
with three warmups and nine timed writes per workload. Rates use the
median elapsed time of 45 timed writes per workload. The v2.1.1 and
v2.1.2 per-launch median ranges overlap on all four workloads.

[Raw AkiTTY 2.1.2 timings](../benchmarks/results/macos-pty-throughput-v2.1.2-2026-11-20.json)
· [AkiTTY 2.1.2 release](https://github.com/defai-digital/akitty/releases/tag/v2.1.2)

### AkiTTY 2.1.1 rerun

On 2026-11-20, the released AkiTTY 2.1.1 arm64 app (build 20101, commit
`e15aa9e317735def8e1cd29c0e83721ef6054412`) ran on the same Apple M3 Max
with macOS 27.2.1 (26B131). The harness verified the release archive and
executable hashes, code signature and Gatekeeper assessment.

Five fresh launches used Menlo 16 pt, a 98×25 PTY, scrollback set to zero
and the same payloads, workload order per launch and cursor probes as
the earlier AkiTTY run. Each launch ran hidden, with three warmups and
nine timed writes per workload. All 180 timed writes met the measurement
checks. The rates use the median time across 45 samples per workload.

The AkiTTY per-launch median ranges for 2.1.1 and 1.4.1 overlap on all
four workloads.
[Raw AkiTTY 2.1.1 timings](../benchmarks/results/macos-pty-throughput-v2.1.1-2026-11-20.json)
· [AkiTTY 2.1.1 release](https://github.com/defai-digital/akitty/releases/tag/v2.1.1)

### 2026-11-19 five-app comparison

On 2026-11-19, five released terminal apps ran as native arm64 processes
on an Apple M3 Max with macOS 27.2.1 (26B131).

- AkiTTY 1.4.1 used build 10401 at commit `27ff1eac3650807bcaa76f1f63bba00988c85e31`.
  [AkiTTY release](https://github.com/defai-digital/akitty/releases/tag/v1.4.1)
- Ghostty 1.4.0 used build 18457. [Ghostty release](https://ghostty.org/docs/install/release-notes/1-4-0)
- Alacritty 0.17.0 used the upstream ad hoc-signed macOS bundle.
  [Alacritty release](https://github.com/alacritty/alacritty/releases/tag/v0.17.0)
- Kitty 0.51.0 used the upstream macOS bundle.
  [Kitty release](https://github.com/kovidgoyal/kitty/releases/tag/v0.51.0)
- cmux v0.65.2.2 used marketing version 0.65.2, build 113.
  [cmux release](https://github.com/manaflow-ai/cmux/releases/tag/v0.65.2.2)

The harness recorded archive and executable hashes, verified bundle
signatures and checked the running architecture. Each launch used a fresh
process with an isolated home and a 98×25 PTY. Menlo was set to 16 pt in
AkiTTY and 12 pt in the other apps. App-specific window sizes and padding
produced the same character grid. Scrollback limits were set to zero
using each app's settings.

The producer set the PTY to byte-preserving mode and wrote about 8 MiB per
sample. This used the same four payloads as the earlier AkiTTY and cmux
comparison. The timer ran from the first payload write through receipt of
the cursor position report after a trailing marker. The rate covers PTY
transport, terminal processing and the reply path. Screen preparation
and the visibility checks ran outside the timer. All apps were hidden
before timing and at the boundaries of every workload.

All five apps reported matching cursor positions for the ASCII, RGB,
CJK with combining text, and long wrapped line probes. The harness
requested a grapheme-clustering mode reset and recorded the responses.
Every warmup and timed sample had to end with the cursor at row 2,
column 1 after the marker.

The five rounds rotated app order so that every app ran once in each
position. Apps in a round shared the same shuffled workload order. Each
launch ran three warmups and nine timed samples per workload. The
reported rate divides the payload byte count by the median elapsed time
across 45 samples per app and workload.

In round five, four Ghostty starts reported a 100×26 PTY at a higher
display scale and stopped before timing. The successful retry adjusted the
requested window dimensions to produce a 98×25 PTY. The launcher also
retried reading one AkiTTY result after validating that the original
launch wrote its complete output.

The ranges of per-launch medians for AkiTTY, Ghostty and cmux overlap
on all four workloads. The raw record includes pixel and character
dimensions, per-launch medians and all sample durations.

[Five-app PTY measurements](../benchmarks/results/macos-pty-throughput-v1.4.1-2026-11-19.json)
· [Earlier AkiTTY 1.4.1 and cmux comparison](../benchmarks/results/cmux-pty-throughput-v1.4.1-2026-11-19.json)
· [Earlier AkiTTY 1.4.0 and cmux comparison](../benchmarks/results/cmux-pty-throughput-2026-11-19.json)


## Deferred ASCII certificates and atlas scheduling

A November 20 hot-path review with Muse and AGY found independent costs in deferred VT text and native atlas scheduling. Grok was also invoked for the host review, but its turn-limited and timed-out runs produced no findings and are not treated as evidence.

- Synchronized text entries now retain the parser's ASCII certificate. Adjacent entries merge their certificates with AND, so a mixed run remains conservative. ASCII charging uses the byte length, while other text keeps the exact character count. Replay no longer repeats the ASCII-prefix scan or counts characters when the parser already established the certificate. Differential queue, timeout, overflow and scalar-path tests are unchanged; a focused regression checks mixed-run merging and charging.
- `TerminalView` no longer scans every retained cell and creates a CoreText font on the main thread for each redraw. It performs only the constant-time image/IME gate; `TextComposer` checks content and geometry on the raster queue and reuses its cached descent while the font is unchanged. The fallback checks printable ASCII before Unicode scalar inspection. A refused frame still uses the original CPU reuse plan, including a full repaint after an atlas frame.
- The ASCII-only composer iterates its cells directly instead of allocating an identity emoji-cluster merge. Scroll translation releases each source row before editing it, avoiding a copy-on-write allocation for every retained instance row. Existing CPU/GPU pixel comparisons cover both paths.
- A cursor that remains hidden no longer dirties its row. Previously, an update at the bottom with a hidden cursor at the top could expand the contiguous Metal upload span to the whole bitmap. A regression now requires damage only around the changed bottom row.

The opt-in `HotpathProbe` compares a 200x50 ASCII grid at 2x scale with a warm atlas. In the matched local run, full composition fell from 1.71 ms to 0.94 ms and one damaged row from 0.15 ms to 0.03 ms; a candidate repeat measured 0.95 ms and 0.04 ms. These are component timings, not frame-latency measurements.

The native pipeline comparison used the frozen `a60050c` baseline and the candidate, three saved-probe runs per version, and 60 inputs per scene/run. It covered single typing, typing with three ASCII streams, and ASCII bursts. CPU figures below are medians of the three process user-plus-system percentages; GPU p95 pools all 180 samples. Run-to-run CPU movement was material, so these figures do not support a broad full-app speedup claim.

| Scene | Baseline CPU | Candidate CPU | Baseline GPU p95 | Candidate GPU p95 |
| --- | ---: | ---: | ---: | ---: |
| Single typing | 10.77% | 11.13% | 13.34 ms | 13.80 ms |
| ASCII streams + typing | 22.04% | 21.24% | 10.90 ms | 10.96 ms |
| ASCII bursts + typing | 24.72% | 24.42% | 10.72 ms | 10.77 ms |

The single-pane control moved 3.3% in the opposite direction, ASCII-stream CPU fell 3.6%, and bursts were effectively flat. The native results therefore support the targeted component improvement, not a general CPU or presentation-latency claim. Hidden-cursor damage reduction is separately covered by its deterministic regression.

The canonical `scripts/verify.sh` gate passed, including 462 Swift tests with five opt-in skips and 715 web tests. Chromium and WebKit passed; the existing local Firefox profile-folder startup failure triggered its configured skip. Installer, release-tooling, provenance and public-file checks passed.

## Geometric cell atlas and atlas-cap recovery

A November 20 follow-up review with Muse and AGY selected deterministic cell geometry rather than general CJK shaping as the bounded rendering improvement. Grok was also invoked for the atlas review, but its turn-limited run timed out without findings and is not treated as evidence. Muse's post-implementation diff review found no correctness or stability issue.

- Narrow, undecorated cells holding one `CellGlyphs` scalar now use the Metal text path. Box, block and braille masks are rasterised in white through the existing `CellGlyphs.draw` implementation, anchored to `deviceBox`, and tinted by the instance colour. Their keys contain only the scalar and device geometry; foreground colour, font style and font descent cannot create duplicate masks. Blank braille draws no tile. Other non-ASCII text, wide cells, decorations, images and IME retain the software reference.
- A full atlas build caches the uniform full-cell masks before shorter CoreText masks, limiting shelf fragmentation. Shelf coordinates change only after a successful allocation. Reaching the entry cap now engages the same bounded reset and suspension policy as packing exhaustion instead of repeatedly attempting a full encode against a full atlas. Supplying prevalidated geometry skips layout work but cannot bypass content eligibility.
- `MetalTextRenderingTests` compares box, block and braille output against the CPU rasterizer at 1x, 2x and 3x. Geometric output differs by at most 1/255 and braille by at most 2/255 in the tested frames. The complete 415-glyph repertoire fits without a rebuild and reuses exactly one mask per scalar across colour and style changes. Existing in-flight, dirty-row, scroll, discarded-frame, fallback and resource-lifetime tests run with the new path. Recovery tests cover entry-cap rebuilds, over-capacity frames and unpublished masks.

The opt-in geometric `HotpathProbe` uses a 200x50 grid at 2x scale. Before the change the atlas refused it; the warm CPU rasterizer took 38.05 ms for a full repaint and 0.59 ms for one damaged row. In the candidate run, the same-run CPU rasterizer took 32.29 ms and 0.59 ms, while warm-atlas composition took 1.19 ms and 0.11 ms with 19 entries and no reset or suspension. These are component timings on one host, not visible frame latency.

The native probe gained explicit `four-box-typing` and `four-box-burst` scenes with three real background PTYs. Frozen baseline and candidate apps alternated through three pairs, with 60 measured foreground inputs per scene/run. CPU below is the median of the three process user-plus-system percentages; GPU and presentation quantiles pool 180 samples. The foreground retains its mixed-Unicode CPU-rendered content in both versions.

| Scene | Baseline CPU | Candidate CPU | CPU reduction | GPU p95 before | GPU p95 after | Presentation p95 before | Presentation p95 after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Box streams + typing | 57.57% | 20.24% | 64.8% | 10.61 ms | 10.65 ms | 37.06 ms | 40.68 ms |
| Box bursts + typing | 59.86% | 26.26% | 56.1% | 11.37 ms | 11.15 ms | 40.17 ms | 39.25 ms |

The result is a substantial CPU reduction for geometric-text workloads. GPU-completion tails are effectively unchanged. Typing presentation p95 increased in all three pairs, while burst presentation p95 improved only in the aggregate; this pass therefore claims neither a general presentation-latency improvement nor a latency win for every workload. Presentation is a drawable timestamp for a target or later revision, not physical key-to-photon time. Process CPU excludes producer children and WindowServer. These measurements do not extend the atlas to general CJK, combining text or emoji.

The canonical `scripts/verify.sh` gate passed, including 467 Swift tests with six opt-in skips and 715 web tests. Chromium and WebKit passed 30 browser tests; the existing local Firefox profile-folder startup failure triggered its configured skip. Installer, release-tooling, ABI, provenance and public-file checks passed.

## Atlas eligibility certificates and callback damage ordering

A follow-up native review targets the remaining full-grid content scan in `TextComposer`. A successful full scan now
certifies that every row is eligible for the atlas. A later no-scroll frame with known damage rechecks only its dirty
rows; cursor-only damage needs no cell scan. Any unsupported dirty cell invalidates the certificate and retains the
CPU reference path. Scrolling, unknown damage, layout changes, fallback recovery and resource release always use the
full reference scan, as do frames following an early image, geometry or suspension refusal. The implementation keeps
no independent row-identity map and does not shift eligibility certificates during scrolling. Debug builds compare
successful cached decisions with the original full-grid predicate.

`TerminalView.applySnapshot` now merges snapshot damage before invoking title, chrome, bell or other host callbacks.
A callback that synchronously clears composition or otherwise requests a redraw therefore cannot combine newly
installed cells with the preceding frame's damage. CPU bitmap completion also invalidates atlas reuse before emitting
`rasterReady`, so an observer that clears IME composition cannot reuse the previous atlas certificate with empty damage.
A suspended composer validates unsupported content before changing its layout epoch, preventing a refused layout from
re-arming the rebuild budget. The `rasterStarted` observer runs only after the older frame has captured its snapshot,
damage and rendering state, so a synchronously applied newer snapshot retains its own damage for the queued redraw.
Regressions observe the merged dirty row inside a title callback, complete real IME and newer-snapshot reentrant frames,
and check suspension across a refused layout.

Correctness coverage checks exact scanned-row counts for full, incremental and cursor-only frames, every unsupported
cell category, unrelated updates while unsupported content remains, full recovery, scrolling with unsupported moved
content, layout changes, resource release, image fallback and callback reentry. Existing CPU/Metal pixel-equivalence,
atlas recovery and in-flight resource tests remain required.

The release `HotpathProbe` at 200x50 and 2x scale measured full warm-atlas composition at 1.23 ms for ASCII and 1.24 ms
for geometric text, compared with 1.18 and 1.22 ms at `db3e2dd`. One damaged row fell from 0.04 to 0.03 ms for ASCII
and from 0.11 to 0.03 ms for geometric text. These are single-run component timings on one host, not visible frame
latency; full composition remains near baseline and the small ASCII incremental difference is within timing variation.

The native probe compared the frozen `db3e2dd` app with a clean candidate worktree in three alternating pairs. Each
scene ran in its own process with 60 measured inputs after three warmups, covering 180 samples per scene/version.
CPU is the median of three process user-plus-system percentages; GPU and presentation quantiles pool those 180 samples.
Every measured input had valid GPU-completion and target-presentation samples. Zero-timestamp callbacks outside the
target samples remained counted as such and were not treated as fast measurements.

| Scene | Baseline CPU | Candidate CPU | GPU p95 before | GPU p95 after | Presentation p95 before | Presentation p95 after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Single typing | 11.63% | 11.13% | 13.74 ms | 13.07 ms | 45.79 ms | 40.19 ms |
| ASCII streams + typing | 23.41% | 21.69% | 11.10 ms | 10.97 ms | 42.08 ms | 39.40 ms |
| Box streams + typing | 21.57% | 21.45% | 10.52 ms | 10.80 ms | 39.97 ms | 35.84 ms |

Candidate CPU was lower in seven of nine pairs, with median reductions of 4.3%, 7.4% and 0.6% respectively. Presentation
p95 improved in eight of nine pairs and in every aggregate scene, while geometric GPU-completion p95 increased slightly.
These short local runs support the targeted improvement but do not establish a universal latency win or statistical
significance. Presentation is a drawable timestamp for a target or later revision, not physical key-to-photon time;
process CPU excludes producer children and WindowServer.

The canonical `scripts/verify.sh` gate passed, including 474 Swift tests with six opt-in skips and 715 web tests with
two skips. Chromium and WebKit passed 30 browser tests; the existing local Firefox profile-folder startup failure
triggered its configured skip. Installer, release-tooling, ABI, provenance, commit-message and public-file checks passed.


## Host notification, visibility lifecycle, and fitted/decoration atlas

A November 20 pass targeted remaining host overhead, renderer coverage and benchmark attribution rather than
further VT parser micro-optimization. No ABI operation, request/response field, or schema semantic changed.

1. **Conditional input revision/wake.** Accepted input now returns whether it changed host-visible state. It bumps
   the revision and notifies the host only when input snaps the viewport back from scrollback or marks a previously
   clean prompt dirty; repeated typing no longer produces a no-op snapshot wake. Blocked input records audit evidence,
   invalidates the snapshot revision, and notifies the host; validation and transport failures do not add a spurious
   host wake.
2. **Notification-first live polling.** A live PTY pane with a valid `notify_fd` no longer starts display-rate polling
   merely because output or typing recently occurred. The display link remains available for animation ticks and
   sessions without a notification descriptor, while the 1 Hz safety timer still recovers a missed wake.
3. **Hidden-pane raster suspension.** Background-tab, hidden, occluded and minimized panes stop rasterizing. The
   transition releases retained window-sized bitmap/Metal resources, sets unknown damage, and prevents late raster
   completions from re-retaining pixels. Restoring visibility redraws the latest snapshot in full.
4. **Schema-4 native probe attribution.** Metal draw-start, commit, GPU-completion and presentation events carry the
   terminal revision plus a monotonic submitted-draw ID. Draw phases must match the exact GPU frame; presentation
   remains independently correlated. Forced-software controls use successful software raster completion—not
   `rasterReady`—as their terminal phase and carry only the snapshot revision. The probe records renderer-stable
   ASCII, narrow-Unicode, decorated and mixed-Unicode scenes, rechecks renderer health after the measured interval,
   and classifies logical upload payload by resource.
5. **Fitted narrow text and single-decoration atlas.** The Metal text path now supports narrow, standalone,
   monochrome single-scalar non-ASCII text, single underlines, and strikethrough. Fitted masks use the same
   CoreText font, line, placement and clipping rules as the CPU rasterizer; single decorations are rendered from
   color-independent coverage strips using the same CPU stroke routines. Color-font results, wide cells, multi-scalar
   or emoji clusters, combining/ZWJ/regional-indicator text, complex underline styles, IME, images and fractional
   geometry still fail closed to the software reference without polluting atlas counters.

### Measurements

Measured locally on Apple M3 Max / macOS 27.2.1 at pre-commit revision `a6e528c` using the pinned project toolchain.
Each scene used 30 measured inputs after three warmups. These runs compare two renderer modes of the same candidate
binary; they are not a before/after comparison against the unmodified parent. The Metal column is the normal GPU text
path. The software column forces the CPU rasterizer through `AKITTY_NATIVE_PROBE_FORCE_SOFTWARE=1`; its terminal phase
is successful raster completion, so it is not comparable with Metal GPU completion or presentation. CPU is process
user-plus-system percentage and excludes producer children and WindowServer.

| Scene | Metal CPU | Software CPU | CPU reduction | Metal terminal p50/p95 ms | Software terminal p50/p95 ms | Metal presentation p50/p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Plain ASCII typing | 5.03% | 18.31% | 72.5% | 8.19 / 11.25 | 10.86 / 11.78 | 22.31 / 31.70 |
| Narrow non-ASCII typing | 4.89% | 18.75% | 73.9% | 7.36 / 10.39 | 11.87 / 13.03 | 21.55 / 24.60 |
| Single-underline narrow text | 4.77% | 18.78% | 74.6% | 6.46 / 10.70 | 11.83 / 12.76 | 21.89 / 28.96 |
| Mixed CJK/emoji typing | 15.67% | 17.74% | 11.7% | 13.80 / 14.73 | 10.29 / 13.31 | 30.01 / 35.41 |

All four Metal scenes recorded 30 changed snapshots and 30 raster builds for their 30 measured inputs. The narrow and
decorated scenes uploaded only GPU text instance rows, while mixed CJK/emoji remained on the bitmap path and uploaded
approximately 588 MB of logical resource-update payload for the measured window. These are synthetic
input-to-callback measurements, not physical key-to-photon latency. For historical context only, the older
rejected-scroll record used a different scene seed, 60 inputs and an earlier binary; it recorded 814 snapshot builds,
including 716 unchanged, for its single-typing scene.

Raw records:

- [`native-fitted-decoration-atlas-2026-11-20.json`](../benchmarks/results/native-fitted-decoration-atlas-2026-11-20.json)
- [`native-fitted-decoration-software-control-2026-11-20.json`](../benchmarks/results/native-fitted-decoration-software-control-2026-11-20.json)

### Correctness and stability qualification

The atlas additions are protected by pixel-equivalence comparisons against `GridRasterizer` at 1x, 2x and 3x for
accented Latin/Greek/symbol text, blank NBSP, descenders, fitted glyphs, single underline/strikethrough, custom
underline colour, geometry, cursor overlap and scrolled rows. The worst channel difference remains within the existing
2/255 tolerance. Unsupported color-font, emoji, regional-indicator, ZWJ, combining and complex-decoration content
must fall back without changing atlas entries or resets.

The Rust lifecycle stress now samples descriptors, threads and RSS after repeated concurrent PTY creation, resize,
output, expiry, exit and cleanup; resources must settle. The Swift lifecycle stress now runs the same repeated
open/close path against real Metal as well as software, including hide/restore raster suspension. An opt-in manual
sleep/wake test is provided through `AKITTY_SLEEP_WAKE_MANUAL=1`; ordinary CI skips it because automated system sleep
requires host-level authorization and physical wake validation.

The canonical `scripts/verify.sh` gate passed locally after these changes, including the native trace regressions,
Rust workspace tests/clippy, TypeScript, ABI, WASM provenance, release tooling, installer, public-file and commit-message
checks, and 485 Swift tests with seven opt-in skips. Chromium and WebKit browser tests passed; the existing local
Firefox profile-folder startup issue triggered its configured skip. These native runs establish renderer and host
component improvements only. Physical key-to-photon latency, multi-day memory plateaus, real sleep/wake reliability
and broad external terminal comparisons remain separate qualification work.

## Wide-cell CJK atlas

### Change

Eligibility is per frame and all-or-nothing, so before this pass a single wide cell anywhere on screen
sent the whole frame to the CPU rasterizer. That made CJK the dominant remaining cost: the mixed
CJK/emoji scene measured 15.67% process CPU against 4.77-5.03% for the scenes the atlas could serve,
and uploaded a full-window bitmap every frame.

1. **Wide monochrome single-scalar cells are atlas-eligible.** A two-column cell is fitted into a box
   twice as wide and centred in it, mirroring the `centre: item.columns == 2` the CPU rasterizer passes
   to `GlyphFonts.placement`. Ideographs, kana, hangul and fullwidth punctuation and forms now draw from
   the atlas. Width is decided *before* the geometric and printable-ASCII tests: a wide box, block or
   braille scalar must stay on the CPU path because its `CellGlyphs` tile is one column wide and the
   instance would stretch it across two.
2. **Decorations on wide cells stay on the CPU path.** A wide decoration quad spans two columns and
   overdraws the spacer — a blend the atlas has not been qualified for. This is checked before the
   blank-text return, because an SGR-8 invisible wide lead carries no glyph but still carries its
   underline or strikethrough.
3. **Glyph keys are canonical-equivalence safe.** Swift compares and hashes strings canonically, so
   `"\u{FA10}" == "\u{585A}"` is true while CoreText draws different ink for each. The atlas mask key
   and the CoreText analysis key now carry the scalar, and the CPU rasterizer's `GlyphKey` hashes and
   compares by UTF-16 code unit, so both paths resolve the same glyph. Fitted mask keys also carry the
   column count, since one column left-aligns and may shrink the ink while two columns centre it at
   full size. Colour stays in the key: measured on this machine, alpha coverage depends on the
   foreground colour at 1x (worst 125/255 across colours) and 2x (worst 142/255), and is independent
   only at 3x.
4. **The analysis cache freezes instead of bricking.** At its cap it stops taking new residents rather
   than refusing the glyph — which pinned every later unseen glyph to the software rasterizer for the
   rest of the epoch, reachable with a CJK repertoire — or clearing itself, which oscillates once the
   working set exceeds the cap.
5. **Suspension recovers on probation.** After `suspensionRetryFrames` (600) refused frames a suspended
   composer is allowed one rebuild, so a repertoire that outgrew the atlas and then shrank recovers on
   its own instead of waiting for a resize, font or theme change. A truecolor storm still costs at most
   one wasted rebuild per interval, and the interval counts from the moment of standing down.
6. **Geometry refuses a cell too large for the atlas**, so an oversized cell cannot grow the atlas and
   burn a rebuild before allocation fails.
7. **A renderer-stable CJK scene** (`single-cjk-typing`): ideographs, hangul and fullwidth punctuation
   and forms in three truecolor foregrounds, with no emoji, combining mark or cluster.

Colour emoji are unchanged and structurally out of reach: the atlas stores alpha coverage only, so a
colour glyph needs a second RGBA tile page, a shader change and cluster-based rather than cell-based
composition. That is a separate pass.

### Measurements

Measured locally on Apple M3 Max / macOS 27.2.1 at revision `d0d97f2` plus these changes, using the
pinned project toolchain and a release probe. Each scene used 30 measured inputs after three warmups.
As before, these compare two renderer modes of the same candidate binary, not a before/after against
the unmodified parent. The software column forces the CPU rasterizer through
`AKITTY_NATIVE_PROBE_FORCE_SOFTWARE=1` and is a fair proxy for what a CJK frame cost before this
change, because such a frame took that same whole-frame CPU path; its terminal phase is successful
raster completion, so it is not comparable with Metal GPU completion or presentation. CPU is process
user-plus-system percentage and excludes producer children and WindowServer.

| Scene | Metal CPU | Software CPU | CPU reduction | Metal terminal p50/p95 ms | Software terminal p50/p95 ms | Metal presentation p50/p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Plain ASCII typing | 4.55% | 16.32% | 72.1% | 7.36 / 10.95 | 9.93 / 11.64 | 27.27 / 43.05 |
| Narrow non-ASCII typing | 5.15% | 18.45% | 72.1% | 7.52 / 11.98 | 11.64 / 12.30 | 30.51 / 44.70 |
| Single-underline narrow text | 4.98% | 19.04% | 73.9% | 6.39 / 11.02 | 11.86 / 13.08 | 27.22 / 42.58 |
| Wide CJK typing | 4.92% | 18.49% | 73.4% | 6.52 / 10.68 | 12.47 / 13.83 | 28.20 / 39.03 |
| Mixed CJK/emoji typing | 15.07% | 17.24% | 12.6% | 13.40 / 15.02 | 11.76 / 12.97 | 33.81 / 48.22 |

Wide CJK typing joins the atlas regime: 4.92% against 4.55-5.15% for the scenes the atlas already
served, and 73.4% below its own software control. All four atlas scenes recorded 30 changed snapshots
and 30 raster builds for 30 measured inputs and uploaded only GPU text instance rows (42,831,360 bytes
for the window), where the CPU-fallback mixed scene uploaded 587,520,000 bytes of bitmap. Mixed
CJK/emoji is unchanged at 15.07% and 12.6%, which is run-to-run noise rather than a gain: one colour
glyph on screen still refuses the frame. Presentation values in this run sit above the previous
record's for every scene, including the ASCII control, so they carry run-to-run machine variation and
support no latency claim. These are synthetic input-to-callback measurements, not physical
key-to-photon latency.

Capacity is the remaining constraint, and it is measured rather than assumed. At an 8x18 pt cell a wide
mask is at most 36x40 device pixels at 2x and 52x58 at 3x, so the 4 MiB R8 texture holds roughly 2,600
wide entries at 2x and 1,300 at 3x after shelf waste — the texture area binds before the 4,096 entry
cap at both, and only at 1x does the cap bind first. Because colour is part of the key, a screen using
three foregrounds needs three times the entries. A static screen fits comfortably; scrolling a log
whose repertoire exceeds capacity exhausts the atlas, spends its two rebuilds and stands down — now
recovering on probation once the repertoire shrinks. Long CJK log scrolling at 3x with many colours is
therefore expected to spend time on the CPU path, which is what it did before this pass.

Raw records:

- [`native-wide-cjk-atlas-2026-11-20.json`](../benchmarks/results/native-wide-cjk-atlas-2026-11-20.json)
- [`native-wide-cjk-software-control-2026-11-20.json`](../benchmarks/results/native-wide-cjk-software-control-2026-11-20.json)

### Correctness and stability qualification

At the time of this CJK measurement, the composer iterated raw cells. It rejected
every ZWJ-terminated lead and regional indicator, so `GlyphClusters.merge` could
never join cells on an eligible frame. A debug assertion checked that every wide
cell occupied two columns and that merging preserved every cell. The later
[joined emoji change](#joined-emoji-and-combining-accents-in-the-metal-atlas)
gave both renderers the same traversal for cross-cell joins.

The core side was verified against source and against the shared engine: `Cell::spacer()` writes a
blank, clears the width field and inherits the lead's presentation; the emitter appends no text for a
zero-width cell, sets the wide attribute only for width 2, and never omits a spacer (the blank-cell
omission requires width 1); box, block and braille scalars are single-column because the core treats
East Asian Ambiguous as 1; a width-2 lead cannot land in the final column; and a real headless session
confirms the lead-plus-blank-spacer shape.

Pixel equivalence against `GridRasterizer` holds at 1x, 2x and 3x within the existing 2/255 worst-channel
tolerance for ideographs, hangul, fullwidth punctuation and forms, ink below the baseline, an
ideographic space whose ink is empty, narrow text directly beside a wide cell, ambiguous-width scalars
marked wide, all four font faces and three foreground colours. A separate case runs a 36 pt face in an
8x18 cell so the ink must shrink, exercising the two-column scale factor, the overflow slides and the
mask clamp that a 13 pt face never reaches. Wide fills, selection and search highlights are
byte-identical, since solid quads carry no antialiasing. The contract is the established tolerance, not
bit equality: the atlas rasterises into a transparent mask-sized context while the CPU draws onto an
already-painted frame, and that destination difference leaves a small residual today for narrow fitted
text as well.

Also covered: one and two columns of the same scalar produce distinct entries in both insertion orders;
canonically equivalent ideographs produce different coverage rather than sharing a mask; a full
analysis cache still analyses a later glyph; a damaged row of wide cells re-encodes only that row and
matches a full encode of the same snapshot; a static CJK screen uploads nothing and allocates exactly
one mask per glyph after warmup; a ZWJ-led frame is refused without growing the atlas; unsupported
column counts are rejected rather than clamped; and suspension recovers within one probation interval.

At this stage ZWJ and regional-indicator clusters, combining sequences, wide geometric glyphs,
decorations on wide cells and fractional geometry all fell back without changing atlas entries
or reset counts. The next section covers single-cell colour clusters.

## Colour emoji from a second atlas page

Until this pass a single emoji cell forced its whole frame onto the CPU rasterizer: the atlas stored
alpha coverage only, so any cell whose resolved font was a colour face was refused. Because
eligibility is per frame, one `😀` in a build log kept every row of that pane on the software path.

- **Single-cell colour clusters.** The first colour atlas accepted up to eight scalars containing
  an emoji-presentation scalar, a variation selector, a skin-tone modifier or a combining enclosing
  keycap. A ZWJ or regional indicator anywhere in a cell sent the entire frame to software. That
  kept the raw-cell loop safe even when a follower would have qualified on its own. Support for
  [clusters spanning multiple cells](#joined-emoji-and-combining-accents-in-the-metal-atlas) came later.
- **One extra page, not a new pipeline.** A second `bgra8Unorm` texture of the same bounded 2048 side
  holds whole-cell-box tiles, allocated only for a frame that reports it may sample the page and
  dropped on any atlas reset, so an emoji-free epoch never pays 16 MiB. It rides the existing text draw call and pipeline: the instance's alpha is set
  negative to select the page in the vertex shader, `abs()` restores the real alpha for the
  translucent block cursor, and the coverage atlas stays bound at `texture(1)` when no colour page
  exists so the fragment shader's second texture is always valid. Tiles are premultiplied BGRA, which
  matches both the pixel format and the pipeline's `.one` / `.oneMinusSourceAlpha` blend.
- **The tile shares the mask's transform.** Coverage and colour rasterisation were folded into one
  `rasterizeWindow(line:ink:fg:geometry:columns:dx:dy:width:height:)`; the fitted path crops it to the
  ink box and keeps the alpha byte, the colour path takes the full cell box and keeps all four. Same
  `GlyphFonts.placement`, same clip, same backing scale — which is what makes a tile land where the
  equivalent mask would, at 1x, 2x and 3x.
- **Keys and bounds.** Tiles are keyed by style, scalar array, column count and foreground colour.
  Scalars rather than a `String` for the same canonical-equivalence reason the fitted path uses, and
  the foreground because a COLR palette may reference current colour even though `sbix` ignores it.
  The colour page has its own shelf cursor and a 4096-entry cap; either page filling sets one
  `exhausted` flag and both are reset together, because a reset invalidates every row's UVs either
  way, so there is nothing to gain by tracking them separately.

### Measurements

`scripts/benchmark-native.sh`, 30 samples per scene, single pane, release build, schema 4. The
`single-unicode-typing` payload is `漢字 emoji 😀` per line; the other four single-pane scenes carry no
emoji. Control is the same probe binary with `AKITTY_NATIVE_PROBE_FORCE_SOFTWARE=1`, which measures
18.6-19.3% process CPU on all five.

| scene | process CPU %, before → after | median event→commit ms, before → after |
| --- | --- | --- |
| `single-unicode-typing` | 15.1 → **4.7** | 12.67 → **6.15** |
| `single-typing` | 4.5 → 4.4 | 6.53 → 5.94 |
| `single-narrow-typing` | 5.2 → 4.8 | 6.59 → 7.28 |
| `single-decorated-typing` | 5.0 → 4.6 | 5.78 → 6.03 |
| `single-cjk-typing` | 4.9 → 5.1 | 5.52 → **4.94** |

The emoji scene drops into the same CPU band as the ASCII scenes and its median event-to-commit halves.
The four emoji-free scenes are flat: a repeat run of one probe binary moved the commit median by up to
1.1 ms and CPU by up to 0.4 points, so only the emoji scene's change is outside run-to-run noise.

The "before" column is `native-wide-cjk-atlas-2026-11-20.json`, whose probe binary hash differs, so this
is a scene-to-scene comparison on one machine rather than a single-binary A/B. That caveat mattered: the
first implementation of this change *did* regress `single-cjk-typing` (commit median 5.52 → 7.50 ms),
and an external review found the cause. Widening the analysis cache key from one scalar to `[UInt32]`
made every fitted cell — that is, every CJK cell — allocate a heap array per lookup, thousands of times
a frame. Splitting the key into `.one(scalar)` and `.many(scalars)` and building it from a single
non-allocating iterator pass put CJK back at 4.94 ms, below its own baseline. The lesson is that the
benchmark's "flat within noise" reading was not flat at all, and CPU% alone did not show it.

The four-pane `four-unicode-*` scenes were not re-measured in this pass. Their payload carries `👩🏽‍💻` and
`e\u{0301}`, which this atlas still refused, so those scenes stayed on the CPU path.
[Later measurements](#joined-emoji-and-combining-accents-in-the-metal-atlas) cover the same mixes after the
atlas accepted eligible joins and a single combining accent.

Records: `benchmarks/results/colour-emoji-atlas-2026-11-20.json` and
`colour-emoji-software-control-2026-11-20.json` (shared `probe_binary_sha256`, schema 4).

### Review-driven corrections

Eight external reviewers read the change (grok, muse, codex, agy, kimi, qwen4-max, glm-5.3 and
claude-opus-5-5). None found a reachable wrong-pixel bug; the pixel contract and the raw-cell invariant
held under all of them. What did come out of the review:

- **A CJK hot-path regression this change introduced, and then fixed.** The first version widened the
  analysis cache key from one scalar to `[UInt32]`, which made every fitted cell — that is, every CJK
  cell — allocate a heap array per lookup, thousands of times a frame. `single-cjk-typing` commit median
  went 5.52 → 7.50 ms while its process CPU stayed flat, so the benchmark's headline metric hid it.
  Splitting the key into `.one(scalar)` / `.many(scalars)` and building it from a single non-allocating
  iterator pass put CJK at 4.94 ms, below its own baseline.
- **The colour page is allocated from the frame, not from what happens to be resident.** It was first
  recreated on every atlas reset whenever one already existed, so a pane that had shown one emoji paid
  16 MiB per resize frame even with an emoji-free screen. `TextFrame.usesColourPage` now drives it, the
  reset branch drops the page, and allocation happens before any upload.
- **The ink box is standardised once, in `analyse`.** Extracting the shared rasterizer had left
  `rasterizeFitted` standardising its own copy while `rasterizeColour` passed the raw rect, so a font
  reporting a negative extent would have placed the tile differently from the mask. `rasterizeWindow`
  also fails closed on a non-finite placement instead of caching an all-zero tile that would hide a
  glyph for the rest of the epoch.
- **The scalar bound is enforced at every CoreText boundary, not only in eligibility.** `colourCluster`
  already counted at most eight scalars, but a stale eligibility certificate could still route a longer
  cell to the shaper; `fittedAnalysis`, `rasterize(text:)` and `colourEntry`'s key all refuse past the cap.
- **A proposed fix was rejected after a second reviewer disproved its premise.** One review reported that
  a failed build attempt "leaks" the tiles it packed, and that resetting the atlas there would stop a
  later frame uploading them. It would not: `pending` only ever holds uploads for entries that exist,
  `recoveryPending` forces a full re-encode that draws exactly what is cached, and those coordinates were
  never written before, so republishing them is idempotent. Resetting instead would have turned every
  repeated build failure — a cell whose `fg` is not three bytes, reachable through the keyed decoder —
  into a cold CoreText re-rasterisation of the whole grid per frame. The entries are kept and the
  reasoning is now recorded at the refusal site.
- **The `mode` interpolant is `[[flat]]`,** so the 0/1/2 band is structural rather than relying on all
  four corners of a quad emitting the same value and the thresholds sitting 0.5 away.
- **The release test now covers the colour page.** It rendered pure ASCII, so `textColourAtlas` was nil
  throughout and its `hasTextResources` assertion was vacuous with respect to 16 MiB.

Two resource items were left open at this pass. Atlas pages were reallocated on every reset; the
presenter now reuses an idle page and keeps at most four retired pages for a reset that arrives while
a frame is on the GPU. `compose(deferPublication:)` still defaults to the value production never uses.
That default is recorded under [known limitations](ARCHITECTURE.md#known-limitations).

### Coverage

`MetalTextRenderingTests` grew from 58 cases to 66. The Swift suite at that point passed 515 tests.

Pixel equivalence against `GridRasterizer` at 1x, 2x and 3x for single-scalar emoji, VS16-promoted text
scalars (`❤️`, `⚠️`, `✅`, `☑️`), skin-tone modifiers, keycap sequences, a combining mark on an emoji
base, a subdivision tag flag (`🏴󠁧󠁢󠁥󠁮󠁧󠁿`), a decorated colour cell, narrow and wide, beside ASCII and
beside wide CJK, in all four faces — within the established 2/255 worst-channel and 95% identical-pixel
contract. A second case fills the whole 40x12 grid with colour clusters, because on a sparse screen the
identical-pixel fraction mostly measures background and a wrong channel order, a flipped tile or a
one-cell offset would all pass.

The original tests covered tile packing, disjointness, zero uploads on warm frames and
re-uploading every tile after a layout change. Emoji-free screens allocated no colour page.
At that stage ZWJ sequences, flags and oversized clusters were refused without growing either
page or spending a reset. Tests also covered all four cursor styles over narrow and wide tiles,
translated rows against a full re-encode, bounded rebuilds under a stream of distinct clusters
and releasing and recreating the 16 MiB page.

`testJoinableLeadsAlwaysRequireClusterValidation` checks seven ZWJ leads and all
26 regional indicators. In each case the software renderer joins the pair, and
classifying the lead alone still refuses it. A later pass draws a validated
two-column join on the atlas. The test still requires that validation before
the lead can be accepted.

## Bitmap texture reuse and backing-scale changes

The native probe first measured four-pane Unicode scrolling and typing, plus a
single-pane typing control. A four-second stack sample found CoreText drawing
on the background raster queues. The first experiment removed temporary glyph
arrays and repeated drawing setup. Across three alternating runs per version,
scroll presentation p95 was 31.72 ms before and 32.18 ms after, and median
process CPU was 35.03% and 39.00%. Single-pane CPU also varied across runs.
The experiment was removed after it failed to show a repeatable improvement.

The retained change reuses the same-sized bitmap texture for a full upload
when no submitted GPU frame can sample it. An in-flight frame or a change in
dimensions still requires a replacement texture. The offscreen Metal test
checks texture identity and exact pixels while idle and with a held command.
The backing-scale regression changes the scale between raster completion and
publication, keeping the window size in points fixed. Metal and software both
discard the old-scale frame and publish its replacement.

On an Apple M5 Max at 2x, the `four-unicode-scroll` scene produced 511–513
background bitmap uploads per 60-input baseline run. Every upload used the
replacement path. The final candidate had 511 uploads and zero replacements.
It copied approximately the same 2.5 GB of logical bitmap payload over the
measurement window. Baseline presentation p95 pooled across three runs was
31.72 ms, versus 32.43 ms for the final candidate's one complete 60-input run.
Process CPU was 35.03% at the baseline median and 35.08% in the candidate run.
These results quantify texture reuse. App-wide speed and physical key-to-paint
latency require separate measurements.

## Native scrolling, cell decoding and Metal uploads

On 2026-12-14 we compared `74a2bef` with the native snapshot and rendering
changes on an Apple M5 Max running macOS 27.2.1. Both builds used Rust 1.100.1
with ThinLTO and Swift 6.4.2 in release mode. The
[measurements](../benchmarks/results/native-snapshot-metal-2026-12-14.json)
include source and binary hashes and results for each run.

A separate ARM64 parser experiment compared handwritten assembly with Rust
NEON intrinsics. The median paired throughput difference was below 1% in
each of the six engine workloads across 24 runs. We kept the existing ASCII
scanner and measured the work between terminal input and the Metal draw.

The core now checks a moved row's identity, generation and appearance before
reusing its hash. Selection, search and image placeholders require extra
checks. A single Unicode scalar fits inline in the snapshot. Swift remembers
repeated colours, classifies printable ASCII once and reads rows as slices.
The presenter updates the occupied part of a text row, clearing any quads
left by a longer row. A frame in flight still gets a complete replacement
buffer.

| Release workload | Before | After |
| --- | ---: | ---: |
| C ABI, 120×40, scroll one ASCII line | 28.94 µs | 4.69 µs |
| C ABI, 120×40, scroll eight mixed Unicode lines | 44.19 µs | 20.42 µs |
| Swift snapshot and merge, 200×50, scroll one line | 0.21 ms | 0.16 ms |
| Warm atlas composition for the same scroll | 0.09 ms | 0.06 ms |
| Full binary snapshot and decode, 200×50 styled cells | 0.795 ms | 0.630 ms |
| Full binary snapshot and decode, 400×80 styled cells | 2.455 ms | 2.000 ms |

The C ABI values are medians of 12 alternating run medians. Each run timed
150 calls to `akitty_request_v1` after ten warmups, excluding feed, result
inspection and buffer release. The measured response bytes matched in every
pair. Separately, 100,000 seeded snapshot requests matched the baseline
with row-hash reuse disabled. A targeted selection case exposed a stale
highlight in the original cached path when a scroll region added history.
The new regression compares incremental output with a full repaint.

Swift results are medians across eight alternating pairs. Run
`HotpathProbe/testScrollProbe` with `AKITTY_HOTPATH_PROBE=1` for 200-frame
means and `CellTransportPerf` with `AKITTY_PERF=1` for 50-call medians.
Use `swift test --package-path macos -c release --filter <test>` with
`AKITTY_RUST_LIB_DIR` pointing at the release static library directory.

### AppKit measurements

We ran four alternating pairs per scene with the same schema-4 harness on
both builds. The harness now sets the two sound preferences directly since
`silentMode` was removed. Each process ran one scene with three warmups and
60 measured inputs in a 1360×900 point window at 2×. To repeat a scene,
set `AKITTY_NATIVE_PROBE_SCENES` to its name and run
`bash scripts/benchmark-native.sh OUTPUT.json 60` with a fresh output path.

| Scene | Process CPU before → after | Dispatch to presentation p95 before → after |
| --- | ---: | ---: |
| `single-typing` | 3.88% → 3.75% | 34.22 → 34.21 ms |
| `single-cjk-typing` | 4.37% → 4.04% | 34.42 → 34.10 ms |
| `four-ascii-typing` | 17.75% → 16.94% | 33.26 → 33.22 ms |
| `four-ascii-burst` | 24.51% → 21.66% | 33.21 → 33.20 ms |
| `four-unicode-scroll` | 42.33% → 43.13% | 32.38 → 31.33 ms |

CPU is the median process percentage across four runs. Presentation p95
pools 240 inputs per version and scene. The probe discarded nonpositive
timestamps and matched every measured input to a valid presentation.
The typing results show little change in presentation latency. The probe
starts at synthetic event dispatch and ends at the presentation callback.
Physical keyboard and display latency remain unmeasured.

For `single-typing`, mean logical Metal text payload fell from 1,427,712
to 34,032 bytes per update. Median time from raster readiness to handoff
fell from 0.205 to 0.074 ms. In `four-ascii-burst`, background panes wrote
50,112 bytes per update, down from 338,688. The Unicode scroll scene still
used bitmap uploads for its mixed emoji and combining text in background
panes. CPU increased in two of its four pairs and decreased in the other two.

Two follow-up checks used the same release objects. The one-row bitmap
probe rounds to 0.01 ms, so we timed 800 writes per run across 12 alternating
pairs. Median time was 22.67 µs before and 22.68 µs after. Replaying the
mixed Unicode producer text for 300 frames across ten pairs gave the same
final bitmap hash in every run. Median snapshot time fell from 44.06 to
36.96 µs while median software raster time moved from 1.482 to 1.489 ms.
These controls show no consistent CPU saving for mixed Unicode scrolling.

## Joined emoji and combining accents in the Metal atlas

On 2026-12-14 we compared `ff87d7c` with `58029bb` on an Apple M5 Max
running macOS 27.2.1. Both release probes used Swift 6.4.2 and the same
Rust 1.100.1 archive. The [paired results](../benchmarks/results/native-unicode-metal-2026-12-14.json)
include source and binary hashes and separate runs before and after the commit.

One unsupported cluster could send an entire pane to the bitmap rasterizer.
Metal and software rendering now share the same row traversal for flags
and joined emoji. The atlas also accepts a narrow letter with one supported
combining accent. The terminal assigns the same columns as before. Decorated
joins, joins over eight scalars and unsupported combining sequences still
use the bitmap path.

### Preparing a mixed Unicode pane

We replayed the native probe's mix of Japanese, Korean, emoji and accented
text on an 83×21 grid at 2×. Timing starts at the snapshot request and ends
after updating Metal resources. It excludes the producer, GPU execution and
presentation. We ran 10 pairs after a clean rebuild, alternating which version
went first. Each run warmed up for 30 frames and timed 200 more. The table
shows the median of the run medians.

| Lines per update | Before | After | Time saved |
| ---: | ---: | ---: | ---: |
| 4 | 1,740.69 µs | 97.10 µs | 94.4% |
| 32 | 1,746.29 µs | 185.23 µs | 89.4% |

Both loads used the atlas for all 200 measured frames, up from zero. Logical
resource updates fell from 4,896,000 to 26,400 bytes per frame. To reproduce
the pane measurements, use `HotpathProbe.swift` from `58029bb` on both
revisions. Run these commands in each checkout from the repository root.

```bash
source scripts/rust-toolchain.sh
export MACOSX_DEPLOYMENT_TARGET=27.2
cargo rustc --release --locked -p akitty-core --lib --crate-type staticlib
AKITTY_RUST_LIB_DIR="$PWD/target/release" AKITTY_HOTPATH_PROBE=1 \
  swift test --package-path macos -c release --filter HotpathProbe/testMixedUnicodeScrollProbe
```

### Process CPU with live PTYs

The mixed Unicode XCTest and the results JSON are in the repository. The
following PTY and ASCII checks used additional local QA tools. The PTY probe
attached real terminals to an offscreen AppKit window measuring 1360×900
points at 2×. The first pane received synthetic scroll events or numbered
lines. In four-pane scenes, three other PTYs each emitted one line every
8 ms, or eight lines per tick in burst mode. Each fresh process ran three
warmups and 60 measured inputs.

Process CPU is 100 times user plus system time divided by elapsed time,
excluding child processes. We calculate the relative change in each pair
before taking the median. This can differ from the change between the two
builds' independent CPU medians.

In the initial six pairs per scene, all 18 mixed Unicode pairs used less
CPU. Median paired reductions ranged from 53% to 62% across the three
scenes. Time from input to Metal completion increased by 0.24–0.33 ms
at p95. The ASCII burst control used less CPU in five pairs. One pair
used 29% more CPU and the overall median rose from 15.05% to 16.38%.
Single-pane typing used less CPU in three of six pairs, with a median
paired change of -0.6%.

We repeated all five scenes in ten more pairs per scene, reversing the
starting order and rotating each scene through every slot with each build
first. The p95 column pools 600 inputs per build and scene from this repeat.

| Scene in repeat | Median process CPU | Median paired change | Pairs using less CPU | Input to Metal completion p95 |
| --- | ---: | ---: | ---: | ---: |
| `four-unicode-scroll` | 23.98% → 11.31% | -54.8% | 10/10 | 8.88 → 8.99 ms |
| `four-unicode-burst` | 23.87% → 10.24% | -58.0% | 10/10 | 8.92 → 8.75 ms |
| `four-unicode-typing` | 18.21% → 7.81% | -54.7% | 10/10 | 8.63 → 8.77 ms |
| `four-ascii-burst` | 11.20% → 10.37% | -8.9% | 8/10 | 8.41 → 8.69 ms |
| `single-typing` | 2.29% → 2.09% | -6.1% | 7/10 | 5.12 → 4.84 ms |

All 30 mixed Unicode pairs in the repeat used less CPU. Completion p95
showed no consistent improvement. The controls varied in both directions.
One ASCII burst pair in the repeat used 106.8% more CPU on the new build.

A separate test replayed eight ASCII build log lines per update. Median
time from snapshot through resource update went from 103.25 to 104.60 µs
in 16 pairs of 400 frames, then from 107.90 to 107.79 µs in 32 more
pairs of 1,200 frames. Only 15 of the 32 longer pairs ran faster, so the
small slowdown in the first replay did not repeat consistently.

During the offscreen study we discarded two foreground attempts that lost
focus. The offscreen probe times the interval from `scrollWheel` or `send`
to the Metal command-buffer completion callback. The callback records
`CACurrentMediaTime()` before dispatching to the main thread.
`NativeInputTrace` matched the draw, commit and GPU frame identity for
all 3,600 initial inputs and all 6,000 repeat inputs. These timings exclude
display presentation and physical input latency.

### Foreground presentation timing

We rebuilt `ff87d7c` and `58029bb` from separate source archives with the
same Rust library and the same schema-4 AppKit probe. The probe measures
from synthetic scroll or text submission to the Metal drawable's
`presentedTime`. This excludes physical keyboard and display response time.

We ran four pairs per scene. The baseline ran first in pairs 1 and 3.
Each run used a new process, three warmups and 60 measured inputs.
Two baseline attempts at the first Unicode burst pair lost focus. We
discarded both attempts and reran the pair. The table shows the baseline
followed by the new build. CPU uses the same calculation as the offscreen
test. Presentation percentiles use the nearest rank across 240 inputs
per scene and build. The two count columns show how often the new build
used less CPU or had a lower p95 within a pair.

| Scene | Median process CPU | Median paired change | Lower CPU | Presentation p50 | Presentation p95 | Lower p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `four-unicode-scroll` | 43.68% → 17.40% | -59.9% | 4/4 | 24.93 → 24.96 ms | 31.60 → 31.27 ms | 3/4 |
| `four-unicode-burst` | 45.18% → 22.30% | -50.7% | 4/4 | 29.38 → 29.49 ms | 33.24 → 33.22 ms | 1/4 |
| `four-unicode-typing` | 42.28% → 18.00% | -57.2% | 4/4 | 29.90 → 29.74 ms | 33.30 → 33.42 ms | 0/4 |
| `four-ascii-burst` | 21.77% → 21.50% | -1.2% | 2/4 | 30.06 → 29.85 ms | 33.25 → 33.38 ms | 1/4 |
| `single-typing` | 3.64% → 3.55% | -1.7% | 2/4 | 30.12 → 29.85 ms | 34.14 → 34.26 ms | 2/4 |

All 2,400 measured inputs matched their target revision and GPU frame at
presentation. The trace rejected 60 invalid presentation callbacks across
the 40 runs. Every measured input had a valid timestamp.

The new build used less CPU in all 12 Unicode pairs and in two of four
pairs for each control. The CPU savings did not translate into consistently
faster presentation. Pooled p95 fell by 0.33 ms for Unicode scrolling and
0.02 ms for bursts. Only one burst pair had a lower p95. Unicode typing
p95 rose in all four pairs, by 0.002 to 0.423 ms, with a pooled increase
of 0.12 ms. Both controls also had slightly higher pooled p95. Four pairs
on one M5 Max cannot establish whether the renderer caused these small
differences.

The [foreground results](../benchmarks/results/native-unicode-presentation-2026-12-14.json)
keep an earlier pilot separate. It completed one baseline-first pair with
30 inputs per scene and build. The reverse pair lost focus and was
excluded. In that pilot, presentation p95 rose from 30.37 to 31.48 ms
during Unicode scrolling and from 32.25 to 32.88 ms during bursts. With
only one pair, these differences cannot establish a regression.

To repeat a scene, use a new output path for each run and keep the probe
window focused. For example, run the following in each checkout.

```bash
AKITTY_NATIVE_PROBE_SCENES=four-unicode-scroll bash scripts/benchmark-native.sh OUTPUT.json 60
```

### Rendering checks

Across 3,285 frames at 1×, 2× and 3×, the largest RGB channel difference
from software was 2/255. Translated Metal rows matched a fresh Metal render
byte for byte. A separate 900-frame run switched between text and bitmap
rendering 600 times. A seeded comparison of 100,000 cell sequences matched
the original software merge output, including positions and raw UTF-8 text.

## Idle cost

The PTY worker wakes the host through a notification pipe whenever it advances
the model, so an idle pane does not poll on a timer; a 1 Hz safety tick
backstops a missed wake. Hidden panes (background tabs, occluded or minimized
windows, a hidden app) coalesce wakeups to 4 Hz and release their window-sized
bitmaps and Metal textures until shown again.

Measured on an Apple M5 Max (macOS 27.2, release build, idle zsh, 60-second
`top` samples): four windows used 0.10% CPU and about 34 context switches a
second, and eight used 0.21% and about 63, with almost no idle wakeups. Hiding
the app changed neither. Each pane adds about eight switches a second, which
matches the PTY worker's 250 ms idle poll for a silent child exit.

## AkiTTY 2.7.1 foreground checks

We built the [native pipeline probe](../scripts/benchmark-native.sh)
from the 2.7.0 (`a6ee743`) and 2.7.1 (`a967847`) tags with Xcode 27.3
on the same M3 Max. Each instrumented app used a 1360×900 point Metal
window at 2× scale, Menlo 13 pt and 512 lines of history. One pane held
168×44 cells. Four panes held 83×21 cells each. The [raw traces](../benchmarks/results/native-v2.7.1-2026-12-16.json)
include probe hashes, scene order and timing samples.
[Repeat the probe](../benchmarks/README.md#foreground-metal-timings).

We ran four pairs in eight fresh processes, alternating which version ran
first. Both probes in a pair ran the five scenes in the same order. Each
scene included three warmups and 60 synthetic inputs. Arrows show
2.7.0 → 2.7.1. CPU is the median of four process percentages. Paired
change is the median of four relative differences. Presentation p50
and p95 use nearest ranks across 240 inputs per scene and version.
Counts show how often 2.7.1 used less CPU or had a lower p95 in a pair.

| Scene | Process CPU (%) | Paired change | Lower CPU | Presentation p50 (ms) | Presentation p95 (ms) | Lower p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| single-typing | 5.87 → 5.96 | +3.62% | 2/4 | 29.56 → 28.70 | 35.34 → 33.83 | 2/4 |
| four-ascii-burst | 33.08 → 31.52 | −4.09% | 2/4 | 28.46 → 29.01 | 33.35 → 33.47 | 3/4 |
| four-unicode-scroll | 26.54 → 27.09 | +6.13% | 2/4 | 24.74 → 24.57 | 31.19 → 31.50 | 2/4 |
| four-unicode-burst | 28.42 → 33.50 | +19.03% | 1/4 | 28.73 → 28.98 | 33.32 → 33.37 | 2/4 |
| four-unicode-typing | 24.64 → 28.23 | +13.92% | 1/4 | 28.56 → 28.88 | 34.23 → 33.44 | 1/4 |

The largest CPU increases were in four-pane Unicode bursts (+19.03%)
and typing (+13.92%). CPU use rose in three of four pairs for both.
Single-pane typing p95 fell by 1.51 ms. Unicode typing p95 fell by
0.80 ms when we pooled inputs, although only one pair had a lower p95.
The p95 in the other three scenes rose by 0.05 to 0.31 ms. Presentation latency
varied across scenes and pairs.

The [input trace](../benchmarks/native-input-trace.swift) rejected 72
presentation callbacks with invalid timestamps. All 2,400 measured inputs
had a valid GPU completion time and presentation time. Four attempts to run
the third pair failed the focus or visibility check. The screen locked
during testing. We excluded all four attempts and kept the earlier pairs.
The measurements exclude physical keyboard and display response times.

## Post-2.7.0 foreground checks on Apple M3 Max

We built a [native probe](../scripts/benchmark-native.sh) from each of
`a6ee743` and `5ac17bc` with Xcode 27.3 on macOS 27.2.1. Both used a 1360×900 point
Metal window at 2× scale, Menlo 13 pt and 512 lines of history. A single
pane held 168×44 cells. Each of the four panes held 83×21 cells. The
[raw timings](../benchmarks/results/native-post-270-2026-12-15.json)
include the probe hashes, per-pane counts and scene order.

We ran four pairs in eight fresh processes. The 2.7.0 source ran first
in pairs 1 and 3. Each pair used the same scene order for both builds,
with three warmups and 60 timed inputs per scene. Each cell with an arrow
shows 2.7.0 → development. CPU is the median of four process percentages.
Paired change is the median of the four relative changes. Presentation
times use nearest ranks across 240 inputs per build and scene. The count
columns show how many pairs had lower CPU or p95 in the development build.

| Scene | Process CPU (%) | Paired change | Lower CPU | Presentation p50 (ms) | Presentation p95 (ms) | Lower p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| single-typing | 5.99 → 5.97 | +0.22% | 1/4 | 28.37 → 28.02 | 31.97 → 32.28 | 2/4 |
| four-ascii-burst | 28.91 → 27.07 | -5.70% | 3/4 | 27.28 → 27.30 | 31.21 → 30.96 | 2/4 |
| four-unicode-scroll | 25.61 → 23.92 | -7.17% | 4/4 | 23.59 → 22.78 | 29.66 → 28.95 | 3/4 |
| four-unicode-burst | 28.95 → 27.08 | -6.36% | 4/4 | 26.99 → 27.20 | 31.26 → 31.18 | 3/4 |
| four-unicode-typing | 26.28 → 24.59 | -6.77% | 4/4 | 27.50 → 27.13 | 31.24 → 31.25 | 2/4 |

Process CPU fell in all 12 paired Unicode comparisons. Presentation p95
fell by 0.71 ms for Unicode scrolling and rose by 0.31 ms for single-pane
typing. The other three changes were 0.25 ms or less in either direction.
These measurements show no consistent reduction in presentation latency.

The [input trace](../benchmarks/native-input-trace.swift) rejected
37 presentation callbacks with invalid timestamps. All 2,400 measured
inputs had a valid GPU completion and presentation time for their target
frames. No run lost focus. These timings start at synthetic input and
end at Metal presentation. They exclude physical input and display response.
