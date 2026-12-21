"""Recompute workspace presentation, throughput and resource measurements."""
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import io
import json
import math
from operator import setitem
from pathlib import Path
import random
import runpy
from statistics import median
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "benchmarks/results"
validate_report = runpy.run_path(str(ROOT / "scripts/check-workspace-resources.py"))["validate_report"]
reporter = runpy.run_path(str(ROOT / "scripts/report-workspace-resources.py"))
compare = reporter["compare"]
frames = runpy.run_path(str(ROOT / "scripts/pair-workspace-frames.py"))


def performance_section(title):
    document = (ROOT / "docs/PERFORMANCE.md").read_text()
    return document.split(f"\n## {title}\n", 1)[1].split("\n## ", 1)[0]


def read_timestamp(value):
    # The system Python on macOS requires a numeric UTC offset.
    return datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)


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


def frame_fixture(early):
    step = frames["PERIOD"]
    trials = []
    for role in frames["order"](0):
        samples = []
        for i in range(29):
            start = (i + 1) * step
            queued = i * step + 3_000_000 if early else start + 10_000
            samples.append([0 if role == "poll" else queued, start - step // 2, start, start + 2_000_000, 33888])
        stamp = 1000 + len(trials)
        trials.append(dict(role=role, pair=1, samples=samples, hashes=[str(i) * 64 for i in range(8)],
                           elapsed_ns=1_003_000_000, daemon_start=[stamp, stamp],
                           before=[100, 120, 40, 10, 500_000, 200_000], after=[104, 122, 40, 10, 17_900_000, 6_000_000]))
    return dict(schema=1, panes=8, rate=29, warmup=20, rounds=1, seconds=1, early=early,
                counters=frames["COUNTERS"], columns=frames["COLUMNS"], trials=trials,
                helpers=dict(before="1" * 64, after="2" * 64, poll="3" * 64, repeat="1" * 64))


class FrameAnalysis(unittest.TestCase):
    def test_failure_keeps_samples_through_the_rejected_batch_and_stops(self):
        for early in (True, False):
            for warmup in (True, False):
                report = frame_fixture(early)
                samples = report["trials"][0]["samples"]
                calls = []

                def tick(origin, step, index):
                    calls.append((origin, step, index))
                    return samples[step]

                samples[2][1] = 3 * frames["PERIOD"]
                progress = {}
                with self.assertRaisesRegex(ValueError, "batch 3"):
                    frames["batches"](tick, 42, 5, True, early, progress, warmup=warmup)
                offset = 0 if warmup else frames["WARMUP"]
                self.assertEqual(calls, [(42, i, offset + i) for i in range(3)])
                self.assertEqual(progress["phase"], "warmup" if warmup else "measured")
                self.assertEqual(progress["samples"], samples[:3])

    def test_trial_keeps_the_original_failure_when_daemon_cleanup_times_out(self):
        for late in (True, False):
            report = frame_fixture(True)
            samples = report["trials"][0]["samples"]
            report["trials"] = []
            samples[2][1] = 3 * frames["PERIOD"]

            def tick(origin, step, index):
                if not late and step == 2:
                    raise RuntimeError("Missing notification")
                return samples[step]

            def fail(*args):
                frames["batches"](tick, 0, 5, True, True, args[-1])

            with tempfile.TemporaryDirectory() as folder:
                record = frames["record_trial"]
                with (patch.dict(record.__globals__, collect=fail), patch("subprocess.Popen") as launch,
                      patch("tempfile.TemporaryDirectory") as temporary):
                    temporary.return_value.__enter__.return_value = folder
                    daemon = launch.return_value
                    daemon.poll.return_value = None
                    daemon.wait.side_effect = [subprocess.TimeoutExpired("fixture", 5), 0]
                    with self.assertRaises(subprocess.TimeoutExpired):
                        record(report, Path(folder), "helper", "producer", "reader", 1, "before")
                    daemon.kill.assert_called_once()
                saved = json.loads((Path(folder) / "incomplete.json").read_bytes())
                failure = saved["incomplete"]
                self.assertEqual(failure["error"], "TimeoutExpired")
                self.assertEqual(failure["batch_error"], "ValueError" if late else "RuntimeError")
                self.assertEqual(failure["batch"], 3)
                self.assertEqual(failure["samples"], samples[:3 if late else 2])
                with self.assertRaisesRegex(ValueError, "incomplete comparison"):
                    frames["analyze"](saved)

    def test_trial_rejects_a_counter_reset_or_different_snapshot_before_recording_success(self):
        for change in ("counter", "screen"):
            report = frame_fixture(False)
            rejected = report["trials"][1]
            report["trials"] = report["trials"][:1]
            if change == "counter":
                rejected["after"][4] = 0
            else:
                rejected["hashes"][2] = "a" * 64
            with tempfile.TemporaryDirectory() as folder:
                output = Path(folder)
                helper = output / "helper"
                helper.write_bytes(b"fixture")
                report["helpers"]["after"] = sha256(helper.read_bytes()).hexdigest()
                record = frames["record_trial"]
                with patch.dict(record.__globals__, trial=lambda *args: rejected), self.assertRaises(ValueError):
                    record(report, output, helper, "producer", "reader", 1, "after")
                self.assertFalse((output / "1-after.json").exists())
                saved = json.loads((output / "incomplete.json").read_bytes())
                self.assertEqual(saved["trials"], report["trials"])
                self.assertEqual(saved["incomplete"]["rejected"], rejected)

    def test_cpu_includes_user_and_kernel_time_per_measured_snapshot(self):
        for early in (True, False):
            self.assertEqual(frames["analyze"](frame_fixture(early)),
                             dict(before=[100.0], after=[100.0], repeat=[100.0], poll=[100.0]))

    def test_rejects_incomplete_or_incomparable_trials(self):
        for case, edit in [
            ("marked incomplete", lambda r: r.update(incomplete={})),
            ("missing role", lambda r: r["trials"].pop()),
            ("wrong repeat", lambda r: r["helpers"].update(repeat="3" * 64)),
            ("same build", lambda r: r["helpers"].update(after="1" * 64)),
            ("trial order", lambda r: r["trials"].reverse()),
            ("sample count", lambda r: r["trials"][1]["samples"].pop()),
            ("different screen", lambda r: setitem(r["trials"][1]["hashes"], 7, "b" * 64)),
            ("repeated screen", lambda r: setitem(r["trials"][0]["hashes"], 1, "0" * 64)),
            ("replaced daemon", lambda r: setitem(r["trials"][0]["daemon_start"], 1, 9000)),
            ("duration", lambda r: r["trials"][2].update(elapsed_ns=1_000_000_000)),
            ("changed fds", lambda r: setitem(r["trials"][1]["after"], 2, 41)),
            ("changed threads", lambda r: setitem(r["trials"][1]["after"], 3, 11)),
            ("counter reset", lambda r: setitem(r["trials"][0]["after"], -1, 0)),
            ("wrong wait phase", lambda r: r.update(early=False)),
            ("overlapping waits", lambda r: setitem(r["trials"][0]["samples"][1], 0, frames["PERIOD"] + 1)),
            ("wait during polling", lambda r: setitem(r["trials"][2]["samples"][0], 0, 10)),
            ("late collection", lambda r: setitem(r["trials"][0]["samples"][1], 3, 3 * frames["PERIOD"])),
        ]:
            with self.subTest(case=case):
                report = frame_fixture(True)
                edit(report)
                with self.assertRaises(ValueError):
                    frames["analyze"](report)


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
            ("active.2.snapshots", 1), ("active.2.snapshots", 8), ("idle.2.producers", None), ("active.3", None),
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


def paired_fixture():
    pairs, clock = [], datetime(2026, 1, 1, tzinfo=timezone.utc)
    for index in range(2):
        order = ["baseline", "candidate"] if index == 0 else ["candidate", "baseline"]
        item = dict(pair=index + 1, panes=8, order=order)
        for role in order:
            report = resource_fixture()
            report.update(panes_per_workspace=1, relays=8)
            if role == "candidate":
                report.update(helper_sha256="4" * 64, probe_sha256="5" * 64)
            percent = ((25, 100) if role == "baseline" else (50, 150))[index]
            for i, sample in enumerate(report["active"]):
                sample["host"]["cpu_seconds"] = i * percent / 100
                sample["daemon"]["cpu_seconds"] = sample["relays"]["cpu_seconds"] = 0
            start = clock
            clock += timedelta(seconds=16)
            item[role] = dict(start=start.isoformat(), end=clock.isoformat(), report=report)
        pairs.append(item)
    return dict(schema=1, pairs=pairs)


class PairedWorkspaceReports(unittest.TestCase):
    def test_plain_controls_match_the_same_producer_and_every_byte(self):
        text = performance_section("Hidden workspace CPU and memory")
        path = RESULTS / "workspace-plain-pty-2026-12-18.json"
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        controls = json.loads(path.read_bytes())
        archive = json.loads((RESULTS / "workspace-background-frames-late-wake-2026-12-18.json").read_bytes())
        digest = archive["pairs"][0]["baseline"]["report"]["producer_sha256"]
        expected = runpy.run_path(str(ROOT / "scripts/check-workspace-counter.py"))["stream"](112)
        self.assertEqual(len(expected), 250920)
        self.assertEqual([item["report"]["panes"] for item in controls["runs"]], [1, 8, 32])
        previous = None
        for run in controls["runs"]:
            start, end = [reporter["clock"](run[key].replace("Z", "+00:00")) for key in ("start", "end")]
            if previous:
                self.assertLessEqual(previous, start)
            self.assertGreaterEqual((end - start).total_seconds(), 215)
            previous = end
            report = run["report"]
            self.assertEqual((report["scope"], report["producer_sha256"], report["result"]),
                             ("plain-pty-control", digest, "pass"))
            self.assertEqual((report["seconds"], report["idle_hold_seconds"], report["producer_seconds"],
                              report["rows_per_pane"]), (100, 103, 112, 8960))
            panes = report["panes"]
            self.assertEqual([(r["pane"], r["matched_bytes"], r["status"]) for r in report["clients"]],
                             [(i + 1, len(expected), 0) for i in range(panes)])
            times = [r["elapsed_seconds"] for r in report["clients"]]
            self.assertTrue(all(111.5 <= t <= 115 for t in times))
            self.assertIn(f"| {panes} | {panes * 8960:,} | {panes * len(expected):,} | "
                          f"{min(times):.3f} | {median(times):.3f} | {max(times):.3f} |", text)

    def test_background_archives_keep_the_measured_workload_and_published_numbers(self):
        text = performance_section("Hidden workspace CPU and memory")
        archives = [
            ("relays", "03f810e", 4, 20, None),
            ("direct", "441a9fa", 12, 30, None),
            ("background-interrupted", "6bd4a64", 12, 30, 3),
            ("background-repeat", "6bd4a64", 12, 30, 9),
            ("background", "4dda207", 12, 30, None),
            ("background-longer", "97a04be", 12, 100, None),
            ("background-frames-latest-stopped", "ed62246", 12, 100, 2),
            ("background-frames-late-wake", "ed62246", 12, 100, 2),
            ("background-frames-final-stopped", "ed62246", 12, 100, 2),
        ]
        for name, revision, rounds, seconds, stop in archives:
            final = name == "background-frames-final-stopped"
            day = 19 if final else 18
            path = RESULTS / f"workspace-{name}-2026-12-{day}.json"
            data = json.loads(path.read_bytes())
            self.assertIn(f"(../benchmarks/results/{path.name})", text)
            self.assertRegex(data["baseline"], "^62e5da1[0-9a-f]{33}$")
            self.assertRegex(data["candidate"], f"^{revision}[0-9a-f]{{33}}$")
            self.assertIn(revision, text)
            self.assertEqual(data["plan"], dict(sizes=[1, 8, 32], rounds=rounds, seconds=seconds))
            self.assertEqual(data["sample_columns"], reporter["columns"](1 if name == "relays" else 2))
            if stop:
                failed = data["interruption"]
                role = "candidate" if name == "background-frames-latest-stopped" else "baseline"
                panes = 1 if final or name == "background-frames-late-wake" else 8
                self.assertEqual((failed["pair"], failed["panes"], failed["role"]), (stop, panes, role))
                if role == "candidate":
                    self.assertIn("active sample 0 at 0.000 s, pane 1: client exited", failed["reason"])
                if panes == 1:
                    tick, wake, finish, active = ((242, 127181958, 127200166, 15) if final
                                                 else (924, 138812541, 138829625, 83))
                    self.assertIn(f"status 27 (late wake at tick {tick}, wake +{wake} ns, finish +{finish} ns)",
                                  failed["reason"])
                    endpoints = failed["partial_endpoints"]
                    self.assertEqual((len(endpoints["idle"]), len(endpoints["active"])), (101, active))
                    self.assertEqual(failed["preceding"]["report"]["panes"], 1)
                    if final:
                        self.check_final_attempt(data, text)
                self.assertEqual(len(data["pairs"]), (stop - 1) * 3 + (2 if panes == 1 else 1))
                with self.assertRaisesRegex(ValueError, "Interrupted trial"):
                    compare(data)
            summary = compare(data, allow_interrupted=bool(stop))
            for pair in data["pairs"]:
                before, after = (pair[key]["report"] for key in ("baseline", "candidate"))
                panes = pair["panes"]
                self.assertEqual((before["grid"], before["relays"], before["notification_streams"]), ([98, 20], panes, 0))
                self.assertEqual(after["notification_streams"], panes)
                self.assertEqual(after["relays"], panes * (2 if name == "relays" else 1))
                self.assertNotEqual(before["probe_sha256"], after["probe_sha256"])
            if stop or name == "relays":
                continue
            for panes, phases in summary.items():
                if seconds == 100:
                    self.check_daemon_rss(data, panes, text)
                for phase, fields in phases.items():
                    cells = [str(panes), phase]
                    for field, digits in (("cpu_percent", 3), ("footprint_mib", 2), ("rss_mib", 2)):
                        metric = fields[field]
                        self.assertEqual(metric["pairs"], rounds)
                        cells.append(f'{metric["baseline"]:.{digits}f} → {metric["candidate"]:.{digits}f} '
                                     f'({metric["median_change_percent"]:+.1f}%)')
                        if field == "cpu_percent":
                            cells.append(" to ".join(f"{n:+.1f}%" for n in metric["range_percent"]))
                    self.assertIn("| " + " | ".join(cells) + " |", text)

    def check_final_attempt(self, data, text):
        previous = json.loads((RESULTS / "workspace-background-frames-late-wake-2026-12-18.json").read_bytes())
        for role in ("baseline", "candidate"):
            for key in ("producer_sha256", "helper_sha256", "probe_sha256"):
                self.assertEqual(previous["pairs"][0][role]["report"][key], data["pairs"][0][role]["report"][key])
        failed = data["interruption"]
        expected = [(pair["pair"], pair["panes"], role, pair[role]["start"])
                    for pair in data["pairs"] for role in pair["order"]]
        expected.extend([(2, 1, "candidate", failed["preceding"]["start"]), (2, 1, "baseline", failed["start"])])
        starts = data["trial_starts"]
        self.assertEqual(len(starts), len(expected))
        for entry, (pair, panes, role, start) in zip(starts, expected):
            self.assertEqual((entry["pair"], entry["panes"], entry["role"]), (pair, panes, role))
            delta = (read_timestamp(start) - read_timestamp(entry["utc"])).total_seconds()
            self.assertTrue(0 <= delta < 5)
            self.assertEqual(len(entry["load"]), 3)
            self.assertTrue(all(math.isfinite(n) and n >= 0 for n in entry["load"]))
        loads = [s["load"][0] for s in starts]
        self.assertIn(f"{min(loads):.2f} to {max(loads):.2f}", text)
        self.assertEqual(starts[-1]["utc"], failed["start"])

    def check_daemon_rss(self, data, panes, text):
        column = data["sample_columns"].index("daemon.rss_bytes")
        pairs = [p for p in data["pairs"] if p["panes"] == panes]

        def changes(span):
            def rss(role):
                return [median(row[column] / 2**20 for row in p[role]["report"]["active"][span]) for p in pairs]
            before, after = rss("baseline"), rss("candidate")
            return median(before), median(after), [100 * (b / a - 1) for a, b in zip(before, after)]

        start, end, deltas = changes(slice(None))
        halves = [median(changes(slice(i, i + 50))[2]) for i in (1, 51)]
        self.assertIn(f"| {panes} | {start:.2f} → {end:.2f} | {median(deltas):+.1f}% | "
                      f"{min(deltas):+.1f}% to {max(deltas):+.1f}% | {sum(x > 10 for x in deltas)}/{len(deltas)} | "
                      f"{halves[0]:+.1f}% | {halves[1]:+.1f}% |", text)

    def test_changes_use_each_pair_and_never_skip_a_zero_baseline(self):
        data = paired_fixture()
        active = compare(data)[8]["active"]["cpu_percent"]
        self.assertEqual(active, dict(pairs=2, baseline=62.5, candidate=100,
                                      median_change_percent=75, range_percent=[50, 100]))
        for sample in data["pairs"][0]["baseline"]["report"]["active"]:
            sample["host"]["cpu_seconds"] = 0
        active = compare(data)[8]["active"]["cpu_percent"]
        self.assertEqual(active, dict(pairs=2, baseline=50, candidate=100,
                                      median_change_percent=None, range_percent=None))

    def test_reject_changes_to_processes_timing_identity_order_and_workload(self):
        for change in [
            lambda d: d.update(order=["baseline", "candidate"]), lambda d: d.pop("baseline"),
            lambda d: d.update(pair=1), lambda d: d.update(panes=1),
            lambda d: d["candidate"].update(start="2026-01-01T00:00:31+00:00"),
            lambda d: d["candidate"].update(start="2026-01-01T00:00:33+00:00"),
            lambda d: d["candidate"].update(start="2026-01-01T01:00:32+01:00"),
            lambda d: d["candidate"]["report"].pop("producer_sha256"),
            lambda d: d["candidate"]["report"].update(helper_sha256="6" * 64),
            lambda d: d["candidate"]["report"].update(notification_streams=0, direct_notifications=0),
            lambda d: d["candidate"]["report"].update(grid=[100, 20]),
            lambda d: d["baseline"]["report"].update(panes_per_workspace=8, relays=1),
        ]:
            data = paired_fixture()
            change(data["pairs"][-1])
            with self.subTest(line=change.__code__.co_firstlineno), self.assertRaises(ValueError):
                compare(data)

    def test_reject_mislabelled_and_incomplete_compact_rows(self):
        keys = reporter["columns"](2)
        with self.assertRaises(ValueError):
            compare(dict(paired_fixture(), sample_columns=keys[::-1]))
        with self.assertRaises(ValueError):
            reporter["unpack"]([1] * (len(keys) - 1), keys)

    def test_partial_endpoints_must_form_a_prefix_and_never_add_a_pair(self):
        data = paired_fixture()
        last = data["pairs"].pop()
        data["plan"] = dict(rounds=2, seconds=3, sizes=[8])
        failure = data["interruption"] = dict(pair=2, panes=8, role="candidate", reason="interrupted",
                                              start=last["candidate"]["start"])
        expected = compare(data, allow_interrupted=True)
        sample = last["candidate"]["report"]
        for n in range(1, 9):
            failure["partial_endpoints"] = dict(scope="incomplete-hidden-workspace-resources", panes=8,
                                                seconds=3, idle=sample["idle"][:n], active=sample["active"][:max(n - 4, 0)])
            self.assertEqual(compare(data, allow_interrupted=True), expected)
            with self.assertRaisesRegex(ValueError, "Interrupted trial"):
                compare(data)
        both = failure["partial_endpoints"]
        for bad in (dict(panes=1), dict(seconds=4), dict(scope="hidden-workspace-resources"),
                    dict(idle=[]), dict(idle=both["idle"][:-1]), dict(active=both["active"] * 2),
                    dict(active=[both["active"][0], dict(both["active"][1], snapshots=0)])):
            failure["partial_endpoints"] = dict(both, **bad)
            with self.assertRaises(ValueError):
                compare(data, allow_interrupted=True)

    def test_interrupted_checkpoint_at_a_round_boundary_cannot_pass_as_complete(self):
        run = runpy.run_path(str(ROOT / "scripts/pair-workspace-resources.py"))["run"]
        pair = paired_fixture()["pairs"][0]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            left, right, out = (root / name for name in ("left", "right", "measurements"))
            left.mkdir()
            right.mkdir()
            def trial(app, panes, seconds, output):
                if output.name.startswith("2-"):
                    raise RuntimeError("stopped at the start of round two")
                return pair["baseline" if app == left else "candidate"]
            with patch.dict(run.__globals__, trial=trial), redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, "stopped"):
                run(left, right, out, 2, 3, [8])
            data = json.loads((out / "paired.json").read_bytes())
            self.assertEqual(data["plan"], dict(rounds=2, seconds=3, sizes=[8]))
            self.assertEqual(data["pairs"], [pair])
            self.assertEqual(data["interruption"]["role"], "candidate")
            self.assertNotIn("preceding", data["interruption"])
            # A hard kill may only leave the preceding checkpoint.
            checkpoint = dict(data)
            del checkpoint["interruption"]
            with self.assertRaisesRegex(ValueError, "Expected 2 complete pairs"):
                compare(checkpoint)
            with self.assertRaisesRegex(ValueError, "Interrupted trial"):
                compare(data)
            self.assertEqual(compare(data, allow_interrupted=True)[8]["idle"]["cpu_percent"]["pairs"], 1)
            for key, wrong in (("pair", 1), ("panes", 32), ("role", "baseline"), ("reason", ""),
                               ("start", pair["baseline"]["end"])):
                invalid = dict(data, interruption={**data["interruption"], key: wrong})
                with self.subTest(key=key), self.assertRaises(ValueError):
                    compare(invalid, allow_interrupted=True)

    def test_half_of_a_pair_is_preserved_but_never_included_in_the_results(self):
        run = runpy.run_path(str(ROOT / "scripts/pair-workspace-resources.py"))["run"]
        data = paired_fixture()
        for stop in range(4):
            with self.subTest(stop=stop), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                a, b, out = root / "a", root / "b", root / "data"
                a.mkdir()
                b.mkdir()
                reports = [p[r] for p in data["pairs"] for r in p["order"]]
                def trial(*_):
                    if len(reports) == 4 - stop:
                        raise KeyboardInterrupt()
                    return reports.pop(0)
                with patch.dict(run.__globals__, trial=trial), redirect_stdout(io.StringIO()), self.assertRaises(KeyboardInterrupt):
                    run(a, b, out, 2, 3, [8])
                saved = json.loads((out / "paired.json").read_bytes())
                with self.assertRaisesRegex(ValueError, "Interrupted trial"):
                    compare(saved)
                complete = compare(saved, allow_interrupted=True)
                self.assertEqual(complete, compare(dict(schema=1, pairs=data["pairs"][:1])) if stop >= 2 else {})
                failure = saved["interruption"]
                self.assertEqual(failure["role"], ["baseline", "candidate", "candidate", "baseline"][stop])
                self.assertEqual("preceding" in failure, bool(stop % 2))
                if stop % 2:
                    failure["preceding"]["report"]["idle"][0]["advancing"] = 8
                    with self.assertRaises(ValueError):
                        compare(saved, allow_interrupted=True)

    def test_workload_and_all_rounds_must_match_the_original_plan(self):
        plan = dict(rounds=2, seconds=3, sizes=[8])
        data = dict(paired_fixture(), plan=plan)
        self.assertEqual(compare(data), compare(paired_fixture()))
        for change in (dict(rounds=True), dict(rounds=1), dict(rounds=3), dict(seconds=4),
                       dict(sizes=[8, 32]), dict(sizes=[8.0]), dict(sizes=[])):
            with self.subTest(change=change), self.assertRaises(ValueError):
                compare(dict(data, plan={**plan, **change}), allow_interrupted=True)


class WorkspaceBenchmarks(unittest.TestCase):
    def test_saved_failure_replays_the_entire_interrupted_phase(self):
        path = RESULTS / "workspace-frames-capture-2026-12-19.json"
        self.assertIn(f"(../benchmarks/results/{path.name})", performance_section("Workspace frame CPU"))
        complete, stopped = json.loads(path.read_bytes())
        frames["analyze"](complete)
        self.assertEqual((complete["early"], stopped["early"]), (True, False))
        self.assertEqual(complete["helpers"], stopped["helpers"])
        with self.assertRaisesRegex(ValueError, "incomplete comparison"):
            frames["analyze"](stopped)
        self.assertEqual(len(stopped["trials"]), 1)
        frames["check_trial"](stopped["trials"][0], 0, complete["trials"][0]["hashes"], 29, False)
        failure = stopped["incomplete"]
        self.assertEqual((failure["pair"], failure["role"], failure["phase"]), (1, "after", "measured"))
        samples = failure["samples"]
        self.assertEqual(len(samples), 18)
        for step, sample in enumerate(samples[:-1]):
            frames["check_timing"](sample, step, True, False)
        with self.assertRaisesRegex(ValueError, "batch 18"):
            frames["check_timing"](samples[-1], 17, True, False)

    def test_frame_archives_from_single_sample_error_logs_keep_completed_trials(self):
        text = performance_section("Workspace frame CPU")
        cases = {
            "workspace-frames-incomplete-2026-12-18.json": [(22, (6, "repeat", 109)), (17, (5, "repeat", 7))],
            "workspace-frames-incomplete-2026-12-19.json": [(9, (3, "poll", 269)), (4, (2, "repeat", 252))],
        }
        helpers = hashes = None
        for filename, aborts in cases.items():
            path = RESULTS / filename
            self.assertIn(f"(../benchmarks/results/{path.name})", text)
            reports = json.loads(path.read_bytes())
            self.assertEqual([r["early"] for r in reports], [True, False])
            for report, (finished, expected) in zip(reports, aborts):
                trials, failure = report["trials"], report["incomplete"]
                if helpers is None:
                    helpers, hashes = report["helpers"], trials[0]["hashes"]
                self.assertEqual(report["helpers"], helpers)
                self.assertEqual(frames["check_workload"](report), hashes)
                self.assertEqual((report["rounds"], report["seconds"], report["rate"]), (8, 10, 29))
                with self.subTest(file=filename, early=report["early"]):
                    self.assertEqual(len(trials), finished)
                    self.assertLess(finished, report["rounds"] * len(frames["ROLES"]))
                    with self.assertRaisesRegex(ValueError, "incomplete comparison"):
                        frames["analyze"](report)
                    self.assertEqual(set(failure), {"pair", "role", "batch", "base_ns", "sample"})
                    self.assertEqual((failure["pair"], failure["role"], failure["batch"]), expected)
                    count = report["seconds"] * frames["RATE"]
                    for index, row in enumerate(trials):
                        frames["check_trial"](row, index, hashes, count, report["early"])
                    period = frames["PERIOD"]
                    base = (expected[2] - 1) * period
                    self.assertEqual(failure["base_ns"], base)
                    with self.assertRaisesRegex(ValueError, "missed cadence"):
                        frames["check_timing"](failure["sample"], expected[2] - 1,
                                               expected[1] != "poll", report["early"])
                    full, pos = divmod(finished, len(frames["ROLES"]))
                    self.assertEqual(expected[:2], (full + 1, frames["order"](full)[pos]))
                    trigger = failure["sample"][1] - base
                    end = failure["sample"][3] - base
                    late = max(trigger - period * 3 // 4, end - period * 3 // 2)
                    self.assertGreater(late, 0)
                    wait = "Before output" if report["early"] else "At collection"
                    self.assertIn(f"{path.name}) | {wait} | {finished} | {full + 1} {expected[1]} | "
                                  f"{expected[2]} | {trigger / 1e6:.3f} | {end / 1e6:.3f} | {late / 1e6:.3f} |", text)

    def test_detached_memory_comparison_includes_every_round_and_history_cap(self):
        text = performance_section("Memory during repeated workspace attachment")
        path = RESULTS / "workspace-retention-2026-12-18.json"
        data = json.loads(path.read_bytes())
        self.assertIn(path.name, text)
        self.assertEqual(data["source"], "10647a88adf73dbaad592b115468a17b7a3390df")
        self.assertIn(data["source"][:7], text)
        helpers = {
            "release": "8f4b4dd94a099b1ef41b6b3fa48414d61afc9fbbbc508ecea712a83d5e12544a",
            "debug": "3837209953415d9b8617e87d4803981fd7fdb219dac756c3b8fcfa56f284732f",
        }
        self.assertEqual(set(data["sources"]), {"benchmarks/workspace-retained.c", "scripts/workspace-retention.py",
                                              "scripts/workspace-soak.py"})
        for digest in data["sources"].values():
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
        remaining = {(build, mode, cap) for build in helpers for mode, cap in
                     [("quiet", 100), ("rewrite", 100), ("clear", 0), ("clear", 100), ("clear", 400)]}
        start, end = (read_timestamp(data[key]) for key in ("start_utc", "end_utc"))
        for trial in data["trials"]:
            build, mode, cap = (trial[k] for k in ("configuration", "output", "history_limit"))
            self.assertIn((build, mode, cap), remaining)
            remaining.remove((build, mode, cap))
            self.assertEqual((trial["result"], trial["helper_sha256"]), ("pass", helpers[build]))
            self.assertEqual((trial["workspaces"], trial["panes_per_workspace"], trial["rounds"]), (8, 4, 1000))
            self.assertEqual((trial["verified_shells"], trial["verified_grids"]), (32, 32000))
            self.assertEqual([(trial[k]["descriptors"], trial[k]["threads"]) for k in ("before", "after")],
                             [(6, 2), (6, 3)])
            current = read_timestamp(trial["start_utc"])
            self.assertLessEqual(start, current)
            # Outer process timestamps were recorded to the nearest second.
            start = current + timedelta(seconds=trial["elapsed_seconds"] - 1)
            points = trial["samples"]
            self.assertEqual(len(points), 1000)
            previous = 0
            for number, point in enumerate(points, 1):
                self.assertEqual(point["round"], number)
                self.assertEqual(point["history_per_pane"], min(3 * number, cap) if mode == "clear" else 0)
                self.assertEqual((point["descriptors"], point["threads"]), (294, 67))
                self.assertTrue(previous < point["seconds"] < trial["elapsed_seconds"])
                previous = point["seconds"]
                for key in ("rss_bytes", "footprint_bytes"):
                    self.assertTrue(type(point[key]) is int and point[key] > 0)

            def windows(key):
                return [median(p[key] for p in points[first - 1:last]) for first, last in
                        [(11, 20), (91, 100), (101, 200), (901, 1000)]]

            rss, footprint = windows("rss_bytes"), windows("footprint_bytes")
            values = " → ".join(f"{n / 2**20:.2f}" for n in footprint)
            self.assertIn(f"| {build.capitalize()} | {mode} | {cap} | {values} | "
                          f"{rss[1] / rss[0] - 1:+.2%} | {rss[3] / rss[2] - 1:+.2%} | "
                          f"{footprint[3] / footprint[2] - 1:+.2%} |", text)
        self.assertFalse(remaining)
        self.assertLessEqual(start, end)

    def check_shutdown_archive(self, filename, source, helpers, text):
        path = RESULTS / filename
        archive = json.loads(path.read_bytes())
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        self.assertEqual((archive["schema"], archive["source"]), (1, source))
        self.assertIn(source[:7], text)
        self.assertEqual(archive["soak_sha256"], "d26ac55ef3f86ed88df5353f27b3d2a8cb81dfe29f186ebfd3fac478e2b42aba")
        self.assertEqual(set(archive["diagnostic_sha256"]),
                         {"churn-sampling.py", "churn-footprint.c", "map-diagnostic.py"})
        for digest in archive["diagnostic_sha256"].values():
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
        runs = archive["runs"]
        self.assertEqual(len(runs), 3)
        self.assertEqual(len(archive["intervals_utc"]), len(runs))
        trials = [("Mac", "Darwin", 8), ("Linux", "Linux", 4), ("Mac with vmmap", "Darwin", 8)]
        for index, (label, platform, groups) in enumerate(trials):
            with self.subTest(source=source[:7], run=label):
                data = runs[index]
                self.assertEqual((data["source"], data["schema"], data["result"]),
                                 (source, "diagnostic-churn-1", "pass"))
                self.assertEqual((data["platform"], data["helper_sha256"]), (platform, helpers[platform]))
                self.assertEqual((data["cycles"], data["workspaces"], data["panes_per_workspace"]),
                                 (500, groups, 32 // groups))
                start, end = map(read_timestamp, archive["intervals_utc"][index])
                self.assertAlmostEqual((end - start).total_seconds(), data["elapsed_seconds"], delta=10)
                self.assertEqual((data["seconds_per_cycle"], data["reattach_every"], data["interval_seconds"]),
                                 (6, 3, 0.5))
                self.assertEqual(data["verified_output_samples"],
                                 sum(data["input_to_snapshot_histogram_upper_ms"].values()))
                self.assertEqual((data["verified_output_samples"], data["verified_reattachments"]),
                                 (192000, groups * 2000))
                snapshots = data["daemon_samples"]
                self.assertEqual(snapshots[0], {"seconds": 0, **data["daemon_baseline"]})
                for earlier, later in zip(snapshots, snapshots[1:]):
                    self.assertGreaterEqual(round(later["seconds"] - earlier["seconds"], 2), 30)
                    self.assertLess(later["seconds"], data["elapsed_seconds"])
                for key, peak in data["daemon_peak"].items():
                    self.assertLessEqual(max(r[key] for r in snapshots), peak)
                rows = data["cycle_samples"]
                self.assertEqual([r["cycle"] for r in rows], list(range(1, 501)))
                self.assertEqual({(r["descriptors"], r["threads"]) for r in rows}, {(5, 2)})
                previous = 0
                for row in rows:
                    self.assertGreaterEqual(round(row["seconds"] - previous, 2), 6)
                    previous = row["seconds"]
                self.assertAlmostEqual(previous, data["elapsed_seconds"], delta=0.01)
                self.assertEqual({k: rows[-1][k] for k in data["daemon_after"]}, data["daemon_after"])

                fields = {"rss_kib": "RSS"}
                if platform == "Darwin":
                    fields["physical_footprint_kib"] = "Physical footprint"
                else:
                    fields["anonymous_rss_kib"] = "Anonymous RSS"
                self.assertEqual(set(data["metrics"]), set(fields))
                flags = []
                for field, title in fields.items():
                    values = [r[field] for r in rows]
                    self.assertGreater(min(values), 0)
                    windows = [median(values[i:i + 50]) for i in range(0, 500, 50)]
                    rises = sum(windows[j] > windows[j - 1] for j in range(3, 10))
                    change = (windows[-1] - windows[2]) * 100 / windows[2]
                    if change > 10:
                        flags.append(field + ".growth")
                    if rises >= 6:
                        flags.append(field + ".trend")
                    expected = dict(medians=windows, peak_settled=max(values), rises=rises,
                                    growth_percent=round(change, 5))
                    self.assertEqual(data["metrics"][field], expected)
                    self.assertIn(f"| {label} | {title} | {windows[2]:,g} | {windows[-1]:,g} | "
                                  f"{change:+.3f}% | {rises}/7 | {max(values):,} |", text)
                self.assertEqual(data["flags"], flags)
        late_rss = [row["rss_kib"] for row in runs[0]["cycle_samples"][300:]]
        self.assertIn(f"between {min(late_rss):,} and {max(late_rss):,} KiB", text)
        self.assertEqual([s["cycle"] for s in archive["samples"]], [1] + list(range(50, 501, 50)))
        for sample in archive["samples"]:
            row = runs[2]["cycle_samples"][sample["cycle"] - 1]
            keys = ("rss_kib", "descriptors", "threads", "physical_footprint_kib")
            self.assertEqual(sample["before"], {k: row[k] for k in keys})
            self.assertEqual(sample["pagesize"], 16384)
            self.assertEqual((len(sample["all_regions"]), len(sample["malloc_zones"])), (8, 9))
            self.assertEqual(sample["malloc_zones"][3:6], ["0", "890", "85K"])
            empty = sample["categories"]["Malloc Small (empty)"]
            self.assertEqual(len(empty), 8)
            self.assertLessEqual(int(empty[1]), int(sample["malloc_zones"][1]))
            for token in sample["all_regions"] + sample["malloc_zones"] + empty:
                self.assertRegex(token, r"^[0-9]+(?:\.[0-9]+)?[KMGT%]?$")
        first, last = (int(archive["samples"][i]["categories"]["Malloc Small (empty)"][1]) for i in (3, -1))
        prose = " ".join(text.split())
        self.assertIn(f"rose from {first:,} to {last:,} resident pages", prose)
        start, end = (archive["samples"][i]["malloc_zones"] for i in (3, -1))
        self.assertIn(f"{int(start[4]):,} allocations", prose)
        self.assertIn(f"about {int(start[5][:-1]):,} KiB allocated", prose)
        for i in (1, 2):
            self.assertIn(f"from {int(start[i]):,} to {int(end[i]):,}", prose)
        return archive

    def test_workspace_cleanup_archive_keeps_growth_flags_and_supplementary_samples(self):
        text = performance_section("Daemon memory after workspace shutdown")
        original, repeat = text.split("### Repeat after the hangup changes")
        helpers = {}
        for platform, host in (("Darwin", "macos"), ("Linux", "linux")):
            cycles = ROOT / f"docs/qualification/workspace-{host}-cycles-8acf561.json"
            helpers[platform] = json.loads(cycles.read_bytes())["helper_sha256"]
        archive = self.check_shutdown_archive(
            "workspace-cleanup-8acf561-2026-12-19.json", "8acf561454e530c2be30d01000942e030ce55bb5", helpers, original)
        self.assertIn("rss_kib.growth", archive["runs"][0]["flags"])
        start, end = (archive["samples"][i]["malloc_zones"] for i in (3, -1))
        self.assertEqual((start[1:3], end[1:3]), (["2179", "1280"], ["2268", "1203"]))

        archive = self.check_shutdown_archive(
            "workspace-cleanup-e5aa971-2026-12-21.json", "e5aa9713ca848fd01e2c29709c4852dcaf7a956d",
            {"Darwin": "6946255d0e5024df9ffc44aeec9cbc7433080c110caa13854a1429b9e13eb7e1",
             "Linux": "fc5cf0910aabab69ca573c2926df36906c905a0e9bacaf10eb882ef29bd91457"}, repeat)
        self.assertEqual([item["flags"] for item in archive["runs"]], [["rss_kib.trend"], [], []])
        start, end = (archive["samples"][i]["malloc_zones"] for i in (3, -1))
        self.assertEqual((start[1:3], end[1:3]), (["2129", "1232"], ["2330", "1525"]))

    def test_paired_pty_and_headless_workloads(self):
        first, repeat = performance_section("Workspace PTY and headless checks").split(
            "\n### Repeat after workspace transport changes\n")
        repeat, latest = repeat.split("\n### Repeat after PTY write and shutdown changes\n")
        previous = self.check_workloads("workspace-core-2026-12-18.json", "0ae4889", first)
        for candidate, date, text in (("ed62246", "2026-12-19", repeat), ("9686e27", "2026-12-21", latest)):
            current = self.check_workloads(f"workspace-core-{candidate}-{date}.json", candidate, text)
            for key in ("host", "configuration", "pty_bytes", "workloads", "workload_sha256",
                        "harness_sha256", "rust", "profile"):
                self.assertEqual(previous[key], current[key], key)
            for build in ("baseline", "candidate"):
                for key in ("source_sha256", "wasm_sha256"):
                    self.assertEqual(previous["builds"][build][key], current["builds"][build][key])

    def check_workloads(self, filename, candidate, text):
        path = RESULTS / filename
        data = json.loads(path.read_bytes())
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        builds = ["baseline", "candidate"]
        for name, commit in zip(builds, ["62e5da1", candidate]):
            build = data["builds"][name]
            self.assertRegex(build["git_commit"], r"^[0-9a-f]{40}$")
            self.assertEqual(build["git_commit"][:7], commit)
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
            start, headless, end = [read_timestamp(run[key]) for key in ("start_utc", "headless_utc", "end_utc")]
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
                    with self.subTest(candidate=candidate, engine=engine, workload=workload, op=op):
                        self.check_throughput(data, engine, workload, op, text)
        return data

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
        first, second = performance_section("Persistent workspace presentation").split(
            "\n### Repeat with direct notifications\n")
        second, third = second.split("\n### Repeat with grouped frame writes\n")
        for filename, candidate, text in (("workspace-macos-2026-12-18.json", "dbdf123", first),
                                          ("workspace-macos-2ab39d0-2026-12-18.json", "2ab39d0", second),
                                          ("workspace-macos-ed62246-2026-12-18.json", "ed62246", third)):
            with self.subTest(candidate=candidate):
                self.check_presentation(RESULTS / filename, candidate, text)

    def presentation_measurements(self, path, candidate, text, schedule, *, frame_harness=None):
        record = json.loads(path.read_bytes())
        self.assertIn(f"(../benchmarks/results/{path.name})", text)
        if frame_harness:
            self.assertRegex(record["harness"], rf"^{frame_harness}[0-9a-f]{{33}}$")
            self.assertIn(frame_harness, text)
        else:
            self.assertEqual(record["harness"], record["candidate"])
        self.assertTrue(record["candidate"].startswith(candidate))
        self.assertTrue(record["baseline"].startswith("62e5da1"))
        for key in ["baseline", "candidate"]:
            self.assertRegex(record[key], r"^[0-9a-f]{40}$")
            self.assertIn(record[key][:7], text)
        runs = record["runs"]
        expected = []
        for screen, pairs, grouped in schedule:
            for i in range(1, pairs + 1):
                order = ("base", "single") if i % 2 else ("single", "base")
                expected.extend((screen, i, variant) for variant in order)
            expected.extend((screen, i + 1, "grouped") for i in range(grouped))
        self.assertEqual([(r["screen_index"], r["round"], r["variant"]) for r in runs], expected)
        self.assertTrue(all(a["start_utc"] < b["start_utc"] for a, b in zip(runs, runs[1:])))
        self.assertEqual(len({r["producer_sha256"] for r in runs}), 1)
        self.assertEqual(len({r["helper_sha256"] for r in runs}), 2)
        self.assertEqual(len({r["probe_sha256"] for r in runs}), 3)
        for key, group in (("probe_sha256", lambda r: r["variant"]),
                           ("helper_sha256", lambda r: r["variant"] == "base")):
            for category in {group(r) for r in runs}:
                self.assertEqual(len({r[key] for r in runs if group(r) == category}), 1)

        buckets = {}
        for run in runs:
            self.assertEqual(run["schema"], 2 if frame_harness else 1)
            variant = run["variant"]
            hz = (120, 30, 75)[run["screen_index"]]
            for key in ["producer_sha256", "helper_sha256", "probe_sha256"]:
                self.assertRegex(run[key], r"^[0-9a-f]{64}$")
            self.assertEqual([r["scene"] for r in run["results"]], ["output", "input-under-output"])
            for index, scene in enumerate(run["results"]):
                with self.subTest(run=run["start_utc"], scene=scene["scene"]):
                    self.assertEqual((scene["mode_hz"], scene["builtin"]), (hz, hz == 120))
                    self.assertEqual((scene["window_points"], scene["backing_scale"]), ([1200, 800], 1 if hz == 75 else 2))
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
                        if candidate in ("2ab39d0", "ed62246") and hz == 120:
                            for counts in scene["updates"][1:]:
                                self.assertEqual(round(counts["notifications"] / scene["wall_seconds"]), 29)
                    self.check_samples(record["sample_columns"], scene, index)
                    key = (hz, variant, "Input" if index else "Output")
                    latencies = [scene["latency_ms"][f"p{q}"] for q in (50, 95, 99)]
                    cpu = [scene[f"{p}_cpu_percent"] for p in ["host", "daemon"]]
                    rss = sum(scene[f"{p}_rss_bytes"][-1] for p in ["host", "daemon"]) / 2**20
                    buckets.setdefault(key, []).append([*latencies, *cpu, rss, scene["daemon_rss_bytes"][-1]])
        if not frame_harness:
            for (hz, variant, scene), rows in buckets.items():
                metrics = " | ".join(f"{median(col):.2f}" for col in zip(*(r[:6] for r in rows)))
                self.assertIn(f"| {hz} | {variant} | {scene} | {len(rows)} | {metrics} |", text)
        return record, buckets

    def check_presentation(self, path, candidate, text):
        record, buckets = self.presentation_measurements(path, candidate, text, [(0, 4, 2), (1, 1, 1)])
        runs = record["runs"]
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
            if candidate in ("2ab39d0", "ed62246") and scene == "Input":
                daemon = [100 * (b[4] / a[4] - 1) for a, b in zip(base, single)]
                if candidate == "2ab39d0":
                    self.assertGreater(min(daemon), 10)
                else:
                    self.assertLess(max(daemon), 0)
                    self.assertTrue(all(b[3] > a[3] for a, b in zip(base, single)))
                    self.assertEqual(sum(b[6] > 1.1 * a[6] for a, b in zip(base, single)), 2)
                self.assertIn(f"{median(daemon):+.1f}%".replace("-", "−"), text)
                points = median(r[4] for r in single) - median(r[4] for r in base)
                self.assertIn(f"{abs(points):.2f} percentage points", " ".join(text.split()))
            for variant in ("single", "grouped"):
                self.assertTrue(all(r[1] <= (50 if scene == "Output" else 100)
                                    for r in buckets[120, variant, scene]))
        for variant in ("single", "grouped"):
            self.assertGreater(buckets[30, variant, "Output"][0][1], 50)
            self.assertLess(buckets[30, variant, "Input"][0][1], 100)
        scene = runs[-1]["results"][0]
        rows = [dict(zip(record["sample_columns"], r)) for r in scene["samples"][3:]]
        gaps = sorted(r["dispatch_to_presentation_ms"] - r["gpu_ms"] for r in rows)
        self.assertIn(f"{gaps[math.ceil(len(gaps) * .95) - 1]:.1f} ms", text)

    def paired_display_changes(self, buckets, hz, scene):
        base = buckets[hz, "base", scene]
        single = buckets[hz, "single", scene]
        self.assertEqual(len(base), len(single))

        def changes(read):
            return [100 * (read(b) / read(a) - 1) for a, b in zip(base, single)]

        return (changes(lambda r: r[1]), changes(lambda r: r[3] + r[4]),
                changes(lambda r: r[5]), changes(lambda r: r[6]))

    def test_display_comparisons_keep_the_three_modes_separate(self):
        text = performance_section("Workspace output across displays")
        prose = " ".join(text.split())
        path = RESULTS / "workspace-displays-ed62246-2026-12-18.json"
        record, buckets = self.presentation_measurements(path, "ed62246", text, [(1, 4, 2), (2, 4, 2), (0, 10, 2)])
        earlier = json.loads((RESULTS / "workspace-macos-ed62246-2026-12-18.json").read_bytes())
        for key in ("candidate", "baseline", "harness", "sample_columns"):
            self.assertEqual(record[key], earlier[key])
        for variant in ("base", "single", "grouped"):
            for field in ("producer_sha256", "helper_sha256", "probe_sha256"):
                original = next(r[field] for r in earlier["runs"] if r["variant"] == variant)
                self.assertEqual({r[field] for r in record["runs"] if r["variant"] == variant}, {original})
        for hz in (30, 75, 120):
            trials = [r for r in record["runs"] if r["results"][0]["mode_hz"] == hz and r["variant"] != "base"]
            output = [r["results"][0]["latency_ms"]["p95"] for r in trials]
            self.assertTrue(all((value > 50) == (hz == 30) for value in output))
            self.assertTrue(all(r["results"][1]["latency_ms"]["p95"] <= 100 for r in trials))
            column = record["sample_columns"].index("dispatch_to_presentation_ms")
            events = [sample[column] for r in trials for sample in r["results"][1]["samples"][3:]]
            self.assertIn(f"{sum(t > 100 for t in events)}/{len(events)} at {hz} Hz", prose)
            if hz == 30:
                self.assertIn(f"{min(output):.2f} to {max(output):.2f} ms", prose)
                self.assertIn(f"{max(events):.2f} ms at 30 Hz", prose)
            for scene in ("Output", "Input"):
                p95, cpu, rss, daemon = self.paired_display_changes(buckets, hz, scene)
                if scene == "Input" and hz in (75, 120):
                    self.assertEqual(sum(d > 10 for d in cpu), 1)
                    self.assertIn(f"{hz} Hz pair ({max(cpu):+.2f}%)", prose)
                self.assertIn(f"| {hz} Hz {scene} | {median(p95):+.1f}% | {min(p95):+.1f}% to {max(p95):+.1f}% | "
                              f"{median(cpu):+.1f}% | {median(rss):+.1f}% | {median(daemon):+.1f}% | "
                              f"{sum(d > 10 for d in daemon)}/{len(daemon)} |", text)

    def test_frame_timings_follow_the_presented_drawable(self):
        text = performance_section("Workspace presentation by frame")
        path = RESULTS / "workspace-frames-visible-ed62246-2026-12-18.json"
        record, buckets = self.presentation_measurements(
            path, "ed62246", text, [(1, 8, 2), (2, 4, 2), (0, 4, 2)], frame_harness="0ddcf8a")
        earlier = json.loads((RESULTS / "workspace-displays-ed62246-2026-12-18.json").read_bytes())
        stages = {}
        completions = []
        clocks = ["producer_ms", "draw_ms", "commit_ms", "gpu_ms", "dispatch_to_presentation_ms"]
        for run in record["runs"]:
            variant = run["variant"]
            previous = next(r for r in earlier["runs"] if r["variant"] == variant)
            for field in ("helper_sha256", "producer_sha256"):
                self.assertEqual(run[field], previous[field])
            self.assertNotEqual(run["probe_sha256"], previous["probe_sha256"])
            for scene in run["results"]:
                self.assertEqual(scene["incomplete_frames"], 0)
                rows = [dict(zip(record["sample_columns"], row)) for row in scene["samples"]]
                for row in rows:
                    self.assertIs(row["frame_limit_exceeded"], False)
                    self.assertIn(row["frame_count"], range(1, 33))
                    self.assertTrue(row["producer_ms"] <= row["draw_ms"] <= row["commit_ms"] <= row["gpu_ms"])
                    self.assertLessEqual(row["commit_ms"], row["dispatch_to_presentation_ms"])
                    self.assertEqual(row["frame"], row["first_draw_frame"])
                    self.assertEqual(row["frame"], row["first_gpu_frame"])
                    if not row["warmup"]:
                        self.assertGreaterEqual(row["dispatch_to_presentation_ms"], row["gpu_ms"])
                hz = scene["mode_hz"]
                if scene["scene"] == "output":
                    parts = [sorted(r[b] - r[a] for r in rows[3:]) for a, b in zip(clocks, clocks[1:])]
                    stages.setdefault((hz, variant), []).append(parts)
                    if variant != "base":
                        self.assertEqual(scene["latency_ms"]["p95"] > 50, hz == 30)
                    if (hz, variant) == (30, "single"):
                        completions.append(sorted(r["gpu_ms"] - r["producer_ms"] for r in rows[3:])[75])
                elif variant != "base":
                    self.assertLessEqual(scene["latency_ms"]["p99"], 100)
        self.assertIn(f"{median(completions):.2f} ms", text)
        for (hz, variant), runs in stages.items():
            pairs = [f"{median(x[39] for x in series):.2f} / {median(x[75] for x in series):.2f}"
                     for series in zip(*runs)]
            over = sum(value > 1000 / hz for run in runs for value in run[-1])
            p95 = [median(row[1] for row in buckets[hz, variant, label]) for label in ("Output", "Input")]
            self.assertIn(f"| {hz} | {variant} | {' | '.join(pairs)} | {over}/{len(runs) * 80} | "
                          f"{p95[0]:.2f} | {p95[1]:.2f} |", text)
        for hz in (30, 75, 120):
            for scene in ("Output", "Input"):
                p95, cpu, rss, daemon = self.paired_display_changes(buckets, hz, scene)
                interval = "—"
                self.assertLessEqual(max(cpu + rss), 10)
                self.assertEqual([i + 1 for i, d in enumerate(daemon) if d > 10],
                                 [3] if (hz, scene) == (75, "Input") else [])
                if (hz, scene) == (75, "Input"):
                    self.assertIn(f"{daemon[2]:.2f}% more end RSS", text)
                if hz == 30:
                    rng = random.Random(6242026)
                    samples = sorted(median(rng.choices(p95, k=8)) for _ in range(20000))
                    interval = f"{samples[499]:+.1f}% to {samples[19499]:+.1f}%"
                self.assertIn(f"| {hz} Hz {scene} | {median(p95):+.1f}% | {min(p95):+.1f}% to {max(p95):+.1f}% | "
                              f"{interval} | {median(cpu):+.1f}% | {median(rss):+.1f}% | {median(daemon):+.1f}% |", text)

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
