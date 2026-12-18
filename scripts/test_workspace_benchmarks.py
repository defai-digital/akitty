"""Recompute workspace presentation, throughput and resource measurements."""
from datetime import datetime, timedelta
import json
import math
from pathlib import Path
import runpy
from statistics import median
import unittest

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "benchmarks/results"
validate_report = runpy.run_path(str(ROOT / "scripts/check-workspace-resources.py"))["validate_report"]


def performance_section(title):
    document = (ROOT / "docs/PERFORMANCE.md").read_text()
    return document.split(f"\n## {title}\n", 1)[1].split("\n## ", 1)[0]


def resource_fixture():
    report = dict(schema=2, scope="hidden-workspace-resources", os="fixture", grid=[98, 20],
                  panes=8, panes_per_workspace=8, notification_streams=8, direct_notifications=8,
                  relays=1, lines_per_pane=1200, seconds=3, warmup_seconds=10,
                  helper_sha256="1" * 64, probe_sha256="2" * 64, producer_sha256="3" * 64)
    for phase in ("idle", "active"):
        rows = report[phase] = []
        for i in range(4):
            active = phase == "active"
            sample = dict(seconds=i, advancing=8 if active and i else 0, snapshots=8 * i if active else 0)
            for p, rate in zip(("host", "daemon", "relays", "producers"), (4, 3, 2, 1)):
                sample[p] = dict(cpu_seconds=(i * rate / 100 if active else 0),
                                 footprint_bytes=2**20, rss_bytes=(2 + i) * 2**20)
            rows.append(sample)
    return report


class WorkspaceResources(unittest.TestCase):
    def test_client_cpu_and_memory_are_reported_separately(self):
        report = resource_fixture()
        # Use elapsed endpoints, including fractional sampling delays.
        report["active"][-1]["seconds"] = 3.2
        summary = validate_report(report)
        self.assertEqual(summary["idle"]["cpu_percent"], 0)
        active = summary["active"]
        self.assertAlmostEqual(active["cpu_percent"], 27 / 3.2)
        self.assertAlmostEqual(active["cpu_by_process"]["producers"], 3 / 3.2)
        self.assertEqual(active["footprint_mib"], 3)
        self.assertEqual(active["rss_mib"], 10.5)
        self.assertEqual(active["producer_rss_mib"], 3.5)
        self.assertAlmostEqual(active["snapshots_per_second_per_pane"], 3 / 3.2)

    def test_reject_mismatched_workloads_lost_panes_and_counter_resets(self):
        changes = [
            ("schema", 1), ("panes", 2), ("panes_per_workspace", 4), ("notification_streams", 1),
            ("direct_notifications", 4), ("relays", 9), ("lines_per_pane", 1199), ("producer_sha256", ""),
            ("active.0.advancing", 1), ("active.2.advancing", 7), ("idle.2.advancing", 1),
            ("active.2.seconds", 2.6), ("active.2.host.cpu_seconds", 0), ("idle.3.relays.cpu_seconds", float("nan")),
            ("active.2.daemon.footprint_bytes", 0), ("active.2.producers.rss_bytes", -1),
            ("active.2.snapshots", 1), ("idle.2.producers", None), ("active.3", None),
        ]
        for field, value in changes:
            with self.subTest(field=field):
                report = target = resource_fixture()
                *parents, leaf = [int(k) if k.isdigit() else k for k in field.split(".")]
                for key in parents:
                    target = target[key]
                if value is None:
                    del target[leaf]
                else:
                    target[leaf] = value
                with self.assertRaises(ValueError):
                    validate_report(report)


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
