"""Recompute workspace presentation and throughput measurements from the checked-in traces."""
from datetime import datetime, timedelta
import json
import math
from pathlib import Path
from statistics import median
import unittest

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "benchmarks/results"


def performance_section(title):
    document = (ROOT / "docs/PERFORMANCE.md").read_text()
    return document.split(f"\n## {title}\n", 1)[1].split("\n## ", 1)[0]


class WorkspaceBenchmarks(unittest.TestCase):
    def test_paired_pty_and_headless_workloads(self):
        path = RESULTS / "workspace-core-2026-12-18.json"
        data = json.loads(path.read_bytes())
        text = performance_section("Workspace PTY and headless checks")
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        builds = ["baseline", "candidate"]
        for name in builds:
            build = data["builds"][name]
            self.assertRegex(build["git_commit"], r"^[0-9a-f]{40}$")
            self.assertIn(build["git_commit"][:7], text)
            for field in ("source", "native", "wasm", "pty"):
                self.assertRegex(build[f"{field}_sha256"], r"^[0-9a-f]{64}$")
        pty = ["ascii", "ansi", "unicode"]
        workloads = pty + ["long-lines", "alternate-screen", "synchronized-screen"]
        self.assertEqual(list(data["workloads"]), workloads)
        self.assertEqual(list(data["pty_bytes"]), pty)
        self.assertEqual((data["pty_samples"], data["configuration"]["samples"]), (11, 30))
        self.assertEqual((data["pty_warmup"], data["configuration"]["warmup"]), (3, 3))
        self.assertEqual(data["percentile_method"], "nearest-rank")
        runs = data["runs"]
        self.assertEqual([r["round"] for r in runs], [i // 2 + 1 for i in range(48)])
        self.assertEqual([r["build"] for r in runs], (builds + builds[::-1]) * 12)
        previous = None
        for run in runs:
            self.assertIs(run["state_agreement"], True)
            start, headless, end = [datetime.fromisoformat(run[key].replace("Z", "+00:00"))
                                    for key in ("start_utc", "headless_utc", "end_utc")]
            self.assertTrue(start <= headless < end + timedelta(seconds=1))
            if previous:
                self.assertLessEqual(previous, start)
            previous = end
            self.assertEqual(list(run["pty"]), pty)
            for engine in ("native", "wasm"):
                self.assertEqual(list(run[engine]), workloads)
        for engine in ("pty", "native", "wasm"):
            for workload in pty if engine == "pty" else workloads:
                for op in (["feed"] if engine == "pty" else ["feed", "resize_pair"]):
                    with self.subTest(engine=engine, workload=workload, op=op):
                        self.check_throughput(data, engine, workload, op, text)

    def check_throughput(self, data, engine, workload, op, text):
        scores = {"baseline": [], "candidate": []}
        size = (data["pty_bytes"][workload] if engine == "pty"
                else data["workloads"][workload]["bytes_per_sample"])
        for run in data["runs"]:
            series = run[engine][workload]
            samples = series if engine == "pty" else series[op]
            self.assertEqual(len(samples), 11 if engine == "pty" else 30)
            self.assertTrue(all(type(x) is int and x > 0 for x in samples))
            if engine == "pty":
                self.assertEqual(samples, sorted(samples))
            duration = sorted(samples)[math.ceil(len(samples) * 0.5) - 1]
            scores[run["build"]].append((size / 2**20 if op == "feed" else 1) * 1e9 / duration)
        a, b = scores["baseline"], scores["candidate"]
        changes = [100 * (y / x - 1) for x, y in zip(a, b)]
        ordered = sorted(changes)
        label = {"pty": "PTY", "native": "Native", "wasm": "WASM"}[engine]
        name = "resize" if op == "resize_pair" else "feed"
        row = (f"| {label} {name} | {workload} | {median(a):,.2f} | {median(b):,.2f} | {median(changes):+.2f}%"
               f" | {ordered[6]:+.2f} to {ordered[17]:+.2f} | {ordered[0]:+.2f} to {ordered[-1]:+.2f}"
               f" | {sum(value < -5 for value in changes)} |")
        self.assertIn(row, text)
        if (engine, workload, op) == ("native", "synchronized-screen", "feed"):
            self.assertIn(f"{-median(changes[:8]):.2f}% median loss", text)
            self.assertIn(f"of {-median(changes[8:]):.2f}%", text)
            for start, label in enumerate(("baseline", "candidate")):
                self.assertIn(f"−{-median(changes[start::2]):.2f}% {label} first", text)

    def test_presentation_samples_and_comparisons(self):
        path = RESULTS / "workspace-macos-2026-12-18.json"
        record = json.loads(path.read_bytes())
        text = performance_section("Persistent workspace presentation")
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        self.assertEqual(record["harness"], record["candidate"])
        for key in ["baseline", "candidate"]:
            self.assertRegex(record[key], r"^[0-9a-f]{40}$")
            self.assertIn(record[key][:7], text)
        runs = record["runs"]
        order = ["base", "single", "single", "base"] * 2 + ["grouped"] * 2 + ["base", "single", "grouped"]
        self.assertEqual([r["variant"] for r in runs], order)
        self.assertEqual([r["round"] for r in runs], [1, 1, 2, 2, 3, 3, 4, 4, 1, 2, 1, 1, 1])
        self.assertEqual([r["screen_index"] for r in runs], [0] * 10 + [1] * 3)
        self.assertTrue(all(a["start_utc"] < b["start_utc"] for a, b in zip(runs, runs[1:])))
        self.assertEqual(len({r["producer_sha256"] for r in runs}), 1)
        self.assertEqual(len({r["helper_sha256"] for r in runs}), 2)

        buckets = {}
        for run in runs:
            variant = run["variant"]
            hz = 30 if run["screen_index"] else 120
            for key in ["producer_sha256", "helper_sha256", "probe_sha256"]:
                self.assertRegex(run[key], r"^[0-9a-f]{64}$")
            self.assertEqual([r["scene"] for r in run["results"]], ["output", "input-under-output"])
            for index, scene in enumerate(run["results"]):
                with self.subTest(run=run["start_utc"], scene=scene["scene"]):
                    self.assertEqual((scene["mode_hz"], scene["builtin"]), (hz, hz == 120))
                    self.assertEqual((scene["window_points"], scene["backing_scale"]), ([1200, 800], 2))
                    self.assertEqual(scene["grids"], [[148, 23]] + [[35, 7]] * (8 * index))
                    groups = [8, 1] if variant == "grouped" else [1] * 9
                    self.assertEqual(scene["group_sizes"], groups if index else [1])
                    self.assertEqual(scene["background_interval_ms"], index * 8)
                    self.assertEqual(scene["background_lines_per_tick"], index * 8)
                    before, after = scene["background_revision_start"], scene["background_revision_end"]
                    self.assertEqual((len(before), len(after)), (index * 8, index * 8))
                    self.assertTrue(all(a < b for a, b in zip(before, after)))
                    for suffix in ["start", "end"]:
                        self.assertEqual(scene[f"notifications_at_{suffix}"], [variant != "base"] * (1 + 8 * index))
                    if variant != "base":
                        self.assertEqual(len(scene["updates"]), 1 + 8 * index)
                        for counts in scene["updates"]:
                            self.assertEqual(counts["failures"] + counts["fallbacks"] + counts["rejections"], 0)
                    self.check_samples(record["sample_columns"], scene, index)
                    key = (hz, variant, "Input" if index else "Output")
                    latencies = [scene["latency_ms"][f"p{q}"] for q in (50, 95, 99)]
                    cpu = [scene[f"{p}_cpu_percent"] for p in ["host", "daemon"]]
                    rss = sum(scene[f"{p}_rss_bytes"][-1] for p in ["host", "daemon"]) / 2**20
                    buckets.setdefault(key, []).append([*latencies, *cpu, rss])
        for (hz, variant, scene), rows in buckets.items():
            metrics = " | ".join(f"{median(col):.2f}" for col in zip(*rows))
            self.assertIn(f"| {hz} | {variant} | {scene} | {len(rows)} | {metrics} |", text)
        for scene in ("Output", "Input"):
            base = buckets[120, "base", scene]
            single = buckets[120, "single", scene]
            self.assertEqual((len(base), len(single)), (4, 4))
            drops = [100 * (1 - b[1] / a[1]) for a, b in zip(base, single)]
            self.assertIn(f"{min(drops):.1f}–{max(drops):.1f}%", text)
            cpu = [100 * (sum(b[3:5]) / sum(a[3:5]) - 1) for a, b in zip(base, single)]
            rss = [100 * (b[5] / a[5] - 1) for a, b in zip(base, single)]
            for deltas in (cpu, rss):
                self.assertIn(f"{median(deltas):+.1f}%".replace("-", "−"), text)
            for variant in ("single", "grouped"):
                self.assertTrue(all(r[1] <= (50 if scene == "Output" else 100)
                                    for r in buckets[120, variant, scene]))
        for variant in ("single", "grouped"):
            self.assertGreater(buckets[30, variant, "Output"][0][1], 50)

    def check_samples(self, fields, scene, index):
        self.assertEqual((scene["measured"], scene["missing_presentations"], scene["foreground_changes"]), (80, 0, 80))
        self.assertEqual(len(fields), len(set(fields)))
        self.assertTrue(all(len(r) == len(fields) for r in scene["samples"]))
        rows = [dict(zip(fields, r)) for r in scene["samples"]]
        self.assertEqual([r["sequence"] for r in rows], list(range(1, 84)))
        for key in ("revision", "frame"):
            self.assertTrue(all(a[key] < b[key] for a, b in zip(rows, rows[1:])))
        for i, r in enumerate(rows):
            self.assertIs(r["warmup"], i < 3)
            self.assertTrue(r["gap_ms"] > 0 if i else r["gap_ms"] is None)
            self.assertEqual(r["invalid_presentations"], 0)
            self.assertTrue(0 <= r["producer_ms"] <= r["snapshot_ms"] <= r["gpu_ms"])
            self.assertAlmostEqual(r["dispatch_to_presentation_ms"] - r["producer_ms"], r["output_to_presentation_ms"])
        expected = "dispatch_to_presentation_ms" if index else "output_to_presentation_ms"
        self.assertEqual(scene["latency_field"], expected)
        times = sorted(row[expected] for row in rows[3:])
        for q in (50, 95, 99):
            self.assertEqual(scene["latency_ms"][f"p{q}"], times[math.ceil(len(times) * q / 100) - 1])
        for process in ["host", "daemon"]:
            self.assertAlmostEqual(scene[f"{process}_cpu_percent"],
                                   100 * scene[f"{process}_cpu_seconds"] / scene["wall_seconds"])


if __name__ == "__main__":
    unittest.main()
