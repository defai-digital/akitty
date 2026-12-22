"""Reconcile the published workspace measurements without rerunning the workloads."""

from collections import Counter
from copy import deepcopy
from fractions import Fraction
import hashlib
import json
from pathlib import Path
import re
import runpy
from statistics import median
import subprocess
import sys
import tempfile
import unittest


DOCS = Path(__file__).resolve().parents[1] / "docs"
analyze_remount = runpy.run_path(str(Path(__file__).with_name("check-remount.py")))["analyze"]
duration = runpy.run_path(str(Path(__file__).with_name("check-workspace-duration.py")))


def compare_detached_growth(moving, fixed):
    """Apply the move investigation rule to one metric using exact half-byte medians."""
    def growth(measured):
        return 100 * (Fraction(measured["end_median"]) / Fraction(measured["start_median"]) - 1)

    change = growth(moving)
    gap = change - growth(fixed)
    late = moving["late_medians"]
    investigate = change > 10 and gap >= 5 and moving["late_rises"] >= 3 and late[-1] > late[0]
    return gap, investigate


class WorkspaceDuration(unittest.TestCase):
    def test_window_origin_barrier_bounds_and_counts_are_verifiable_without_a_long_run(self):
        def window(first, release, live, final, rounds, moves):
            return dict(first_complete_ns=first * 10**9, released_ns=release * 10**9,
                        first_live_send_ns=live * 10**9, final_send_ns=final * 10**9,
                        max_send_gap_ns=3 * 10**9, rounds=rounds, reattachments=moves)

        report = dict(workspaces=2, panes_per_workspace=1, requested_seconds=10, reattach_every=4,
                      elapsed_seconds=13, interval_seconds=1, result="pass", verified_output_samples=11,
                      verified_reattachments=3, verified_overlap_ns=10 * 10**9,
                      workspace_windows=[window(0, 1, 2, 11, 6, 2), window(1, 2, 3, 12, 5, 1)])
        check = duration["check_windows"]
        check(report)
        for field in ("verified_overlap_ns", "workspace_windows"):
            with self.subTest(field=field), self.assertRaises((KeyError, ValueError)):
                check({k: v for k, v in report.items() if k != field})
        for changes in (dict(verified_overlap_ns=10e9), dict(verified_overlap_ns=10**10 + 1),
                        dict(verified_output_samples=12), dict(verified_reattachments=4),
                        dict(cycles=2), dict(elapsed_seconds=11)):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                check({**report, **changes})
        for field, value in (("released_ns", True), ("first_complete_ns", 1), ("first_live_send_ns", 11 * 10**9),
                             ("max_send_gap_ns", 0), ("rounds", 2), ("reattachments", 1)):
            damaged = deepcopy(report)
            damaged["workspace_windows"][0][field] = value
            with self.subTest(field=field), self.assertRaises((RuntimeError, ValueError)):
                check(damaged)

    def test_day_one_is_retained_and_slow_drift_and_sparse_windows_are_flagged(self):
        def measure(values, omit=()):
            samples = ((i * 1800, dict(rss_kib=values[i // 12], descriptors=5, threads=2))
                       for i in range(144) if i not in omit)
            flags = []
            result = duration["summarize"](samples, 1800, "host", flags)
            return flags, result["rss_kib"]

        values = [50, 80, 90, 95] + [100] * 7 + [110]
        flags, result = measure(values)
        self.assertEqual(flags, [])
        self.assertEqual(result, dict(medians=values, increases=1, change_percent=10))
        self.assertEqual(measure(values[:-1] + [111])[0], ["host.rss_kib.growth"])
        self.assertEqual(measure(values[:4] + list(range(100, 108)))[0], ["host.rss_kib.trend"])
        self.assertEqual(measure(values, (5, 6))[0], ["host.coverage"])
        with self.assertRaises(ValueError):
            measure(values, range(12, 24))

    def test_shell_checks_preserve_the_peak_and_allow_only_the_single_child_reaper(self):
        seconds = duration["SECONDS"]
        window = dict(first_complete_ns=0, released_ns=10**6, first_live_send_ns=2 * 10**6,
                      final_send_ns=seconds * 10**9 + 2 * 10**6, max_send_gap_ns=3 * 10**9,
                      rounds=86402, reattachments=8641)
        base = dict(rss_kib=100, descriptors=5, threads=1)
        live = dict(rss_kib=230, descriptors=300, threads=140)
        report = dict(workspaces=8, panes_per_workspace=4, requested_seconds=seconds, interval_seconds=3,
                      reattach_every=10, elapsed_seconds=seconds + 1, result="pass",
                      verified_output_samples=86402 * 32, verified_reattachments=8641 * 8,
                      verified_overlap_ns=window["final_send_ns"], workspace_windows=[window.copy() for _ in range(8)],
                      input_to_snapshot_histogram_upper_ms={"10": 86402 * 32}, daemon_baseline=base,
                      daemon_peak=dict(live, rss_kib=350), daemon_after=dict(base, threads=2),
                      daemon_samples=[dict(seconds=0, **base)] +
                                     [dict(seconds=s, **live) for s in range(30, seconds + 1, 30)])
        analyze = duration["analyze"]
        measured = analyze(report)
        self.assertEqual(measured["flags"], [])
        self.assertEqual(measured["assessment"], "within budget")
        report["daemon_after"]["threads"] = 3
        report["workspace_windows"][1]["max_send_gap_ns"] = 15_000_000_001
        self.assertEqual(analyze(report)["flags"], ["shell.send_gap_including_setup", "cleanup.threads"])
        report["daemon_samples"][500]["rss_kib"] = 351
        with self.assertRaises(ValueError):
            analyze(report)

    def mounted_report(self):
        report = json.loads((DOCS / "qualification/appkit-remount-1000.json").read_bytes())
        prototype = report["samples"][0]
        report.update(rounds=1200, hold_seconds=216, elapsed_seconds=1200 * 219, verified_host_mounts=38400)
        report["samples"] = []
        for i in range(1200):
            sample = deepcopy(prototype)
            sample["round"] = i + 1
            for name, offset in (("ready", 0), ("mounted", 216), ("detached", 217)):
                sample[name]["elapsed_seconds"] = i * 219 + offset
                for process in ("host", "helper"):
                    sample[name][process]["cpu_seconds"] += i
            report["samples"].append(sample)
        return report

    def test_mounted_duration_includes_last_hold_even_after_72_elapsed_hours(self):
        report = self.mounted_report()
        for sample in report["samples"][-100:]:
            sample["mounted"]["host"]["rss_kib"] *= 2
        measured = duration["analyze"](report)
        self.assertEqual(measured["flags"], ["mounted.host.rss_kib.growth"])
        self.assertEqual(measured["remount"]["flags"], [])
        self.assertEqual(measured["assessment"], "inspect")
        for phase in ("mounted", "detached"):
            for process in ("host", "helper"):
                self.assertEqual(measured[f"{phase}.{process}"]["counts"], [100] * 12)

    def test_mounted_assessment_keeps_early_growth_visible_after_a_plateau(self):
        report = self.mounted_report()
        self.assertEqual(duration["analyze"](report)["assessment"], "within budget")
        # The host grows after the second tenth, then stays level from hour 24 onward.
        for sample in report["samples"][300:]:
            sample["detached"]["host"]["rss_kib"] *= 2
        measured = duration["analyze"](report)
        self.assertEqual(measured["flags"], [])
        self.assertEqual(measured["remount"]["flags"], ["host.rss_kib"])
        self.assertEqual(measured["assessment"], "inspect")
        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "early-growth.json"
            path.write_text(json.dumps(report))
            checker = Path(__file__).with_name("check-workspace-duration.py")
            result = subprocess.run([sys.executable, "-IB", str(checker), str(path)],
                                    capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(json.loads(result.stdout), measured)
            self.assertIn(b"remount.flags", result.stderr)
        for sample in report["samples"][-100:]:
            sample["mounted"]["host"]["rss_kib"] *= 2
        measured = duration["analyze"](report)
        self.assertEqual(measured["flags"], ["mounted.host.rss_kib.growth"])
        self.assertEqual(measured["remount"]["flags"], ["host.rss_kib"])
        self.assertEqual(measured["assessment"], "inspect")
        self.assertEqual(duration["flagged_sections"](measured), ["flags", "remount.flags"])

    def test_mounted_report_cannot_claim_success_after_incomplete_helper_cleanup(self):
        report = self.mounted_report()
        for key, extra in (("descriptors", 1), ("threads", 2)):
            with self.subTest(key=key):
                after = report["daemon_before"].copy()
                after[key] += extra
                with self.assertRaisesRegex(ValueError, "did not settle"):
                    duration["analyze"]({**report, "daemon_after": after})


class WorkspaceReports(unittest.TestCase):
    def test_optimized_shortcuts_read_the_same_live_panes_throughout_the_run(self):
        before = self.check_shortcuts_run(15, "beece34805dfe706f4005c9dbe82adb29ce43544")
        after = self.check_shortcuts_run(1, "7194aeea4215c20a95244c7ca85b11dd06a22ac1")
        for field in ("agent", "helper_sha256", "metadata_sha256"):
            self.assertEqual(before[field], after[field])
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        observed = after["samples"]
        delta = observed[-1]["host"]["rss_kib"] - observed[0]["host"]["rss_kib"]
        self.assertIn(f"{delta / 1024:.2f} MiB more resident memory", text)
        for data in (before, after):
            first_hour = [s["host"]["rss_kib"] for s in data["samples"][:len(observed)]]
            row = " | ".join(f"{value:,}" for value in (first_hour[0], max(first_hour), first_hour[-1]))
            self.assertIn(f"| `{data['source'][:7]}` | {row} |", text)

    def test_timed_app_intents_record_each_pane_and_sample_clock(self):
        data = self.check_shortcuts_run(21, "13d6a30807abba1cf26570a84267c3e926e60c03", host_descriptors=13)
        earlier = json.loads((DOCS / "qualification/app-intents-muse-1h.json").read_bytes())
        for field in ("agent", "metadata_sha256"):
            self.assertEqual(data[field], earlier[field])
        driver = runpy.run_path(str(Path(__file__).with_name("qualify-intent-workspace.py")))
        driver["check_updates"](data["updates"], data["rounds"])
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        for name in ("notifications", "snapshotReplies", "timerTicks"):
            self.assertIn(f'{sum(pane[name] for pane in data["updates"]):,}', text)
        for name in ("snapshotFailures", "queueRejections", "fallbackTransitions"):
            self.assertTrue(all(pane[name] == 0 for pane in data["updates"]))
        times = [sample["elapsed_seconds"] for sample in data["samples"]]
        self.assertTrue(0 < times[0] < times[-1] <= data["elapsed_seconds"])
        self.assertTrue(all(a < b for a, b in zip(times, times[1:])))
        gaps = [b - a for a, b in zip(times, times[1:])]
        self.assertIn(f"{min(gaps):.2f}–{max(gaps):.2f} seconds apart", text)
        for label, process in (("Host", "host"), ("Helper", "daemon"), ("Muse processes", None)):
            values = [sample[process]["rss_kib"] if process else sample["agents_rss_kib"]
                      for sample in data["samples"]]
            row = " | ".join(f"{n:,}" for n in (values[0], values[12], values[180], max(values), values[-1]))
            self.assertIn(f"| {label} | {row} |", text)

    def check_shortcuts_run(self, hours, source, *, host_descriptors=12):
        report = DOCS / f"qualification/app-intents-muse-{hours}h.json"
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"(qualification/{report.name})", text)
        data = json.loads(report.read_text())
        self.assertEqual((data["configuration"], data["modified_source"], data["result"]), ("release", False, "pass"))
        self.assertEqual(data["source"], source)
        self.assertIn(data["helper_sha256"], text)
        self.assertEqual((data["architecture"], data["macos"]), ("arm64", "27.2.1"))
        self.assertIn(data["metadata_sha256"], (DOCS / "SIRI.md").read_text())
        self.assertEqual((data["provider"], data["verified_agent_exits"]), ("echo", 4))
        self.assertEqual((data["requested_seconds"], data["interval_seconds"]), (hours * 3600, 10))
        self.assertGreaterEqual(data["elapsed_seconds"], data["requested_seconds"])
        rounds = data["requested_seconds"] // data["interval_seconds"] + 1
        self.assertEqual((data["rounds"], data["ordered_queries"], data["list_calls"]), (rounds, rounds, rounds * 2))
        self.assertEqual((data["status_calls"], data["verified_outputs"]), (rounds * 4, rounds * 4))
        self.assertEqual([s["round"] for s in data["samples"]], list(range(1, rounds + 1, 30)))
        self.check_settled(data["daemon_baseline"], data["daemon_after"])
        for key in ("rounds", "status_calls", "ordered_queries", "verified_outputs", "list_calls", "elapsed_seconds"):
            self.assertIn(f'{data[key]:,}', text)
        for sample in data["samples"]:
            self.assertGreater(sample["agents_rss_kib"], 0)
            self.assertEqual((sample["host"]["descriptors"], sample["daemon"]["descriptors"]), (host_descriptors, 51))
            for process in ["host", "daemon"]:
                for key in ["descriptors", "rss_kib", "threads"]:
                    self.assertGreater(sample[process][key], 0)
        return data

    def test_native_intents_used_the_same_linux_clients_and_all_seven_turns(self):
        self.check_native_ssh("fcdc8de", "100")
        for source in ("5cc46ac", "6bd4a64", "19f1522", "b04a815", "ed62246", "13e24d2", "8acf561", "25ee3b2",
                       "f8ffd84", "52ec221", "3483855"):
            with self.subTest(source=source):
                self.check_native_ssh(source, "0ae4889")

    def test_project_replies_cover_every_client_before_during_and_after_detach(self):
        self.check_project("6bd4a64")
        for source in ("19f1522", "b04a815", "ed62246", "13e24d2", "8acf561", "25ee3b2"):
            with self.subTest(source=source):
                self.check_project(source)
                self.check_project(source, interruption=True)

    def test_repeated_project_interruptions_preserve_all_three_clients_replies(self):
        runs = [
            ("detach-100-f8ffd84", "Window close after cleanup", 100, 1),
            ("interrupt-100-f8ffd84", "Host exit after cleanup", 100, 1),
            ("detach-24h-13e24d2", "Two-hour pauses", 12, 7200),
            ("interrupt-48h-13e24d2", "100 long pauses", 100, 1728),
            ("detach-100-dfcc3cc", "Shared group window close", 100, 1),
            ("interrupt-100-dfcc3cc", "Shared group host exit", 100, 1),
            ("detach-repeat-100-8f40f57", "Window close", 100, 1),
            ("interrupt-100-8f40f57", "Host exit", 100, 1),
            ("interrupt-100-913df25", "Earlier host exit", 100, 1),
        ]
        directory = DOCS / "qualification"
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        baseline = json.loads((directory / "appkit-project-13e24d2.json").read_bytes())
        for tag, title, count, interval in runs:
            with self.subTest(run=tag):
                mode, *_, source = tag.split("-")
                report = directory / f"appkit-project-{tag}.json"
                data = json.loads(report.read_bytes())
                command = "scripts/test-workspace-project.sh" + (" --interrupt" if mode == "interrupt" else "")
                self.assertEqual(data["command"], f"{command} --cycles {count} {interval}")
                self.assertRegex(data["source"], rf"^{source}[0-9a-f]{{33}}$")
                self.assertNotIn("modified_source", data)
                for key in ("test", "macos", "architecture"):
                    self.assertEqual(data[key], baseline[key])
                linux = data["linux_report"]
                self.assertEqual(linux["versions"], baseline["linux_report"]["versions"])
                self.assertEqual((linux["cycles"], linux["interval_seconds"]), (count, interval))
                turns = 2 * count + 1
                self.assertEqual((linux["rounds"], linux["receipts"]), (turns, 3 * turns))

                # The host times the full detached window. Each client measures
                # the gap between its receipt and the next prompt in the container.
                detached = data["detached_ms"]
                gaps = linux["client_pauses_ms"]
                clients = ("ax-code", "claude", "codex")
                self.assertEqual(set(gaps), set(clients))
                for series in (detached, *gaps.values()):
                    self.assertEqual(len(series), count)
                    self.assertTrue(all(type(ms) is int and ms >= interval * 1000 for ms in series))
                    self.assertLess(sum(series), data["xctest_seconds"] * 1000)
                self.assertIn(f"| [{title}](qualification/{report.name}) | `{source}` | {count} × {interval:,} | "
                              f"{data['xctest_seconds']:,.3f} | {sum(detached) / 1000:,.3f} | {turns} | {3 * turns} |",
                              text)
                shortest = " | ".join(f"{min(gaps[key]):,}" for key in clients)
                self.assertIn(f"| {title} | {min(detached):,} | {max(detached):,} | {shortest} |", text)

    def check_project(self, source, interruption=False):
        directory = DOCS / "qualification"
        suffix = "interrupt-" if interruption else ""
        report = directory / f"appkit-project-{suffix}{source}.json"
        data = json.loads(report.read_text())
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"(qualification/{report.name})", text)
        self.assertIn(f"{data['xctest_seconds']:.3f} s of XCTest time", text)
        self.assertEqual(data["test"], "testThreeClientsAndTwoShellsAcrossLocalProjectDetach")
        self.assertEqual(data["command"], "scripts/test-workspace-project.sh" + (" --interrupt" if interruption else ""))
        self.assertGreater(data["xctest_seconds"], 0)
        ssh = json.loads((directory / f"app-intents-ssh-{source}.json").read_text())
        for field in ("source", "macos", "architecture"):
            self.assertEqual(data[field], ssh[field])
        self.assertIn(f"{ssh['xctest_seconds']:.3f} s of XCTest time", text)
        linux = data["linux_report"]
        self.assertEqual(linux["rounds"], 3)
        self.assertEqual(linux["receipts"], 3 * linux["rounds"])
        clients = dict(ssh["linux_report"]["agent_clients"])
        clients["ax-code"] = {
            "version": "7.31.10",
            "archive_sha256": "17d1f46196e54457197ce3d61e15a291e29a02a9aeee4c94f2bf9219c0419dce",
        }
        self.assertEqual(linux["versions"], clients)

    def check_native_ssh(self, source, client_run):
        directory = DOCS / "qualification"
        report = directory / f"app-intents-ssh-{source}.json"
        self.assertIn(f"(qualification/{report.name})", (DOCS / "WORKSPACE_QUALIFICATION.md").read_text())
        data = json.loads(report.read_text())
        self.assertRegex(data["source"], rf"^{source}[0-9a-f]{{33}}$")
        self.assertEqual(data["test"], "testAppIntentsAndSSHReviewWithLinuxPTY")
        self.assertGreater(data["xctest_seconds"], 0)
        linux = data["linux_report"]
        clients = json.loads((directory / f"workspace-linux-clients-{client_run}.json").read_text())
        self.assertEqual(linux["result"], "pass")
        self.assertEqual(linux["agent_clients"], clients["agent_clients"])
        self.assertEqual(linux["verified_native_turns"], [
            "claude-code-deny", "claude-code-allow", "codex-deny", "codex-allow", "reclaim", "detach", "after-attach"
        ])

    def check_window_samples(self, name, run):
        raw = (DOCS / "qualification" / f"occluded-{name}.tsv").read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), run["samples_sha256"])
        rows = [list(map(int, line.split(b"\t"))) for line in raw.splitlines()]
        self.assertEqual(len(rows), 1000)
        previous = 0
        for index, (ordinal, elapsed, delay, threads, rss) in enumerate(rows, 1):
            self.assertEqual(ordinal, index)
            self.assertGreater(min(delay, threads, rss), 0)
            self.assertGreaterEqual(elapsed - previous, delay + 100_000_000)
            previous = elapsed
        self.assertEqual(run["elapsed_seconds"], round(previous / 1e9, 3))
        for field, column in (("threads", 3), ("rss_kib", 4)):
            values = [row[column] for row in rows]
            self.assertEqual(run[field], dict(min=min(values), max=max(values), early=median(values[100:200]),
                                               late=median(values[900:])))
        delays = sorted(row[2] for row in rows)
        self.assertEqual(run["observed_ms_p50_p95_p99_max"],
                         [round(delays[rank - 1] / 1e6, 3) for rank in (500, 950, 990, 1000)])

    def test_occluded_window_results_match_raw_samples_and_keep_the_transient_peaks(self):
        report = DOCS / "qualification" / "appkit-window-lifetimes-f8ffd84.json"
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"(qualification/{report.name})", text)
        data = json.loads(report.read_bytes())
        probe = DOCS.parent / "benchmarks" / "workspace-occluded.swift"
        self.assertEqual(hashlib.sha256(probe.read_bytes()).hexdigest(), data["probe_sha256"])
        self.assertEqual(data["sample_fields"], ["round", "elapsed_ns", "observed_detach_ns", "threads", "rss_kib"])
        self.assertEqual(data["minimum_delay_before_sampling_ms"], 100)
        runs = data["runs"]
        self.assertEqual(set(runs), {"8f40f57-normal", "8f40f57-strict", "8f40f57-trace-a", "8f40f57-trace-b",
                                     "96571df-normal", "96571df-strict", "f8ffd84-normal"})
        self.assertEqual(len({r["samples_sha256"] for r in runs.values()}), len(runs))
        peaks = set()
        for name, run in runs.items():
            with self.subTest(run=name):
                self.assertRegex(run["source"], rf"^{name.split('-')[0]}[0-9a-f]{{33}}$")
                self.assertEqual(run["rounds"], 1000)
                self.assertGreaterEqual(run["xctest_seconds"], run["elapsed_seconds"])
                self.assertRegex(run["debug_helper"], r"^[0-9a-f]{64}$")
                self.check_window_samples(name, run)
                t, r = run["threads"], run["rss_kib"]
                growth = round(100 * (r["late"] / r["early"] - 1), 3)
                self.assertEqual(growth, run["rss_change_percent"])
                flags = {"thread_growth": t["late"] - t["early"] > 2, "peak": t["max"] >= 80,
                         "rss_growth": r["late"] > 1.1 * r["early"]}
                self.assertEqual(flags, run["flags"])
                self.assertFalse(flags["thread_growth"] or flags["rss_growth"])
                if flags["peak"]:
                    peaks.add(name)
                delay = run["observed_ms_p50_p95_p99_max"]
                self.assertIn(f"| {name} | {run['xctest_seconds']:.3f} | {t['max']} | {r['early']:,.0f} | "
                              f"{r['late']:,.0f} | {growth:+.3f}% | {delay[1]:.3f} | {delay[3]:.3f} | "
                              f"{'Peak' if flags['peak'] else 'None'} |", text)
        self.assertEqual(peaks, {"8f40f57-normal", "8f40f57-trace-a"})

    def test_host_controls_distinguish_object_retention_from_child_lifetime(self):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        data = json.loads((DOCS / "qualification" / "appkit-window-lifetimes-f8ffd84.json").read_bytes())
        traces = data["thread_samples"]
        stall = data["earlier_stall"]["checkpoints"]
        self.assertEqual((stall["resume"], stall["held"], stall["run"]), (79, 160, 159))
        self.assertEqual(traces["stalled"]["most_ticks"], 313)
        self.assertEqual(traces["stalled"]["animation_at_every_tick"], 80)
        self.assertEqual(traces["trace-a-spike"]["animation_at_every_tick"], 0)
        self.assertEqual(traces["trace-a-spike"]["distinct_workspace_power_queues"], 490)
        self.assertEqual(data["observer_iterations"], [0, 20, 200, 1000])
        self.assertEqual(data["observer_controls"]["wake"], data["observer_iterations"])
        self.assertEqual(data["observer_controls"]["once"], [0, 1, 1, 1])
        self.assertEqual(data["five_pane_rounds"], [1, 20, 100, 200])
        trials = data["five_pane_trials"]
        self.assertTrue(trials["reverse-baseline"]["production_source"].startswith("dfcc3cc"))
        self.assertEqual(trials["combined"]["production_source"], data["runs"]["96571df-normal"]["source"])
        self.assertEqual(trials["forwarded"]["draft_patch_sha256"], trials["reverse-forwarded"]["draft_patch_sha256"])
        for key in ("baseline", "forwarded"):
            self.assertEqual(trials[key]["notifiers"], trials[f"reverse-{key}"]["notifiers"])
        for key, label in [("reverse-baseline", "`dfcc3cc`"), ("reverse-forwarded", "Single observer draft"),
                           ("combined", "`96571df`")]:
            groups = [trials[key][field] for field in ("notifiers", "task_objects", "file_handle_objects")]
            columns = " | ".join(", ".join(map(str, group)) for group in groups)
            self.assertIn(f"| {label} | {columns} |", text)
        self.assertEqual(trials["combined"]["descriptors"], [17] * 4)
        self.assertEqual(trials["combined"]["children"], [1] * 4)
        controls = data["launch_controls_after_3s"]
        self.assertEqual(data["launch_control_fields"], ["weak_process_objects", "weak_file_handle_objects",
                                                         "live_child_pids"])
        self.assertTrue(all(row[2] == 0 for mode in controls.values() for row in mode.values()))
        for end in ("eof", "signal"):
            self.assertEqual(controls["current"][end], [80, 80, 0])
            self.assertEqual(controls["noop"][end], [0, 0, 0])
        self.assertEqual({k: sum(v) for k, v in data["shell_warnings_per_1200"].items()},
                         {"baseline": 19, "candidate": 0})
        self.assertEqual(data["warning_lengths_bytes"], [59] * 19)
        transcript = data["transcript_stops"]
        self.assertEqual((transcript["pane"], transcript["turn"], transcript["rows"], transcript["mismatch_bytes"]),
                         (2, 1, 3, 53))
        self.assertEqual(transcript["original_cause"], "unknown")
        self.assertIs(transcript["synthetic_warning_rejected"], True)

    def test_appkit_recovery_accounts_for_every_interrupted_host(self):
        self.check_recovery("e74733e", "appkit-recovery-100.json")
        for source in ("19f1522", "ed62246", "e034fb3", "10e7a69", "8acf561", "25ee3b2",
                       "8f40f57", "f8ffd84", "52ec221", "2b453d0", "3483855"):
            with self.subTest(source=source):
                self.check_recovery(source, f"appkit-recovery-100-{source}.json")

    def check_recovery(self, source, filename):
        report = DOCS / "qualification" / filename
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"(qualification/{report.name})", text)
        data = json.loads(report.read_text())
        self.assertEqual((data["configuration"], data["modified_source"], data["result"]), ("release", False, "pass"))
        self.assertEqual((data["schema"], data["workspaces"], data["panes_per_workspace"], data["interruptions"]),
                         (1, 8, 4, 100))
        self.assertRegex(data["source"], rf"^{source}[0-9a-f]{{33}}$")
        self.assertIn(data["source"][:7], text)
        self.assertRegex(data["fixture_sha256"], r"^[0-9a-f]{64}$")
        self.assertRegex(data["helper_sha256"], r"^[0-9a-f]{64}$")
        self.assertTrue(any(source in row and data["helper_sha256"] in row for row in text.splitlines()))
        if source in ("e74733e", "8acf561", "2b453d0"):
            cycles = json.loads((report.parent / f"workspace-macos-cycles-{source}.json").read_text())
            self.assertEqual(data["helper_sha256"], cycles["helper_sha256"])
        shells = data["workspaces"] * data["panes_per_workspace"]
        self.assertEqual(data["verified_shells"], shells)
        self.assertEqual(data["verified_host_mounts"], (data["interruptions"] + 1) * shells)
        lifetimes, shutdown = data["host_lifetime_seconds"], data["end_workspace_seconds"]
        self.assertEqual(len(lifetimes), data["interruptions"] + 1)
        self.assertEqual(len(shutdown), data["workspaces"])
        self.assertTrue(all(value > 0 for value in lifetimes + shutdown))
        self.assertGreaterEqual(data["elapsed_seconds"], sum(lifetimes + shutdown))
        for value in (min(lifetimes), median(lifetimes), max(lifetimes), data["elapsed_seconds"]):
            self.assertIn(f"{value:.3f} s", text)
        self.assertIn(f"{min(shutdown)*1000:.0f}–{max(shutdown)*1000:.0f} ms", text)
        self.check_settled(data["daemon_before"], data["daemon_after"])

    def test_sparkle_replacement_kept_the_old_daemon_and_shell_until_explicit_end(self):
        name = "qualification/sparkle-workspace-273-280.json"
        report = json.loads((DOCS / name).read_bytes())
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"({name})", text)
        self.assertEqual((report["from"], report["to"], report["result"], report["shells"]),
                         ("2.7.3", "2.8.0", "pass", 1))
        self.assertEqual(report["restored_markers"], ["before", "detached", "installed"])
        for item in ("same_socket", "same_daemon", "same_shell", "fresh_input",
                     "empty_registry_after_end", "no_children_after_end"):
            self.assertIs(report[item], True)
        events = report["sparkle"]
        self.assertEqual([event for event in events if event in {"found", "downloading", "extracting", "ready_to_install"}],
                         ["found", "downloading", "extracting", "ready_to_install"])
        self.assertTrue(set(events).isdisjoint({"error", "timeout", "unexpected_permission_request"}))
        self.assertNotEqual(report["previous_helper_sha256"], report["next_helper_sha256"])
        self.assertIn(report["previous_helper_sha256"], (DOCS / "COMPATIBILITY.md").read_text())
        self.assertIn(report["next_helper_sha256"], text)

    def test_signed_281_upgrade_preserved_five_shells_across_three_tabs(self):
        name = "qualification/sparkle-workspace-280-281.json"
        report = json.loads((DOCS / name).read_bytes())
        prior = json.loads((DOCS / "qualification/sparkle-workspace-273-280.json").read_bytes())
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"({name})", text)
        self.assertEqual((report["from"], report["to"], report["result"]), ("2.8.0", "2.8.1", "pass"))
        self.assertEqual(report["previous_helper_sha256"], prior["next_helper_sha256"])
        self.assertNotEqual(report["previous_helper_sha256"], report["next_helper_sha256"])
        self.assertEqual(report["tab_sizes"], [2, 2, 1])
        self.assertEqual(report["shells"], sum(report["tab_sizes"]))
        self.assertEqual(report["restored_markers"], ["before", "detached", "installed"])
        self.assertEqual(report["verified_markers"], report["shells"] * (len(report["restored_markers"]) + 1))
        for field in ("same_workspace", "same_socket", "same_daemon", "same_shell", "same_layout_and_selection",
                      "fresh_input", "empty_registry_after_end", "no_children_after_end"):
            self.assertIs(report[field], True)
        self.assertEqual(report["sparkle"], prior["sparkle"])

    def test_signed_helper_reattachment_and_cleanup_in_three_layouts(self):
        for previous, current in (("273", "280"), ("280", "281")):
            with self.subTest(version=current):
                self.check_signed_helper(previous, current)

    def check_signed_helper(self, previous, current):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        upgrade = json.loads((DOCS / f"qualification/sparkle-workspace-{previous}-{current}.json").read_bytes())
        for variant, groups, cycles, interval, step in (
            ("grouped", 8, 1, .5, 3), ("single", 32, 1, 1, 1), ("churn", 4, 100, .5, 3)
        ):
            with self.subTest(workload=variant):
                path = DOCS / "qualification" / f"workspace-macos-signed-{current}-{variant}.json"
                data = json.loads(path.read_bytes())
                self.assertEqual(data["helper_sha256"], upgrade["next_helper_sha256"])
                self.assertEqual((data["workspaces"], data["panes_per_workspace"], data.get("cycles", 1)),
                                 (groups, 32 // groups, cycles))
                self.assertEqual((data["interval_seconds"], data["reattach_every"]), (interval, step))
                self.assertEqual(data["verified_output_samples"], sum(data["input_to_snapshot_histogram_upper_ms"].values()))
                if cycles == 1:
                    self.assertGreaterEqual(data["verified_reattachments"], 1000)
                    self.assertGreaterEqual(data["verified_overlap_ns"], (60 if groups == 32 else 300) * 10**9)
                else:
                    self.assertEqual(data["seconds_per_cycle"], 2)
                    self.assertEqual([p["cycle"] for p in data["cycle_samples"]], list(range(1, cycles + 1)))
                    self.assertEqual({(p["descriptors"], p["threads"]) for p in data["cycle_samples"]}, {(5, 2)})
                    for index in (0, 9, 99):
                        self.assertIn(f'{data["cycle_samples"][index]["rss_kib"]:,} KiB', text)

    def test_eleven_hour_runs_use_the_signed_mac_helper_and_corresponding_linux_build(self):
        directory = DOCS / "qualification"
        for platform, name, reference in (
            ("Darwin", "macos-signed", "workspace-macos-signed-280-grouped"),
            ("Linux", "linux", "appkit-ssh-reconnects-3483855"),
        ):
            with self.subTest(platform=platform):
                data = json.loads((directory / f"workspace-{name}-280-11h.json").read_bytes())
                build = json.loads((directory / f"{reference}.json").read_bytes())
                self.assertEqual(data["helper_sha256"], build["helper_sha256"])
                self.assertEqual((data["platform"], data["workspaces"], data["panes_per_workspace"]),
                                 (platform, 4, 8))
                self.assertEqual((data["requested_seconds"], data["interval_seconds"], data["reattach_every"]),
                                 (39_600, 6, 10))
                duration["check_windows"](data)
                self.assertGreaterEqual(data["verified_overlap_ns"], 39_600 * 10**9)
                self.assertGreaterEqual(data["verified_reattachments"], 1000)

    def test_native_remount_recovers_every_original_pane_and_releases_the_views(self):
        self.check_remount("appkit-remount-1000.json", 1000, 8, 0)

    def test_longer_attachments_keep_the_original_shells_and_split_geometry(self):
        self.check_remount(
            "appkit-remount-19h.json", 1200, 2, 57, source="c708fca", schema=1,
            helper="46a153dae68a1c89b58c413b8abdb82c3bba3ab79ee0556e8983031cc8bce633")
        self.check_remount(
            "appkit-remount-fixed64.json", 1000, 8, 64, source="28feaf0", schema=1,
            helper="46a153dae68a1c89b58c413b8abdb82c3bba3ab79ee0556e8983031cc8bce633")
        data = self.check_remount(
            "appkit-remount-stacks.json", 1000, 8, 36, source="10647a8", schema=4,
            helper="8f4b4dd94a099b1ef41b6b3fa48414d61afc9fbbbc508ecea712a83d5e12544a")
        self.assertEqual(data["verified_host_mounts"], 32000)

    def test_72_hours_of_stacked_splits_keep_both_memory_checks(self):
        data = self.check_remount(
            "appkit-remount-stacks72.json", 1200, 8, 216, source="ed62246", schema=4,
            helper="384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd",
            flags=("host.rss_kib",))
        self.assertEqual(data["verified_host_mounts"], 38400)
        self.assertEqual(data["rounds"] * data["hold_seconds"], 72 * 3600)
        result = duration["analyze"](data)
        self.assertEqual(result["assessment"], "inspect")
        self.assertEqual(result["remount"]["flags"], ["host.rss_kib"])
        self.assertEqual(result["flags"], ["mounted.host.rss_kib.trend", "detached.host.rss_kib.trend"])
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        for phase, timing in (("mounted", "before"), ("detached", "after")):
            for who in ("host", "helper"):
                values = [s[phase][who]["rss_kib"] for s in data["samples"]]
                blocks = [median(values[i:i + 100]) for i in range(0, len(values), 100)]
                self.assertEqual(result[f"{phase}.{who}"]["rss_kib"]["medians"], blocks)
                change = 100 * (blocks[-1] / blocks[4] - 1)
                rises = sum(b > a for a, b in zip(blocks[4:], blocks[5:]))
                self.assertIn(f"| {who.title()} {timing} detach | {blocks[4]:,.0f} → {blocks[-1]:,.0f} | "
                              f"{change:+.3f}% | {rises}/7 |", text)

    def test_long_mixed_starters_restore_all_four_pairs_of_projects(self):
        helper = "2661dbc9345a3605abeb2c6544d303574e4418fba692e1f679a79dd3c50bfce2"
        for run, sha, hold in (("starters", "2f3cbc9", 60), ("direct", "26ecba1", 60), ("tabs", "6bd4a64", 56)):
            with self.subTest(run=run):
                data = self.check_remount(f"appkit-remount-{run}.json", 1000, 8, hold,
                                          source=sha, helper=helper, schema=2)
                self.assertEqual(data["starter_pane_counts"], [3, 5] * 4)

    def test_held_pane_moves_retain_the_host_rss_warning_and_late_growth(self):
        data = self.check_remount(
            "appkit-remount-held-moves.json", 1000, 8, 42, source="4a1a745", moves=12000,
            helper="ec1d9f6b2b636fad8a3e3160d05fbb6ecdb895cf84dc7b518d870bb0198f4684", flags=["host.rss_kib"])
        resident = [sample["detached"]["host"]["rss_kib"] for sample in data["samples"]]
        late = [median(resident[i:i + 100]) for i in range(500, 1000, 100)]
        self.assertTrue(all(a < b for a, b in zip(late, late[1:])))
        self.assertIn("| Resident KiB | " + " | ".join(f"{v:g}" for v in late) + " |",
                      (DOCS / "WORKSPACE_QUALIFICATION.md").read_text())

    def test_two_projects_keep_the_same_eight_shells_across_detach(self):
        data = self.check_remount(
            "appkit-remount-project-pair.json", 1000, 2, 2, source="ed62246", schema=2,
            helper="384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd")
        self.assertEqual(data["starter_pane_counts"], [3, 5])
        self.assertEqual(data["verified_host_mounts"], 8000)

    def test_display_change_build_checks_the_restored_layout_on_every_mount(self):
        helper = "5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2"
        starters = self.check_remount("appkit-remount-launch-starters.json", 1000, 2, 2,
                                      source="25ee3b2", helper=helper, schema=2)
        self.assertEqual(starters["starter_pane_counts"], [3, 5])
        self.assertEqual(starters["verified_host_mounts"], 8000)
        stacks = self.check_remount("appkit-remount-launch-stacks.json", 1000, 8, 0,
                                    source="25ee3b2", helper=helper, schema=4)
        self.assertEqual(stacks["verified_host_mounts"], 32000)
        for data in (starters, stacks):
            after = data["daemon_after"]
            self.assertEqual((after["descriptors"], after["threads"]), (6, 2))
        rss = [s["detached"]["helper"]["rss_kib"] for s in stacks["samples"]]
        first, later = median(rss[10:20]), median(rss[90:100])
        change = 100 * (later / first - 1)
        self.assertGreater(change, 10)
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"{change:.3f}% increase, from {first:,g} to {later:,g} KiB", " ".join(text.split()))

    def test_moving_growth_uses_unrounded_percentage_points_and_strict_late_increases(self):
        def compare(last, control, prefix=(101, 102, 102, 103)):
            late = [*prefix, last]
            moving = dict(start_median=100, end_median=last, late_medians=late,
                          late_rises=sum(b > a for a, b in zip(late, late[1:])))
            return compare_detached_growth(moving, dict(start_median=100, end_median=control))

        self.assertEqual(compare(110, 90), (20, False))
        self.assertEqual(compare(111, 106), (5, True))
        self.assertEqual(compare(111, 90), (21, True))
        self.assertFalse(compare(111, 106, (101, 101, 101, 103))[1])
        self.assertFalse(compare(111, 106, (111, 112, 113, 114))[1])
        moving = dict(start_median=500000, end_median=560000, late_rises=4,
                      late_medians=[520000, 530000, 540000, 550000, 560000])
        fixed = dict(start_median=500000, end_median=535000.5)
        gap, investigate = compare_detached_growth(moving, fixed)
        self.assertEqual(f"{float(gap):.3f}", "5.000")
        self.assertFalse(investigate)
        fixed["end_median"] = 500000
        for last, expected in ((549999.5, False), (550000, False), (550000.5, True)):
            moving["end_median"] = moving["late_medians"][-1] = last
            self.assertEqual(compare_detached_growth(moving, fixed)[1], expected)

    def check_memory_pair(self, tag, label, source, helper, moving, fixed):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        builds, memory = [], []
        for mode, suffix, moves, (fixture, flags) in (
            ("moving", "moves", 12000, moving), ("fixed", "fixed", 0, fixed)
        ):
            filename = f"appkit-remount-memory-{tag}-{suffix}.json"
            data = self.check_remount(filename, 1000, 8, 42, source=source, helper=helper, moves=moves,
                                      schema=3 if moves else 1, flags=flags)
            self.assertEqual(data["fixture_sha256"], fixture)
            builds.append((data["source"], data["macos"], data["architecture"]))
            workload = f"{label} {mode}"
            self.assertIn(f"| [{workload}](qualification/{filename}) |", text)
            self.check_memory_table(workload, data)
            summary = analyze_remount(data)
            memory.append(summary["host_memory"])
            before, after = data["daemon_before"], data["daemon_after"]
            changes = [f"{before[k]} → {after[k]}" for k in ("descriptors", "threads", "rss_kib")]
            warnings = ", ".join(f"`{field}`" for field in flags) or "None"
            self.assertIn("| " + " | ".join([workload, *changes, warnings]) + " |", text)
            for process in ("host", "helper"):
                stats = summary[process]
                cells = [f"{workload} {process}"]
                for key in ("rss_kib", "descriptors", "threads"):
                    pair = stats[key]
                    cells.append(f"{pair['start_median']:g} → {pair['end_median']:g}")
                    if key == "rss_kib":
                        cells.extend([f"{pair['change_percent']:+.3f}%", str(pair["peak"])])
                cells.append(f"{stats['active_cpu_percent']:.3f}%")
                self.assertIn("| " + " | ".join(cells) + " |", text)
        self.assertEqual(builds[0], builds[1])
        first, second = memory

        def late(stats):
            values = stats["late_medians"]
            self.assertEqual(len(values), 5)
            self.assertEqual(stats["late_rises"], sum(b > a for a, b in zip(values, values[1:])))
            return ", ".join(f"{v / 2**20:.2f}" for v in values) + f" ({stats['late_rises']}/4)"

        for key, name in (("footprint_bytes", "Footprint"), ("malloc_in_use_bytes", "Malloc in use")):
            gap, investigate = compare_detached_growth(first[key], second[key])
            self.assertIn(f"| `{source}` | {name} | {float(gap):+.3f} | {late(first[key])} | "
                          f"{late(second[key])} | {'Yes' if investigate else 'No'} |", text)

    def test_long_remount_pairs_keep_the_individual_flags_and_move_investigations(self):
        self.check_memory_pair(
            "long", "Long", "ed78b71",
            "384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd",
            ("294aea1487fb5c8a5038fb82d8e3694e9b7ddc38b16f51c908254a6a303d23f4",
             ["host_memory.footprint_bytes", "host_memory.malloc_in_use_bytes", "host.rss_kib"]),
            ("bbccb8c24b4046b61b56220e1ca98359b6842ed96718744e7adf4786f83dabff",
             []),
        )
        self.check_memory_pair(
            "after", "Long cleanup", "f8ffd84",
            "5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2",
            ("04188a04413afcd3800b6d5ecae1da128cceb2314e7a014ca4fc161b3baab23d",
             []),
            ("55d2cb951418d6b8e35acf0daafc614006d55272d5a2ae14bca4bb1cf8eaac12",
             []),
        )

    def test_memory_counter_trials_distinguish_footprint_from_rss_growth(self):
        debug = "93f9448625780008b709c3c918bf0f5dde1b4f118c0c3dfa74606b47d9a5da5c"
        release = "384bde77b4f7f783830bd7f5dc686b37d0783f35bb4a69af13762cf0754525cd"
        cleanup = "5c88a0a402e877068aacd9b3715993cd8e91c5b3eda4c50319b52fccd583b4c2"
        for run, label, sha, helper, moves, flags in (
            ("trial-moves", "Draft moving", "601f37c", debug, 150, []),
            ("trial-fixed", "Draft fixed", "63db8e0", debug, 0, ["host_memory.footprint_bytes"]),
            ("quick-moves", "Release moving", "ed78b71", release, 150, []),
            ("quick-fixed", "Release fixed", "ed78b71", release, 0, []),
            ("cleanup-moves", "Cleanup moving", "f8ffd84", cleanup, 150, []),
            ("cleanup-fixed", "Cleanup fixed", "f8ffd84", cleanup, 0, []),
            ("glass-moves", "Overlay moving", "52ec221", cleanup, 150, []),
            ("glass-fixed", "Overlay fixed", "52ec221", cleanup, 0, []),
        ):
            with self.subTest(run=run):
                data = self.check_remount(f"appkit-remount-memory-{run}.json", 100, 1, 0,
                                          source=sha, helper=helper, schema=3 if moves else 1, moves=moves,
                                          debug=helper == debug, modified=helper == debug, flags=flags)
                self.check_memory_table(label, data)
                if helper != debug:
                    memory = analyze_remount(data)["host_memory"]
                    for field in ("malloc_blocks_in_use", "malloc_in_use_bytes"):
                        self.assertEqual(memory[field]["late_rises"], 4)

    def check_memory_table(self, label, data):
        self.assertEqual(data["host_memory_schema"], 1)
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        window = data["rounds"] // 10
        windows = [data["samples"][window:2 * window], data["samples"][-window:]]

        def medians(phase, metric, scale):
            return [median(row[phase]["host_memory"][metric] for row in part) / scale for part in windows]

        first, last = medians("mounted", "footprint_bytes", 2**20)
        cells = [label, f"{first:.2f} → {last:.2f}"]
        for key in ("footprint_bytes", "malloc_in_use_bytes", "malloc_allocated_bytes", "malloc_blocks_in_use"):
            first, last = medians("detached", key, 1 if key == "malloc_blocks_in_use" else 2**20)
            cells.append(f"{first:.2f} → {last:.2f} ({100 * (last - first) / first:+.3f}%)")
        self.assertIn("| " + " | ".join(cells) + " |", text)

    def test_repeated_pane_moves_preserve_the_debug_growth_findings(self):
        for run, moves in (("fixed", 0), ("moving", 12000)):
            with self.subTest(run=run):
                self.check_remount(f"appkit-remount-{run}.json", 1000, 8, 0, source="4a1a745", moves=moves,
                                   helper="ec1d9f6b2b636fad8a3e3160d05fbb6ecdb895cf84dc7b518d870bb0198f4684")
        for run, moves in (("early", 1200), ("fixed", 0), ("moving", 1200)):
            with self.subTest(debug=run):
                self.check_remount(f"appkit-remount-debug-{run}.json", 100, 8, 0, source="97a04be", moves=moves,
                                   helper="80f97a0f4d69ab5e9eb765e12cbd439715545247c8c9d5b1c2da8e3fd6b2ce99",
                                   debug=True, modified=True, flags=("helper.rss_kib",))

    def test_moving_and_fixed_views_on_the_same_revision_in_both_builds(self):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        for build, helper in (("release", "8f4b4dd94a099b1ef41b6b3fa48414d61afc9fbbbc508ecea712a83d5e12544a"),
                              ("debug", "3837209953415d9b8617e87d4803981fd7fdb219dac756c3b8fcfa56f284732f")):
            for run, moves in (("fixed", 0), ("moving", 12000)):
                with self.subTest(build=build, run=run):
                    filename = f"appkit-remount-match-{build}-{run}.json"
                    data = self.check_remount(filename, 1000, 8, 0, source="10647a8", helper=helper, moves=moves,
                                              debug=build == "debug")
                    rss = [s["detached"]["helper"]["rss_kib"] for s in data["samples"]]
                    first, later = median(rss[10:20]), median(rss[90:100])
                    delta = 100 * (later / first - 1)
                    self.assertGreater(delta, 10)
                    self.assertIn(f"| {build.title()} {run} | {first:g} → {later:g} | {delta:+.3f}% | "
                                  f"{median(rss[450:500]):g} | {median(rss[900:]):g} |", text)

    def test_remount_distinguishes_uniform_and_mixed_workspaces_with_identical_totals(self):
        uniform = json.loads((DOCS / "qualification/appkit-remount-1000.json").read_bytes())
        mixed = dict(uniform, schema=2, starter_pane_counts=[3, 5] * 4)
        del mixed["panes_per_workspace"]
        self.assertEqual(analyze_remount(mixed), analyze_remount(uniform))
        for report in (dict(uniform, panes_per_workspace=4.0), dict(uniform, starter_pane_counts=None),
                       dict(mixed, schema=1), dict(mixed, schema=3), dict(mixed, panes_per_workspace=4),
                       dict(mixed, starter_pane_counts=[3.0, 5] * 4), dict(mixed, starter_pane_counts=[5, 3] * 4),
                       dict(mixed, starter_pane_counts=[4] * 8), dict(mixed, starter_pane_counts=None),
                       dict(mixed, starter_pane_counts=[3, 5]), dict(mixed, workspaces=10**10)):
            with self.assertRaises(ValueError):
                analyze_remount(report)

    def test_moved_panes_require_the_expected_sequence_and_total(self):
        base = json.loads((DOCS / "qualification/appkit-remount-1000.json").read_bytes())
        # Exercise the validator with five synthetic rounds, ending on an odd
        # round. Keep the actual published report and its schema unchanged.
        samples = [dict(row, pane_moves=n) for row, n in zip(base["samples"], [16, 8, 16, 8, 16])]
        moved = dict(base, schema=3, samples=samples, rounds=5, verified_host_mounts=160, verified_pane_moves=64)
        self.assertEqual(analyze_remount(moved)["pane_moves"], 64)
        even = [dict(row, pane_moves=16 if i % 2 == 0 else 8) for i, row in enumerate(base["samples"][:100])]
        summary = analyze_remount(dict(moved, rounds=100, samples=even, verified_host_mounts=3200,
                                       verified_pane_moves=1200))
        self.assertEqual((summary["pane_moves"], summary["window"]), (1200, 10))
        swapped = [dict(samples[0], pane_moves=8), dict(samples[1], pane_moves=16)] + samples[2:]
        for candidate in (dict(moved, schema=1), dict(moved, schema=2),
                          dict(moved, starter_pane_counts=[3, 5] * 4), dict(moved, samples=samples[:-1]),
                          dict(moved, verified_pane_moves=64.0), dict(moved, verified_pane_moves=65),
                          dict(moved, samples=swapped), dict(moved, samples=[base["samples"][0]] + samples[1:]),
                          dict(moved, samples=[dict(samples[0], pane_moves=16.0)] + samples[1:])):
            with self.assertRaises((ValueError, RuntimeError)):
                analyze_remount(candidate)

    def test_stacked_frames_require_every_tab_row_and_actual_divider(self):
        base = json.loads((DOCS / "qualification/appkit-remount-1000.json").read_bytes())
        layouts = [
            dict(selected=3, tabs=[dict(panes=[1, 3, 2, 4], focused=3, weights=[7, 13], row_weights=[[1, 3], [7, 3]])]),
            dict(selected=2, tabs=[dict(panes=[1, 3, 2, 4], focused=2, weights=[3, 2], row_weights=[[2, 5, 3], [1]])]),
            dict(selected=4, tabs=[dict(panes=[1, 4, 2, 3], focused=4, weights=[1], row_weights=[[5, 6, 4, 7]])]),
            dict(selected=1, tabs=[dict(panes=[1], focused=1, weights=[1]),
                                   dict(panes=[2, 4, 3], focused=4, weights=[3, 7], row_weights=[[7, 3], [1]])]),
        ]
        # Synthetic tab-relative points, independent of the real display size.
        frames = [
            [dict(focused=3, selected=True, size=[201, 101], dividers=[1, 1, 1],
                  panes=[[1, 0, 0, 70, 25], [3, 0, 26, 70, 75], [2, 71, 0, 130, 70], [4, 71, 71, 130, 30]])],
            [dict(focused=2, selected=True, size=[201, 102], dividers=[1, 1, 0],
                  panes=[[1, 0, 0, 120, 20], [3, 0, 21, 120, 50], [2, 0, 72, 120, 30], [4, 121, 0, 80, 102]])],
            [dict(focused=4, selected=True, size=[201, 223], dividers=[1, 1],
                  panes=[[1, 0, 0, 201, 50], [4, 0, 51, 201, 60], [2, 0, 112, 201, 40], [3, 0, 153, 201, 70]])],
            [dict(focused=1, selected=True, size=[201, 101], dividers=[1, 0], panes=[[1, 0, 0, 201, 101]]),
             dict(focused=4, selected=False, size=[201, 101], dividers=[1, 1, 0],
                  panes=[[2, 0, 0, 60, 70], [4, 0, 71, 60, 30], [3, 61, 0, 140, 101]])],
        ]
        row = dict(base["samples"][0], stack_frames=frames + deepcopy(frames))
        report = dict(base, schema=4, stack_layouts=layouts * 2, rounds=1, samples=[row], verified_host_mounts=32)
        self.assertEqual(analyze_remount(report)["pane_frames"], 32)
        encode = runpy.run_path(str(Path(__file__).with_name("qualify-workspace-recovery.py")))["encode_report"]
        full = dict(report, rounds=2000, samples=[dict(row, round=i) for i in range(1, 2001)])
        self.assertLess(len(encode(full).encode()), 16 * 1024 * 1024)
        self.assertEqual(json.loads(encode(report)), report)
        counted = deepcopy(row)
        for phase in ("ready", "mounted", "detached"):
            counted[phase]["host_memory"] = dict(footprint_bytes=2**50 - 1, malloc_allocated_bytes=2**50 - 1,
                                                  malloc_in_use_bytes=2**50 - 1, malloc_blocks_in_use=2**32 - 1)
        self.assertLess(len(json.dumps(counted).encode()), 8192)
        self.assertEqual(analyze_remount(dict(report, host_memory_schema=1, samples=[counted]))["pane_frames"], 32)
        largest = dict(full, host_memory_schema=1, samples=[dict(counted, round=i) for i in range(1, 2001)])
        self.assertLess(len(encode(largest).encode()), 16 * 1024 * 1024)
        for invalid in (dict(report, schema=1), dict(report, stack_layouts=layouts),
                        dict(report, samples=base["samples"][:1]), dict(report, verified_pane_moves=0),
                        dict(report, samples=[dict(row, stack_frames=frames)])):
            with self.assertRaises((ValueError, RuntimeError)):
                analyze_remount(invalid)
        cases = [
            (7, (), []), (0, (0, "panes"), frames[0][0]["panes"][::-1]),
            (4, (0, "panes"), []), (5, (0, "dividers"), [1, 1]),
            (2, (0, "size", 0), 0), (3, (1, "dividers", 2), 1),
            (0, (0, "panes", 0, 0), True), (0, (0, "panes", 0, 2), 0.5),
            (0, (0, "panes", 0, 0), 1.0), (3, (1, "focused"), 3), (3, (0, "focused"), True),
            (7, (1, "selected"), True), (3, (0, "selected"), 1), (1, (0, "selected"), False),
            (3, (0,), dict(focused=1, selected=True, size=[4, 3], dividers=[1, 0], panes=[[1, 0, 0, 4, 3]])),
            (2, (0, "panes", 0, 3), float("nan")), (6, (0, "panes", 1, 4), 61.5),
            (3, (1, "panes", 2, 1), 60),
        ]
        for group, keys, value in cases:
            with self.subTest(group=group, field=keys):
                invalid = deepcopy(report)
                target = invalid["samples"][0]["stack_frames"]
                path = (group, *keys)
                for key in path[:-1]:
                    target = target[key]
                target[path[-1]] = value
                with self.assertRaises(RuntimeError):
                    analyze_remount(invalid)

    def check_remount(self, filename, rounds, groups, hold, *, source="c708fca", helper=None,
                      moves=0, schema=None, debug=False, modified=False, flags=()):
        data = json.loads((DOCS / "qualification" / filename).read_bytes())
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f"(qualification/{filename})", text)
        self.assertIn(data["source"][:7], text)
        self.assertRegex(data["source"], rf"^{source}[0-9a-f]{{33}}$")
        self.assertRegex(data["fixture_sha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(data["configuration"], "debug" if debug else "release")
        self.assertIs(data["modified_source"], modified)
        self.assertEqual((data["rounds"], data["workspaces"], data["hold_seconds"]), (rounds, groups, hold))
        if helper is None:
            helper = json.loads((DOCS / "qualification/appkit-recovery-100.json").read_bytes())["helper_sha256"]
        else:
            self.assertIn(helper, text)
        self.assertEqual(data["helper_sha256"], helper)
        self.assertEqual(data["schema"], schema if schema is not None else (3 if moves else 1))
        self.check_settled(data["daemon_before"], data["daemon_after"])
        self.assertEqual(len(data["end_workspace_seconds"]), groups)
        self.assertTrue(all(value > 0 for value in data["end_workspace_seconds"]))
        measured = analyze_remount(data)
        self.assertEqual((measured["window"], measured["assessment"], measured["flags"]),
                         (rounds // 10, "inspect" if flags else "within budget", list(flags)))
        self.assertEqual(measured.get("pane_moves", 0), moves)
        if data["schema"] == 4:
            self.assertEqual(measured["pane_frames"], data["verified_host_mounts"])
        self.assertIn(f"{data['elapsed_seconds']:,.3f} s", text)
        self.assertIn(f"{data['verified_host_mounts']:,} pane mounts", text)
        notifications, replies = (sum(row["updates"][key] for row in data["samples"])
                                  for key in ("notifications", "snapshotReplies"))
        self.assertIn(f"{notifications:,}", text)
        self.assertIn(f"{replies:,}", text)
        if source in ("4a1a745", "97a04be", "10647a8") or schema is not None:
            self.assertIn(f"(qualification/{filename}) | {moves:,} | {data['elapsed_seconds']:,.3f} s | "
                          f"{notifications:,} | {replies:,} |", text)
        for process in ("host", "helper"):
            stats = measured[process]
            for key in ("rss_kib", "threads", "descriptors"):
                pair = stats[key]
                self.assertIn(f"{pair['start_median']:g} → {pair['end_median']:g}", text)
            self.assertIn(f"{stats['rss_kib']['change_percent']:+.3f}%", text)
            self.assertIn(f"| {stats['rss_kib']['peak']} |", text)
            if hold:
                self.assertIn(f"{stats['active_cpu_percent']:.3f}%", text)
            else:
                self.assertNotIn("active_cpu_percent", stats)
        return data

    def test_reports_are_linked_and_account_for_their_samples(self):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        links = set(re.findall(r"\((qualification/workspace-[a-z0-9-]+\.json)\)", text))
        reports = {p.relative_to(DOCS).as_posix() for p in (DOCS / "qualification").glob("workspace-*.json")}
        self.assertTrue(links)
        self.assertEqual(links, reports)
        for name in sorted(reports):
            with self.subTest(name=name):
                path = DOCS / name
                self.assertLess(path.stat().st_size, 2 * 1024 * 1024)
                data = json.loads(path.read_text())
                self.assertEqual(data["result"], "pass")
                self.assertRegex(data["helper_sha256"], r"^[0-9a-f]{64}$")
                self.assertIn(data["helper_sha256"], text)
                self.assertGreater(data["elapsed_seconds"], 0)
                if data.get("platform") == "Darwin":
                    self.assertIn(data["os_release"], text)
                row = next(line for line in text.splitlines() if f"({name})" in line)
                self.check_table(row.split(f"({name})", 1)[1], data)
                if "workspaces" in data:
                    self.check_pty(data)
                elif "verified_program_grids" in data:
                    self.check_programs(data, path.name)
                else:
                    self.check_ssh(data)
                    if path.name.startswith("workspace-linux-clients-"):
                        self.check_clients(data, text, path.name)

    def check_table(self, row, data):
        # Only look at the result cells. A version or a duration in the link
        # label is independent of the counts recorded by the harness.
        if "agent" in data:
            values = [data["workspaces"] * data["panes_per_workspace"], data["verified_output_samples"],
                      data["verified_reattachments"], data["verified_agent_exits"]]
        elif "workspaces" in data:
            count, panes, cycles = data["workspaces"], data["panes_per_workspace"], data.get("cycles", 1)
            values = [count, panes, cycles, count * panes * cycles, data["verified_output_samples"],
                      data["verified_reattachments"], data["elapsed_seconds"]]
        elif "verified_program_grids" in data:
            row = row.split("|")[-2]  # Exclude the tool versions in the load column.
            values = [data["reattachments"], data["verified_files_after_writes"], data["verified_program_grids"],
                      data.get("verified_shell_resize_signals", data["elapsed_seconds"])]
        elif "verified_receipts" in data:
            receipts = data["verified_receipts"]
            values = [data["rounds"], data["concurrent_hooks"], receipts["allow_sent"],
                      receipts["deny_sent"], receipts["cancelled"], data["ssh_reconnects"]]
        else:
            values = [data["ssh_reconnects"], data["verified_output_samples"], data["unique_shells"],
                      data["tabs"], data["remote_permissions"]["reattach_receipts"]]
        self.assertEqual(re.findall(r"\d+(?:\.\d+)?", row.replace(",", "")), [str(n) for n in values])

    def check_settled(self, baseline, after):
        self.assertLessEqual(after["descriptors"], baseline["descriptors"])
        self.assertLessEqual(after["threads"], baseline["threads"] + 1)

    def test_continuous_runs_check_concurrent_time_resource_windows_and_cleanup_per_host(self):
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        section = text.split("### Three days with the original 32 shells", 1)[1].split("\n##", 1)[0]
        for source, label, groups, rises, flags in (
            ("ed62246", "Linux", 32, 6, ["daemon.rss_kib.trend"]),
            ("ed62246", "Mac", 8, 1, []),
            ("10e7a69", "Linux", 8, 6, ["daemon.rss_kib.trend"]),
            ("10e7a69", "Mac", 4, 1, []),
            ("8acf561", "Linux", 4, 7, ["daemon.rss_kib.trend"]),
            ("8acf561", "Mac", 16, 0, []),
        ):
            if label == "Linux":
                host, platform, period, every = "linux", "Linux", 4, 15
            else:
                host, platform, period, every = "macos", "Darwin", 3, 10
            name = f"workspace-{host}-72h-{source}.json"
            data = json.loads((DOCS / "qualification" / name).read_bytes())
            self.assertEqual((data["platform"], data["workspaces"], data["panes_per_workspace"]),
                             (platform, groups, 32 // groups))
            self.assertEqual((data["interval_seconds"], data["reattach_every"]), (period, every))
            self.assertTrue(any(source in row and data["helper_sha256"] in row for row in text.splitlines()))
            windows = data["workspace_windows"]
            latest = max(w["first_complete_ns"] for w in windows)
            earliest = min(w["final_send_ns"] for w in windows)
            self.assertGreaterEqual(earliest - latest, 259200 * 10**9)
            self.assertEqual(data["verified_overlap_ns"], earliest - latest)
            result = duration["analyze"](data)
            self.assertEqual(result["flags"], flags)
            self.assertEqual(result["assessment"], "inspect" if flags else "within budget")
            series = result["daemon"]
            self.assertEqual(series["rss_kib"]["increases"], rises)
            self.assertEqual(len(series["counts"]), 12)
            self.assertIn(f"| {label} `{source}` | {groups} × {32 // groups} | {period} / {every} | "
                          f"{earliest - latest:,} | {result['max_startup_wait_ns']:,} | {result['max_send_gap_ns']:,} |",
                          section)
            readings = data["daemon_samples"][1:]
            cells = [f"{label} `{source}`", f"{len(readings):,}", f"{series['largest_gap_seconds']:.3f}"]
            for field in ("rss_kib", "descriptors", "threads"):
                medians = [median(p[field] for p in readings if n * 3600 <= p["seconds"] < (n + 6) * 3600)
                           for n in (24, 66)]
                self.assertEqual(medians, [series[field]["medians"][i] for i in (4, 11)])
                cells.append(f"{medians[0]:,g} → {medians[1]:,g}")
                if field == "rss_kib":
                    cells.append(f"{series[field]['change_percent']:+.3f}%")
                    cells.append(f"{rises}/7")
            cells.append(", ".join(f"`{flag}`" for flag in flags) or "None")
            self.assertIn("| " + " | ".join(cells) + " |", section)
            limits = [" / ".join(f"{data[sample][key]:,}" for key in ("rss_kib", "descriptors", "threads"))
                      for sample in ("daemon_baseline", "daemon_peak", "daemon_after")]
            self.assertIn(f"| {label} `{source}` | " + " | ".join(limits) + " |", section)

    def test_twenty_hour_grouped_shell_runs_keep_each_workload_and_cleanup_separate(self):
        linux = json.loads((DOCS / "qualification/workspace-linux-20h-e74733e.json").read_bytes())
        mac = json.loads((DOCS / "qualification/workspace-macos-cycles-20h-e74733e.json").read_bytes())
        for report, platform, groups, every, slowest, count in (
            (linux, "Linux", 8, 5, 500, 4), (mac, "Darwin", 4, 10, 250, 9)
        ):
            self.assertEqual((report["platform"], report["requested_seconds"]), (platform, 72000))
            self.assertEqual((report["workspaces"], report["panes_per_workspace"]), (groups, 32 // groups))
            self.assertEqual(report["reattach_every"], every)
            buckets = report["input_to_snapshot_histogram_upper_ms"]
            self.assertEqual((max(map(int, buckets)), buckets[str(slowest)]), (slowest, count))
            after = report["daemon_after"]
            self.assertEqual((after["descriptors"], after["threads"]), (5, 2))
        self.assertEqual(linux.get("cycles", 1), 1)
        self.assertEqual((mac["cycles"], mac["seconds_per_cycle"]), (100, 720))
        self.assertEqual({(s["descriptors"], s["threads"]) for s in mac["cycle_samples"]}, {(5, 2)})

    def test_launch_failures_and_repeated_cleanup_use_the_recorded_helpers(self):
        directory = DOCS / "qualification"
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        path = directory / "linux-startup-8acf561.json"
        self.assertIn(f"(qualification/{path.name})", text)
        startup = json.loads(path.read_text())
        self.assertEqual(startup["completed"], 10)
        self.assertEqual(startup["refusals"], {"terminal child reaper": 1, "PTY worker": 10,
                                               "PTY reader": 10, "shell": 10})
        for platform, groups in [("linux", 4), ("macos", 8)]:
            data = json.loads((directory / f"workspace-{platform}-cycles-8acf561.json").read_text())
            if platform == "linux":
                self.assertEqual(startup["helper_sha256"], data["helper_sha256"])
            self.assertEqual((data["workspaces"], data["cycles"], data["seconds_per_cycle"]), (groups, 100, 6))
            samples = data["cycle_samples"]
            self.assertEqual({(s["descriptors"], s["threads"]) for s in samples}, {(5, 2)})
            for index in (9, 99):
                self.assertIn(f'{samples[index]["rss_kib"]:,} KiB', text)

    def check_pty(self, data):
        workspaces, panes = data["workspaces"], data["panes_per_workspace"]
        cycles = data.get("cycles", 1)
        self.assertTrue(1 <= workspaces * panes <= 32 and 1 <= cycles <= 100)
        self.assertGreaterEqual(data["elapsed_seconds"], data["requested_seconds"])
        total = data["verified_output_samples"]
        self.assertGreater(total, 0)
        buckets = data["input_to_snapshot_histogram_upper_ms"]
        self.assertTrue(all(type(n) is int and n > 0 for n in buckets.values()))
        self.assertEqual(total, sum(buckets.values()))
        rounds, remainder = divmod(total, panes)
        self.assertEqual(remainder, 0)
        every = data["reattach_every"]
        if "verified_overlap_ns" in data or "workspace_windows" in data:
            duration["check_windows"](data)
        else:
            # Each worker can end a cycle partway through a reattachment interval.
            partial = rounds - every * data["verified_reattachments"]
            self.assertTrue(0 <= partial <= (every - 1) * cycles * workspaces)
        samples = data["daemon_samples"]
        self.assertEqual(samples[0], {"seconds": 0, **data["daemon_baseline"]})
        self.assertEqual([s["seconds"] for s in samples], sorted({s["seconds"] for s in samples}))
        self.assertLessEqual(samples[-1]["seconds"], data["elapsed_seconds"] + 0.01)
        for key in ("rss_kib", "threads", "descriptors"):
            self.assertLessEqual(max(row[key] for row in samples), data["daemon_peak"][key])
        self.check_settled(data["daemon_baseline"], data["daemon_after"])
        if cycles > 1:
            self.assertEqual(cycles * data["seconds_per_cycle"], data["requested_seconds"])
            self.assertEqual([row["cycle"] for row in data["cycle_samples"]], list(range(1, cycles + 1)))
            previous = 0
            for row in data["cycle_samples"]:
                self.check_settled(data["daemon_baseline"], row)
                # The harness rounds the cycle clocks to hundredths of a second.
                self.assertGreaterEqual(round(row["seconds"] - previous, 2), data["seconds_per_cycle"])
                previous = row["seconds"]
            self.assertAlmostEqual(previous, data["elapsed_seconds"], delta=0.01)
            for key, value in data["daemon_after"].items():
                self.assertEqual(data["cycle_samples"][-1][key], value)
        if "agent" in data:
            self.assertEqual((data["provider"], data["protocol"]), ("echo", "ACP 1"))
            self.assertEqual(data["verified_agent_exits"], cycles * workspaces * panes)
            self.assertCountEqual([(g["cycle"], g["workspace"]) for g in data["agent_groups"]],
                                  [(c, w) for c in range(1, cycles + 1) for w in range(workspaces)])
            for group in data["agent_groups"]:
                rows = group["rss_samples"]
                self.assertGreaterEqual(len(rows), 2)
                self.assertTrue(all(row["rss_kib"] > 0 for row in rows))
                times = [row["seconds"] for row in rows]
                self.assertEqual(times, sorted(set(times)))
                self.assertGreaterEqual(times[-1], data["requested_seconds"] / cycles)
                self.assertLessEqual(times[-1], data["elapsed_seconds"])

    def test_editor_runs_match_the_helper_and_separate_immediate_and_minute_detaches(self):
        base = DOCS / "qualification"
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        for name, platform, title, previous, reference in (
            ("macos-vim", "Darwin", "Mac", "bc36199", "appkit-recovery-100-52ec221"),
            ("linux-editors", "Linux", "Linux", "0ae4889", "workspace-linux-cycles-8acf561"),
        ):
            earlier = json.loads((base / f"workspace-{name}-{previous}.json").read_bytes())
            helper = json.loads((base / f"{reference}.json").read_bytes())["helper_sha256"]
            versions = earlier["versions"]
            tools = versions["vim"].split(" (", 1)[0].replace("VIM - Vi IMproved ", "Vim ")
            if platform == "Linux":
                nvim = versions["nvim"].replace("NVIM v", "Neovim ")
                tools += f", {nvim}, {versions['tmux']}"
            system = set()
            for revision, schema in (("52ec221", 1), ("76996e6", 2)):
                for mode, label, seconds in (("quick", "immediate", 0), ("away", "60 seconds away", 60)):
                    filename = f"workspace-{name}-{mode}-{revision}.json"
                    with self.subTest(report=filename):
                        data = json.loads((base / filename).read_bytes())
                        self.assertEqual((data["platform"], data["helper_sha256"]), (platform, helper))
                        self.assertEqual(data["schema"], schema)
                        system.add(data["os_release"])
                        for key in ("versions", "panes", "tabs", "architecture"):
                            self.assertEqual(data[key], earlier[key])
                        self.assertEqual((data["reattachments"], data["detached_seconds_per_round"]), (1000, seconds))
                        self.assertIn(f"| [{title}, {label}](qualification/{filename}) | {tools} and a shell | "
                                      f"{data['elapsed_seconds']:,.3f} |", text)
                        if schema == 2:
                            waits = data["detached_waits_ns"]
                            self.assertIn(f"| {title}, {label} | {min(waits):,} | {median(waits):,.1f} | "
                                          f"{max(waits):,} | {sum(waits) / 1e9:,.6f} |", text)
            self.assertEqual(len(system), 1)

    def check_programs(self, data, filename):
        rounds = data["reattachments"]
        editors = len({"vim", "nvim"} & data["versions"].keys())
        self.assertEqual(data["panes"], 1 + len(data["versions"]))
        self.assertEqual(data["verified_files_after_writes"], rounds * editors)
        self.assertEqual(data["verified_program_grids"], rounds * data["panes"])
        delay = data["detached_seconds_per_round"]
        self.assertGreaterEqual(data["elapsed_seconds"], rounds * delay)
        self.assertIn(data["schema"], (1, 2))
        if data["schema"] == 2:
            self.assertEqual(data["input_mode"], "scripted_pty")
            waits = data["detached_waits_ns"]
            self.assertEqual(len(waits), rounds)
            self.assertTrue(all(type(t) is int and t >= round(delay * 1e9) for t in waits))
            # The report rounds elapsed time to the nearest millisecond.
            self.assertLessEqual(sum(waits), round(data["elapsed_seconds"] * 1e9) + 500000)
        else:
            self.assertNotIn("detached_waits_ns", data)
        self.check_settled(data["daemon_before"], data["daemon_after"])
        if filename == "workspace-linux-editors-1000.json":
            # This run started before the separate SIGWINCH counter was added.
            self.assertNotIn("verified_shell_resize_signals", data)
            self.assertEqual((rounds, data["detached_seconds_per_round"]), (1000, 60))
            self.assertEqual((data["tabs"], data["panes"], editors), (2, 4, 2))
            short = json.loads((DOCS / "qualification/workspace-linux-editors.json").read_text())
            self.assertEqual(data["versions"], short["versions"])
            self.assertEqual(data["helper_sha256"], short["helper_sha256"])
        else:
            self.assertEqual(data["verified_shell_resize_signals"], rounds * (data["panes"] - editors))

    def check_ssh(self, data):
        self.assertEqual((data["tabs"], data["unique_shells"]), (2, 4))
        reconnects = data["ssh_reconnects"]
        if "verified_receipts" in data:
            rounds = data["rounds"]
            self.assertEqual(data["concurrent_hooks"], 4)
            self.assertEqual(reconnects, len(range(2, rounds + 1, 50)))
            each = (rounds - reconnects) * 2
            self.assertEqual(data["verified_receipts"],
                             {"allow_sent": each, "deny_sent": each, "cancelled": 4 * reconnects})
            resources = data["resources"]
            interval = data["interval_seconds"]
            self.assertGreaterEqual(data["elapsed_seconds"], (rounds - 1) * interval)
            stride = 10 if interval > 10 else 100
            self.assertEqual([s["round"] for s in resources["samples"]],
                             sorted({1, rounds, *range(stride, rounds + 1, stride)}))
            previous = 0
            for sample in resources["samples"]:
                self.assertGreater(sample["seconds"], previous)
                self.assertLessEqual(sample["seconds"], data["elapsed_seconds"] + 0.01)
                previous = sample["seconds"]
                self.check_settled(resources["attached"], sample)
            for key in ("rss_kib", "threads", "descriptors"):
                self.assertEqual(resources["last_attached"][key], resources["samples"][-1][key])
            for key in ("threads", "descriptors"):
                self.assertLess(resources["ended"][key], resources["attached"][key])
        else:
            self.assertEqual((reconnects, data["panes"]), (100, 4))
            self.assertEqual(data["verified_output_samples"], (1 + reconnects) * data["panes"])
            self.assertCountEqual(data["remote_permissions"]["cancelled_by"],
                                  ["writer_disconnect", "control_disconnect", "deadline"])
            self.assertEqual(data["remote_permissions"]["reattach_receipts"], 2)

    def test_appkit_restores_the_four_linux_shells_after_each_disconnect(self):
        self.check_reconnects("b18e5b3a934068b7c62d4cecd8cc56fe702ac1a4", 480, "AppKit SSH",
                              "afab5927a05682ff6979b8db7fca0f45b7e466999930db29393161c7b0ea18d2")
        cycles = json.loads((DOCS / "qualification/workspace-linux-cycles-8acf561.json").read_text())
        self.check_reconnects("8acf561454e530c2be30d01000942e030ce55bb5", 6, "AppKit SSH at `8acf561`",
                              cycles["helper_sha256"])
        self.check_reconnects("f8ffd84dc7f998ed3430a9139f5c3638a96cd6ad", 6, "AppKit SSH at `f8ffd84`",
                              cycles["helper_sha256"])
        self.check_reconnects("52ec221132beb7faaa04e1e7ffb67bda45f264c2", 6, "AppKit SSH at `52ec221`",
                              cycles["helper_sha256"])
        self.check_reconnects("52ec221132beb7faaa04e1e7ffb67bda45f264c2", 600,
                              "AppKit SSH at `52ec221`, five minutes away", cycles["helper_sha256"], suffix="-long")
        self.check_reconnects("34838557f34ac328f2122fc82279c28466d83a5a", 6, "AppKit SSH at `3483855`",
                              "192d571fa6f697c1d0242659fc6f48205816062bf85fd4bc3192b04d270ca66a")

    def check_reconnects(self, source, hold, label, helper, *, suffix=""):
        filename = f"qualification/appkit-ssh-reconnects-{source[:7]}{suffix}.json"
        ssh = runpy.run_path(str(Path(__file__).with_name("check-ssh-reconnects.py")))
        report = ssh["load_report"](DOCS / filename)
        summary = ssh["validate"](report)
        self.assertEqual((summary["rounds"], summary["hold_seconds"]), (100, hold))
        self.assertEqual(summary["flags"], [])
        self.assertEqual(report["source"], source)
        self.assertIs(report["modified_source"], False)
        self.assertEqual(report["helper_sha256"], helper)
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(report["helper_sha256"], text)
        latency = summary["reconnect_ms"]
        self.assertIn(f'| [{label}]({filename}) | {summary["rounds"]} | {summary["elapsed_seconds"]:,.3f} s | '
                      f'{latency["p50"]:.2f} ms | {latency["p95"]:.2f} ms | {latency["max"]:,.2f} ms |', text)
        rss, fd = summary["host_rss_kib"], summary["descriptors"]
        self.assertIn(f'| {label} | {rss["warm_median"]:g} → {rss["final_median"]:g} | {rss["max"]} | '
                      f'{fd["warm_median"]:g} → {fd["final_median"]:g} | {fd["max"]} |', text)

    def test_repeated_permission_soak_includes_idle_channels_and_the_same_receipt_counts(self):
        first, repeat = (json.loads((DOCS / f"qualification/workspace-linux-hooks-{run}.json").read_bytes())
                         for run in ("20h", "0ae4889"))
        self.assertNotEqual(first["helper_sha256"], repeat["helper_sha256"])
        for key in ("rounds", "interval_seconds", "verified_receipts", "ssh_reconnects", "hook_fixtures"):
            self.assertEqual(first[key], repeat[key])
        for report in (first, repeat):
            self.assertGreaterEqual(report["elapsed_seconds"], 20 * 3600)
            samples = report["resources"]["samples"]
            self.assertEqual(len(samples), 92)
            self.assertEqual({(row["descriptors"], row["threads"]) for row in samples}, {(50, 15)})
            ended = report["resources"]["ended"]
            self.assertEqual((ended["descriptors"], ended["threads"]), (5, 2))
        self.assertEqual(repeat["verified_idle_polls"], (repeat["rounds"] - 1) * repeat["concurrent_hooks"])
        text = (DOCS / "WORKSPACE_QUALIFICATION.md").read_text()
        self.assertIn(f'{repeat["verified_idle_polls"]:,} empty replies', text)
        gaps = repeat["observed_start_intervals_seconds"]
        self.assertEqual(gaps["mean"], repeat["interval_seconds"])
        self.assertIn(f'{gaps["min"]}–{gaps["max"]} seconds apart', text)

    def check_clients(self, data, text, filename):
        agents = ["claude-code", "codex"]
        short = json.loads((DOCS / "qualification/workspace-linux-clients-100.json").read_text())
        self.assertEqual(data["agent_clients"], short["agent_clients"])
        if filename == "workspace-linux-clients-06e7f06.json":
            relay = json.loads((DOCS / "qualification/appkit-ssh-reconnects-b18e5b3.json").read_bytes())
            self.assertEqual(data["helper_sha256"], relay["helper_sha256"])
            self.assertEqual((data["interval_seconds"], data["rounds"]), (54, 1000))
            self.assertIn(f'{data["elapsed_seconds"]:,} seconds', text)
            self.assertEqual(data["verified_idle_polls"], (data["rounds"] - 1) * data["concurrent_hooks"] * 9)
            resources = data["resources"]
            self.assertEqual({(s["descriptors"], s["threads"]) for s in resources["samples"]}, {(50, 15)})
            self.assertEqual((resources["ended"]["descriptors"], resources["ended"]["threads"]), (5, 2))
        elif filename == "workspace-linux-clients-16h.json":
            self.assertEqual(data["helper_sha256"], short["helper_sha256"])
            self.assertEqual((data["interval_seconds"], data["rounds"]), (180, 321))
        self.assertEqual(data["hook_fixtures"], agents)
        self.assertEqual(set(data["agent_clients"]), set(agents))
        for client in data["agent_clients"].values():
            self.assertRegex(client["executable_sha256"], r"^[0-9a-f]{64}$")
            self.assertRegex(client["version"], r"^\d+\.\d+\.\d+$")
            self.assertIn(client["version"], text)
        gaps = data["observed_start_intervals_seconds"]
        self.assertTrue(0 < gaps["min"] <= gaps["mean"] <= gaps["max"])
        self.assertLessEqual((data["rounds"] - 1) * (gaps["mean"] - 0.0005), data["elapsed_seconds"])
        if data["interval_seconds"] > 10:
            self.assertGreater(data["verified_idle_polls"], 0)
            self.assertEqual(data["verified_idle_polls"] % data["concurrent_hooks"], 0)
            self.assertIn(f'{data["verified_idle_polls"]:,} empty replies', text)
        # The clients swap panes every round. Recover per-client totals
        # from that schedule, independently of the receipt counters.
        expected = {agent: Counter() for agent in agents}
        for turn in range(1, data["rounds"] + 1):
            for index in range(data["concurrent_hooks"]):
                agent = agents[(index + turn) % 2]
                action = "allow" if (turn // 2 + index) % 2 else "deny"
                expected[agent]["disconnect" if turn % 50 == 2 else action] += 1
        self.assertEqual(data["verified_agent_outcomes"], expected)


if __name__ == "__main__":
    unittest.main()
