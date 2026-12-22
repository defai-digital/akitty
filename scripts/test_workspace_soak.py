"""Exercise measurement and cleanup on a private daemon with real PTYs."""
from contextlib import contextmanager
import importlib.util
import io
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
COMMAND = [sys.executable, str(ROOT / "scripts/workspace-soak.py"),
           "--helper", str(ROOT / "target/debug/akitty-workspace")]
SPEC = importlib.util.spec_from_file_location("echo", ROOT / "scripts/workspace-muse-echo.py")
echo = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(echo)
ssh_report = runpy.run_path(str(ROOT / "scripts/check-ssh-reconnects.py"))


class WorkspaceToolTests(unittest.TestCase):
    def test_detached_wait_records_the_actual_interval_and_rejects_short_pauses(self):
        pause = runpy.run_path(str(ROOT / "scripts/qualify-workspace-tools.py"))["measured_pause"]
        with mock.patch("time.sleep") as sleep, mock.patch("time.monotonic_ns", side_effect=[
                10, 11, 20, 60_000_000_020, 30, 60_000_000_031, 40, 60_000_000_039]):
            self.assertEqual(pause(0), 1)
            self.assertEqual(pause(60), 60_000_000_000)
            self.assertEqual(pause(60), 60_000_000_001)
            with self.assertRaisesRegex(RuntimeError, "short detached wait"):
                pause(60)
            self.assertEqual(sleep.call_args_list, [mock.call(0)] + 3 * [mock.call(60)])

    def test_resize_marker_needs_a_new_signal_same_pid_and_matching_snapshot(self):
        tools = runpy.run_path(str(ROOT / "scripts/qualify-workspace-tools.py"))

        def check(line, cols=86, rows=24, height=24, tool="tmux", baseline=7):
            frame = dict(cols=cols, rows=rows, lines=[line] + [""] * (height - 1))
            with mock.patch.object(tools["soak"], "rpc", return_value={"changed": True}), \
                    mock.patch.object(tools["soak"], "call", return_value=frame):
                return tools["expect_marker"](None, 1, None, tool, 3, "42", 86, 24, baseline)

        marker = "tmux-3-中文-42-24x86-8"
        self.assertEqual(check(marker), marker)
        self.assertEqual(check("vim-3-中文-42-24x86", tool="vim", baseline=None), "vim-3-中文-42-24x86")
        for count in (6, 7):
            with self.assertRaisesRegex(RuntimeError, "fresh resize signal"):
                check(f"tmux-3-中文-42-24x86-{count}")
        with self.assertRaisesRegex(RuntimeError, "changed PID"):
            check("tmux-3-中文-41-24x86-8")
        for changes in (dict(cols=85), dict(rows=23), dict(height=25)):
            with self.subTest(changes=changes), self.assertRaisesRegex(RuntimeError, "snapshot grid"):
                check(marker, **changes)


class SSHReconnectTests(unittest.TestCase):
    def report(self, count=2):
        return dict(schema=1, result="pass", source="a" * 40, modified_source=False, helper_sha256="b" * 64,
                    os_version="27.2.1", arch="arm64", panes=4, tabs=2, unique_shells=4,
                    ssh_reconnects=count, hold_seconds=7, elapsed_seconds=count * 8 + 1,
                    samples=[dict(round=n, elapsed_seconds=n * 8, connected_seconds=3, detached_seconds=4,
                                  reconnect_ms=n * 5, host_rss_kib=100000, descriptors=17)
                             for n in range(1, count + 1)])

    def test_ssh_summary_accounts_for_the_slowest_round_and_resource_growth(self):
        data = self.report(100)
        for sample in data["samples"][90:]:
            sample.update(host_rss_kib=111000, descriptors=20)
        summary = ssh_report["validate"](data)
        self.assertEqual(summary["reconnect_ms"], {"p50": 250, "p95": 475, "max": 500})
        self.assertEqual(summary["flags"], ["descriptors", "host_rss_kib"])
        self.assertEqual(summary["descriptors"]["warm_median"], 17)
        self.assertEqual(summary["host_rss_kib"]["final_median"], 111000)
        self.assertEqual(ssh_report["validate"](self.report())["flags"], [])

    def test_ssh_report_rejects_missing_misordered_and_impossible_samples(self):
        for changes in ({"result": "failed"}, {"source": "main"}, {"modified_source": 0},
                        {"helper_sha256": "a" * 63}, {"panes": 3}, {"tabs": 1}, {"unique_shells": 3},
                        {"elapsed_seconds": float("nan")}, {"elapsed_seconds": 1000}, {"samples": []}, {"ssh_reconnects": 3},
                        {"hold_seconds": 9}, {"host": "fixture"}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                ssh_report["validate"](dict(self.report(), **changes))
        for changes in ({"round": True}, {"round": 2}, {"elapsed_seconds": 7}, {"connected_seconds": 2.99},
                        {"connected_seconds": 4, "detached_seconds": 3}, {"reconnect_ms": 1001},
                        {"reconnect_ms": float("inf")}, {"reconnect_ms": True}, {"host_rss_kib": -1},
                        {"descriptors": 1024}, {"descriptors": False}, {"pid": 1}):
            data = self.report()
            data["samples"][0].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                ssh_report["validate"](data)
        data = self.report(1)
        data["elapsed_seconds"] = 101
        data["samples"][0].update(elapsed_seconds=100, connected_seconds=93)
        with self.assertRaises(ValueError):
            ssh_report["validate"](data)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            for raw in (b'{"schema":1,"schema":2}', b" " * (1024 * 1024) + b"{}"):
                path.write_bytes(raw)
                with self.assertRaises(ValueError):
                    ssh_report["load_report"](path)

    def test_ssh_stamp_checks_the_run_arguments_and_the_original_source(self):
        raw = {k: v for k, v in self.report().items() if k in ssh_report["RAW_KEYS"]}
        stamp = ssh_report["stamp_report"]
        with mock.patch.dict(stamp.__globals__, git_output=lambda command, *_: "a" * 40 if command == "rev-parse" else ""), \
                mock.patch("platform.mac_ver", return_value=("27.2.1", (), "")), mock.patch("platform.machine", return_value="arm64"):
            self.assertEqual(stamp(raw, "b" * 64, "2", "7", "a" * 40), self.report())
            for count, hold, source in (("3", "7", "a" * 40), ("2", "07", "a" * 40),
                                        ("2", "7", "c" * 40), ("2", "7", "a" * 40 + "-modified")):
                with self.assertRaises(ValueError):
                    stamp(raw, "b" * 64, count, hold, source)

    def test_ssh_reconnect_arguments_reject_bad_holds_before_build_or_docker(self):
        for flags in ([], ["1"], ["251", "6"], ["2", "601"], ["01", "60"], ["1", "5"], ["2", "6", "7"]):
            result = subprocess.run(["bash", "scripts/test-workspace-ssh-mac.sh", "--reconnects", *flags],
                                    cwd=ROOT, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertFalse(result.stdout)
        for flags in (["--native-lifetime", "900"], ["--native-server", "x", "--native-lifetime", "899"],
                      ["--native-server", "x", "--native-lifetime", "262801"], ["--native-l", "900"]):
            result = subprocess.run([sys.executable, "-IB", "scripts/workspace-ssh-loopback.py", *flags],
                                    cwd=ROOT, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2, result.stderr)


class WorkspaceSoakTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "The CPU probe uses libproc")
    def test_task_counters_measure_process_cpu_in_nanoseconds(self):
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / "usage"
            subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-O2",
                            ROOT / "benchmarks/workspace-retained.c", "-o", binary], check=True, timeout=60)

            def read(*options):
                return list(map(int, subprocess.check_output([binary, str(os.getpid()), *options], timeout=5).split()))

            legacy = read()
            before = read("--cpu")
            start = time.process_time_ns()
            while time.process_time_ns() - start < 100_000_000:
                pass
            elapsed = time.process_time_ns() - start
            after = read("--cpu")
            self.assertEqual((len(legacy), len(before), len(after)), (5, 7, 7))
            self.assertEqual(legacy[0], before[0])
            self.assertEqual(before[0], after[0])
            # The child process samples its parent just outside the timed loop.
            measured = sum(after[-2:]) - sum(before[-2:])
            self.assertAlmostEqual(measured, elapsed, delta=elapsed * .15)

    def test_overlap_uses_latest_first_reply_and_earliest_final_send(self):
        summarize = runpy.run_path(str(ROOT / "scripts/workspace-soak.py"))["overlap_report"]
        a = dict(first_complete_ns=1_000_000, released_ns=8_000_000, first_live_send_ns=9_000_000,
                 final_send_ns=2_009_000_000)
        b = dict(first_complete_ns=8_000_000, released_ns=9_000_000, first_live_send_ns=10_000_000,
                 final_send_ns=2_010_000_000)
        result = summarize([a, b], 2, 2)
        self.assertEqual(result["verified_overlap_ns"], 2_001_000_000)
        self.assertEqual(result["workspace_windows"][0]["first_complete_ns"], 0)
        self.assertEqual(result["workspace_windows"][1]["first_complete_ns"], 7_000_000)
        for rows in ([a], [a, None], [dict(a, final_send_ns=2_007_999_999), b],
                     [a, dict(b, first_live_send_ns=8_999_999)], [dict(a, first_live_send_ns=2_008_000_000), b],
                     [dict(a, released_ns=7_999_999), b], [a, dict(b, final_send_ns=2_008_999_999)]):
            with self.subTest(rows=rows), self.assertRaises(RuntimeError):
                summarize(rows, 2, 2)

    @contextmanager
    def end_test_shell(self, handler):
        soak = runpy.run_path(str(ROOT / "scripts/workspace-soak.py"))
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            root = Path(folder)
            script = root / "shell"
            script.write_text("""#!/usr/bin/env python3
import os, signal, time
from pathlib import Path
""" + handler + """
signal.signal(signal.SIGHUP, on_hangup)
Path("ready").touch()
time.sleep(10)
""")
            script.chmod(0o700)
            runtime = root / "runtime"
            address = runtime / "session.sock"
            env = dict(os.environ, HOME=folder, AKITTY_WORKSPACE_DIR=str(runtime))
            with subprocess.Popen([COMMAND[-1], "serve"], env=env, stdin=subprocess.DEVNULL) as daemon:
                try:
                    # Linux can expose the socket between bind and listen.
                    def listening():
                        try:
                            with soak["connect"](address):
                                return True
                        except (FileNotFoundError, ConnectionRefusedError):
                            return False
                    soak["wait_for"](listening)
                    with soak["connect"](address) as data:
                        soak["rpc"](data, "create_layout", name="group", shell=str(script), cwd=folder)
                        soak["wait_for"]((root / "ready").exists)
                        self.assertEqual(soak["rpc"](data, "end"), {})
                    yield root, soak["wait_for"]
                finally:
                    daemon.terminate()
                    try:
                        daemon.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        daemon.kill()
                        raise

    def test_escalation_follows_the_foreground_job_started_by_a_hangup_handler(self):
        handler = """
def on_hangup(*_):
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    pid = os.fork()
    if pid:
        os.waitpid(pid, 0)
        os._exit(0)
    signal.signal(signal.SIGTTOU, signal.SIG_IGN)
    os.setpgid(0, 0)
    os.tcsetpgrp(0, os.getpid())
    with open("job", "w") as lock:
        os.lockf(lock.fileno(), os.F_LOCK, 0)
        assert os.tcgetpgrp(0) == os.getpid()
        Path("foreground").touch()
        time.sleep(4)
    os._exit(0)
"""
        with self.end_test_shell(handler) as (root, wait_for):
            self.assertTrue((root / "foreground").exists())
            # A killed job may still be a zombie. Its file lock must
            # be released even if the OS has not yet reaped its PID.
            with (root / "job").open("r+") as lock:
                def released():
                    try:
                        os.lockf(lock.fileno(), os.F_TLOCK, 0)
                        return True
                    except (BlockingIOError, PermissionError):
                        return False
                wait_for(released, timeout=1)

    def test_hangup_handler_can_finish_writing_in_paced_chunks(self):
        # A fixed sleep on each dry read can block the writer. Keep the gaps
        # between writes, but stop requesting sleeps once timer delays alone
        # use a third of the grace period. Never count blocked writes as sleep.
        handler = """
def on_hangup(*_):
    slept = 0.0
    with open("writes", "w") as log:
        for i in range(24):
            if i and slept < 0.100:
                start = time.monotonic()
                time.sleep(0.003)
                slept += time.monotonic() - start
            size = os.write(1, b"x" * 4096)
            print(size, file=log, flush=True)
            if size != 4096:
                os._exit(1)
    Path("finished").touch()
    os._exit(0)
"""
        with self.end_test_shell(handler) as (root, _):
            sizes = (root / "writes").read_text().splitlines()
            self.assertEqual(sizes, ["4096"] * 24)
            self.assertTrue((root / "finished").exists())

    def test_every_shell_answers_before_and_after_a_full_shared_window(self):
        report = json.loads(subprocess.check_output(
            [*COMMAND, "--workspaces", "3", "--panes", "2", "--seconds", "2",
             "--interval", "0.25", "--reattach-every", "1", "--verify-overlap"],
            text=True, timeout=45,
        ))
        self.assertEqual(report["result"], "pass")
        rows = report["workspace_windows"]
        self.assertEqual(len(rows), 3)
        first = max(row["first_complete_ns"] for row in rows)
        last = min(row["final_send_ns"] for row in rows)
        self.assertEqual(report["verified_overlap_ns"], last - first)
        self.assertGreaterEqual(last - first, 2_000_000_000)
        self.assertEqual(sum(row["rounds"] for row in rows) * 2, report["verified_output_samples"])
        self.assertEqual(sum(row["reattachments"] for row in rows), report["verified_reattachments"])
        for row in rows:
            self.assertGreaterEqual(row["released_ns"], first)
            self.assertGreater(row["max_send_gap_ns"], 0)
            self.assertGreater(row["rounds"], 2)
            self.assertEqual(row["reattachments"], row["rounds"] - 1)

    def test_initial_sample_reattaches_and_runs_before_the_first_sleep(self):
        report = json.loads(subprocess.check_output(
            [*COMMAND, "--workspaces", "2", "--panes", "1", "--seconds", "1",
             "--interval", "1.5", "--reattach-every", "1000", "--verify-overlap"],
            text=True, timeout=30,
        ))
        for row in report["workspace_windows"]:
            self.assertEqual(row["rounds"], 3)
            self.assertEqual(row["reattachments"], 1)
            self.assertLess(row["first_live_send_ns"] - row["released_ns"], 1_000_000_000)
            self.assertGreaterEqual(row["first_live_send_ns"], row["released_ns"])

    def test_overlap_refuses_to_combine_short_cycles_or_agent_trials(self):
        for flags in (["--cycles", "2"], ["--muse-echo", "/missing"]):
            result = subprocess.run([*COMMAND, "--verify-overlap", *flags], capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertIn("single cycle of shell fixtures", result.stderr)

    @unittest.skipUnless(sys.platform == "darwin", "The footprint probe uses libproc")
    def test_every_reattached_shell_obeys_its_history_cap_and_exits(self):
        result = subprocess.run([sys.executable, "-IB", str(ROOT / "scripts/workspace-retention.py"),
                                 "--helper", COMMAND[-1], "--output", "clear", "--rounds", "36"],
                                text=True, capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual((report["verified_shells"], report["verified_grids"]), (32, 36 * 32))
        self.assertEqual([p["history_per_pane"] for p in report["samples"]],
                         [min(3 * n, 100) for n in range(1, 37)])
        self.assertLessEqual(report["after"]["descriptors"], report["before"]["descriptors"])
        self.assertLessEqual(report["after"]["threads"], report["before"]["threads"] + 1)

    def test_history_probe_rejects_bad_output_and_waits_for_every_original_process(self):
        probe = runpy.run_path(str(ROOT / "scripts/workspace-retention.py"))
        screen = probe["screen"]
        snap = dict(cols=100, rows=30, lines=["pid=987", "step=0100", "third"] + [""] * 27,
                    history=100, offset=0, exited=False, error=None, alternate=False)
        for bad in [dict(history=99), dict(offset=1), dict(alternate=True), dict(exited=True),
                    dict(lines=["pid=987"]), dict(cols=99), dict(error="read failed")]:
            with self.subTest(bad=bad), mock.patch.dict(screen.__globals__, call=lambda *_a, **_kw: dict(snap, **bad)):
                with self.assertRaises(RuntimeError):
                    screen(None, 1, 100, 100)
        shutdown = probe["check_shutdown"]
        before = dict(descriptors=6, threads=2)
        for processes, after in [("987 1", before), ("999 555", before), ("999 1", dict(descriptors=7, threads=2)),
                                 ("999 1", dict(descriptors=6, threads=4))]:
            with self.subTest(processes=processes, after=after), \
                    mock.patch.dict(shutdown.__globals__, rpc=lambda *_: [], counters=lambda *_: (0, after)), \
                    mock.patch("subprocess.check_output", return_value=processes), \
                    mock.patch("time.monotonic", side_effect=[0, 11]), self.assertRaises(TimeoutError):
                shutdown(SimpleNamespace(pid=555), None, 0, before, None, {987})

    def test_shutdown_observer_locates_a_late_start_without_changing_the_worker_deadline(self):
        soak = runpy.run_path(str(ROOT / "scripts/workspace-soak.py"))
        run, original = soak["run"], soak["open_workspace"]
        args = SimpleNamespace(helper=COMMAND[-1], workspaces=2, panes=2, cycles=2, seconds=1,
                               interval=.25, reattach_every=2, muse_echo=None, verify_overlap=False,
                               record_cadence=True)
        delayed = False

        def opened(*items):
            nonlocal delayed
            result = original(*items)
            if items[1] == "soak-1" and not delayed:
                delayed = True
                time.sleep(.35)
            return result

        recorded = []
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, \
                mock.patch.dict(run.__globals__, open_workspace=opened):
            report = run(args, Path(tmp), observe_shutdown=lambda _, row: recorded.append(json.loads(json.dumps(row))))
        self.assertEqual(recorded, report["cycle_samples"])
        workers = [w for r in recorded for w in r["workers"]]
        self.assertEqual([w["workspace"] for w in workers], [0, 1, 0, 1])
        self.assertLessEqual(workers[1]["batches"], 3)
        self.assertGreaterEqual(workers[1]["ready_ms"], 350)
        self.assertEqual(sum(w["batches"] for w in workers) * 2, report["verified_output_samples"])
        self.assertEqual(sum(w["reattachments"] for w in workers), report["verified_reattachments"])
        for worker in workers:
            self.assertEqual(worker["reattachments"], worker["batches"] // 2)
            self.assertLessEqual(worker["ready_ms"], worker["last_send_ms"])
            self.assertLess(worker["last_send_ms"], 1000)
            self.assertEqual(set(worker), {"workspace", "batches", "reattachments", "ready_ms",
                                          "last_send_ms", "max_batch_ms", "max_reattach_ms", "max_gap_ms"})
            self.assertTrue(all(type(v) is int and v >= 0 for v in worker.values()))

    def test_failed_shutdown_measurement_still_reaps_the_private_daemon(self):
        soak = runpy.run_path(str(ROOT / "scripts/workspace-soak.py"))
        run = soak["run"]
        observed, readings = [], []

        def read(daemon):
            readings.append(daemon)
            return dict(soak["resources"](daemon.pid), reading=len(readings))

        def fail(daemon, point):
            observed.append(daemon)
            self.assertEqual(point["cycle"], 1)
            self.assertGreater(point["rss_kib"], 0)
            self.assertGreaterEqual(len(readings), 3)  # Baseline, live and settled.
            self.assertEqual(point["reading"], len(readings))
            self.assertTrue(all(item is daemon for item in readings))
            raise RuntimeError("measurement unavailable")

        args = SimpleNamespace(helper=COMMAND[-1], workspaces=1, panes=1, cycles=2, seconds=1,
                               interval=.25, reattach_every=3, muse_echo=None, verify_overlap=False)
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            with mock.patch("subprocess.Popen", wraps=subprocess.Popen) as popen:
                with self.assertRaisesRegex(RuntimeError, "measurement unavailable"):
                    run(args, Path(tmp), read_resources=read, observe_shutdown=fail, daemon_env={"PATH": "/bin:/usr/bin"})
                env = popen.call_args_list[0].kwargs["env"]
                self.assertEqual(env, dict(PATH="/bin:/usr/bin", HOME=tmp, AKITTY_WORKSPACE_DIR=tmp + "/runtime"))
        self.assertEqual(len(observed), 1)
        self.assertIsNotNone(observed[0].returncode)

    def test_repeated_open_close_compares_every_cycle_to_the_original_daemon(self):
        output = subprocess.check_output(
            [*COMMAND, "--workspaces", "2", "--panes", "2", "--seconds", "2", "--cycles", "3",
             "--interval", "0.25", "--reattach-every", "2"],
            text=True, timeout=60,
        )
        report = json.loads(output)
        self.assertEqual(report["result"], "pass")
        self.assertEqual(report["requested_seconds"], 6)
        self.assertEqual(report["seconds_per_cycle"], 2)
        self.assertEqual(report["cycles"], 3)
        self.assertGreaterEqual(report["verified_reattachments"], 6)
        self.assertEqual(report["verified_output_samples"], sum(report["input_to_snapshot_histogram_upper_ms"].values()))
        self.assertEqual([row["cycle"] for row in report["cycle_samples"]], [1, 2, 3])
        baseline = report["daemon_baseline"]
        for row in report["cycle_samples"]:
            self.assertLessEqual(row["descriptors"], baseline["descriptors"])
            self.assertLessEqual(row["threads"], baseline["threads"] + 1)
        for key in baseline:
            self.assertEqual(report["daemon_after"][key], report["cycle_samples"][-1][key])

    def test_intent_sampling_includes_first_and_last_round_without_duplicates(self):
        sample = runpy.run_path(str(ROOT / "scripts/qualify-intent-workspace.py"))["sample_rounds"]
        self.assertEqual(sample(10), [1, 2])
        self.assertEqual(sample(300), [1, 31])
        self.assertEqual(sample(310), [1, 31, 32])
        self.assertEqual(sample(259200), list(range(1, 25922, 30)))

    def test_intent_update_totals_account_for_each_pane_and_do_not_hide_recoveries(self):
        check = runpy.run_path(str(ROOT / "scripts/qualify-intent-workspace.py"))["check_updates"]
        row = dict(notifications=2, snapshotReplies=5, timerTicks=1, fallbackTransitions=1,
                   snapshotFailures=1, queueRejections=0)
        check([row] * 4, 5)
        for invalid in [None, [row] * 3, [row] * 5, [row] * 3 + [[]]]:
            with self.assertRaises(RuntimeError):
                check(invalid, 5)
        for field, value in [("timerTicks", True), ("timerTicks", 2**64), ("notifications", 0),
                             ("snapshotReplies", 4), ("unexpected", 0), ("queueRejections", -1)]:
            with self.assertRaises(RuntimeError):
                check([row, row, {**row, field: value}, row], 5)

    def test_invalid_intent_soak_arguments_fail_before_starting_the_private_host(self):
        check = str(ROOT / "scripts/test-app-intents.sh")
        for prefix in [[], ["--check-release"]]:
            for arguments in [["0", sys.executable], ["0010", sys.executable], ["11", sys.executable],
                              ["259210", sys.executable], ["10"], ["10", str(ROOT)], ["10", sys.executable, "extra"]]:
                with self.subTest(prefix=prefix, arguments=arguments):
                    result = subprocess.run(["bash", check, *prefix, "--soak-muse", *arguments],
                                            capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertFalse(result.stdout)
                    self.assertTrue(result.stderr.startswith(("Usage:", "Expected ")))

    def test_invalid_interruption_count_or_capacity_fails_before_building_the_host(self):
        check = str(ROOT / "scripts/test-app-intents.sh")
        for prefix in [[], ["--check-release"]]:
            for arguments in [[], ["1"], ["1", "2", "3"], ["-1", "1"], ["0", "1"], ["01", "1"],
                              ["101", "1"], ["1", "0"], ["1", "9"], ["1", "01"], ["2", "all"]]:
                with self.subTest(prefix=prefix, arguments=arguments):
                    result = subprocess.run(["bash", check, *prefix, "--check-interruptions", *arguments],
                                            capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertFalse(result.stdout)
                    self.assertTrue(result.stderr.startswith(("Usage:", "Expected ")))

    def test_archive_upgrade_rejects_user_paths_and_picks_the_matching_host_and_relay(self):
        driver = ROOT / "scripts/test-app-intents.sh"
        for prefix in [[], ["--check-release"]]:
            result = subprocess.run(["bash", driver, *prefix, "--check-archive-upgrade", "/other"],
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertTrue(result.stderr.startswith("Usage:"))
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            old = root / "prior/macos/Sources/AkittyKit/Resources/shell-integration"
            new = root / "current/shell-integration"
            for hooks, name in [(old, "prior"), (new, "current")]:
                hooks.mkdir(parents=True)
                (hooks / "akitty.zsh").write_text(name)
                (root / f"{name}-relay").write_text(name)
                executable = root / ("PriorFixture.app" if name == "prior" else "IntentFixture.app") / "Contents/MacOS"
                executable.mkdir(parents=True)
                (executable / "IntentFixture").write_text(name)
            for phase in ["--check-host", "--interrupt-reviews", "--check-relaunch", "--interrupt-host", "--check-recovery"]:
                previous = phase in ("--check-host", "--interrupt-reviews", "--interrupt-host")
                selected = "prior" if previous else "current"
                actual = subprocess.check_output(["bash", "-euc", """
                    source scripts/qualify-workspace-upgrade.sh
                    root=$1
                    app="$root/IntentFixture.app"
                    helper="$root/current-relay"
                    resources="$root/current"
                    server="$root/prior-relay"
                    prior_pair=$(archive_pair "$root/PriorFixture.app" "$server")
                    current_pair=$(archive_pair "$app" "$helper")
                    select_archive_phase "$2"
                    printf '%s' "$host"
                """, "test", folder, phase], cwd=ROOT, timeout=5, text=True)
                self.assertEqual(Path(actual), root / ("PriorFixture.app" if previous else "IntentFixture.app"))
                self.assertEqual((root / "akitty-workspace").read_text(), selected)
                self.assertEqual((root / "akitty.zsh").read_text(), selected)
            result = subprocess.run(["bash", "-euc", """
                source scripts/qualify-workspace-upgrade.sh
                root=$1
                prior_pair=$(archive_pair "$root/PriorFixture.app" "$root/prior-relay")
                server="$root/current-relay"
                select_archive_phase --interrupt-host
            """, "test", folder], cwd=ROOT, capture_output=True, timeout=5, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertIn("Unexpected host or relay", result.stderr)

    @unittest.skipUnless(sys.platform == "darwin", "native daemon identity uses macOS stat")
    def test_upgrade_detects_socket_replacement_with_the_same_owner(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            runtime = Path(folder) / "runtime"
            runtime.mkdir()
            address = str(runtime / "session.sock")
            def identity():
                return subprocess.check_output(["bash", "-euc", """
                    source scripts/qualify-workspace-upgrade.sh
                    root=$1
                    daemon=$2
                    archive_daemon_identity
                """, "test", folder, str(os.getpid())], cwd=ROOT, text=True, timeout=5)
            with socket.socket(socket.AF_UNIX) as first, socket.socket(socket.AF_UNIX) as second:
                first.bind(address)
                original = identity()
                self.assertEqual(identity(), original)
                os.rename(address, runtime / "first.sock")
                second.bind(address)
                self.assertNotEqual(identity(), original)

    def test_invalid_native_reattachment_arguments_fail_before_building_the_host(self):
        check = str(ROOT / "scripts/test-app-intents.sh")
        for prefix in [[], ["--check-release"]]:
            for arguments in [[], ["1", "1"], ["1", "1", "2", "1"], ["0", "1", "0"], ["-1", "1", "0"],
                              ["01", "1", "0"], ["2001", "1", "2"], ["1", "0", "2"], ["1", "9", "2"],
                              ["1", "1", "-1"], ["1", "1", "1"], ["1", "1", "601"], ["433", "1", "600"]]:
                with self.subTest(prefix=prefix, arguments=arguments):
                    result = subprocess.run(["bash", check, *prefix, "--check-reattach", *arguments],
                                            capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertFalse(result.stdout)
                    self.assertTrue(result.stderr.startswith(("Usage:", "Expected ")))

    def test_remount_memory_rejects_invalid_settings_before_building(self):
        script = str(ROOT / "scripts/test-app-intents.sh")
        for value, options in (("1", ["--check-host"]), ("true", ["--check-moves", "1", "2", "2"]),
                               ("2", ["--check-release", "--check-reattach", "2", "1", "2"])):
            with self.subTest(value=value, options=options):
                result = subprocess.run(["bash", script, *options], env=dict(os.environ, AKITTY_REMOUNT_MEMORY=value),
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertFalse(result.stdout)
                self.assertIn("AKITTY_REMOUNT_MEMORY", result.stderr)

    def test_remount_uses_a_new_listing_socket_after_each_hold(self):
        listing = runpy.run_path(str(ROOT / "scripts/qualify-workspace-recovery.py"))["list_workspaces"]
        first, second = mock.MagicMock(), mock.MagicMock()
        connect = mock.Mock(side_effect=[first, second])
        rpc = mock.Mock(side_effect=[[{"attached": True}], [{"attached": False}]])
        with mock.patch.dict(listing.__globals__, connect=connect, rpc=rpc):
            self.assertTrue(listing("fixture")[0]["attached"])
            first.__exit__.assert_called_once()
            self.assertFalse(listing("fixture")[0]["attached"])
            second.__exit__.assert_called_once()
        self.assertEqual(rpc.call_args_list,
                         [mock.call(socket.__enter__.return_value, "list") for socket in (first, second)])

    def test_remount_rejects_missing_panes_short_holds_and_backwards_measurements(self):
        check = runpy.run_path(str(ROOT / "scripts/qualify-workspace-recovery.py"))["check_sample"]
        stats = dict(rss_kib=18, threads=7, descriptors=6, cpu_seconds=2.0)
        point = dict(uptime=10.0, host=stats, helper=stats)
        updates = dict(notifications=8, snapshotReplies=25, timerTicks=1, fallbackTransitions=0,
                       snapshotFailures=0, queueRejections=0)
        record = dict(round=1, released_windows=2, released_views=8, ready=point, updates=updates,
                      mounted=dict(point, uptime=12.0), detached=dict(point, uptime=12.1))
        check(record, 1, 2, 2)
        for invalid in (None, [], dict(record, round=True), dict(record, released_views=7),
                        dict(record, updates=dict(updates, notifications=7)),
                        dict(record, updates=dict(updates, queueRejections=1)),
                        dict(record, mounted=dict(point, uptime=11.99)),
                        dict(record, mounted=dict(point, uptime=float("nan"))),
                        dict(record, ready=dict(point, host=dict(stats, cpu_seconds=0))),
                        dict(record, detached=dict(point, uptime=12.1, helper=dict(stats, cpu_seconds=1.8))),
                        dict(record, detached=dict(point, uptime=12.1, host=dict(stats, descriptors=0)))):
            with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                check(invalid, 1, 2, 2)
        with self.assertRaises(RuntimeError):
            check(record, 1, 2, 2, previous=record["detached"])

    @staticmethod
    def remount_report(size):
        def point(start, cpu, memory=1000, fds=8, threads=17):
            stats = dict(rss_kib=memory, descriptors=fds, threads=threads, cpu_seconds=cpu)
            return dict(elapsed_seconds=start, host=stats, helper=stats)

        updates = dict(notifications=4, snapshotReplies=4, timerTicks=0, fallbackTransitions=0,
                       snapshotFailures=0, queueRejections=0)
        rows = [dict(round=i+1, released_windows=1, released_views=4, updates=updates,
                     ready=point(i*5, i+1), mounted=point(i*5+2, i+1.5),
                     detached=point(i*5+3, i+1.8, memory=8000 if i < 10 else 1000)) for i in range(size)]
        baseline = dict(rss_kib=6000, descriptors=6, threads=1)
        return dict(schema=1, result="pass", rounds=size, hold_seconds=2, elapsed_seconds=size*5,
                    samples=rows, verified_host_mounts=size*4, workspaces=1, panes_per_workspace=4,
                    verified_shells=4, end_workspace_seconds=[0.03], daemon_before=baseline,
                    daemon_after=dict(baseline, threads=2))

    def test_remount_optional_host_memory_requires_all_three_points_and_explicit_version(self):
        analyze = runpy.run_path(str(ROOT / "scripts/check-remount.py"))["analyze"]
        report = self.remount_report(1)
        self.assertNotIn("host_memory", analyze(report))
        sample = report["samples"][0]
        counters = dict(footprint_bytes=500, malloc_in_use_bytes=180, malloc_allocated_bytes=300,
                        malloc_blocks_in_use=4)
        for phase in ("ready", "mounted", "detached"):
            sample[phase]["host_memory"] = counters
        with self.assertRaises(RuntimeError):
            analyze(report)
        for invalid in (True, None, 0, 2, "1"):
            with self.subTest(version=invalid), self.assertRaises(ValueError):
                analyze(dict(report, host_memory_schema=invalid))
        report["host_memory_schema"] = 1
        self.assertEqual(analyze(report)["host_memory"], {k: {"peak": n} for k, n in counters.items()})
        for phase in ("ready", "mounted", "detached"):
            del sample[phase]["host_memory"]
            with self.assertRaises(RuntimeError):
                analyze(report)
            for invalid in (None, [], {}, dict(counters, pid=1), dict(counters, malloc_blocks_in_use=2**32),
                            dict(counters, footprint_bytes=True), dict(counters, malloc_in_use_bytes=-1),
                            dict(counters, malloc_allocated_bytes=2**50)):
                sample[phase]["host_memory"] = invalid
                with self.subTest(phase=phase, counters=invalid), self.assertRaises(RuntimeError):
                    analyze(report)
            sample[phase]["host_memory"] = counters

    def test_host_memory_windows_keep_peaks_and_flag_growth_independently_of_rss(self):
        analyze = runpy.run_path(str(ROOT / "scripts/check-remount.py"))["analyze"]
        report = dict(self.remount_report(103), host_memory_schema=1)
        values = [9000] * 10 + [1000] * 43 + [v for v in (1010, 1030, 1020, 1020, 1100) for _ in range(10)]
        for row, value in zip(report["samples"], values):
            for phase in ("ready", "mounted", "detached"):
                row[phase]["host_memory"] = dict(footprint_bytes=value if phase == "detached" else 9900,
                                                 malloc_in_use_bytes=500, malloc_allocated_bytes=700,
                                                 malloc_blocks_in_use=40)
        result = analyze(report)
        self.assertEqual(result["flags"], [])
        self.assertEqual(result["host_memory"]["footprint_bytes"],
                         dict(peak=9000, start_median=1000, end_median=1100, change_percent=10,
                              late_medians=[1010, 1030, 1020, 1020, 1100], late_rises=2))
        for row in report["samples"][-10:]:
            row["detached"]["host_memory"].update(footprint_bytes=1101, malloc_in_use_bytes=551)
        flags = ["host_memory.footprint_bytes", "host_memory.malloc_in_use_bytes"]
        self.assertEqual(analyze(report)["flags"], flags)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "remount.json"
            path.write_text(json.dumps(report))
            result = subprocess.run([sys.executable, "-IB", str(ROOT / "scripts/check-remount.py"), str(path)],
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(json.loads(result.stdout)["flags"], flags)
            self.assertIn("needs review", result.stderr)

    def test_remount_resource_assessment_excludes_warm_up_and_gaps(self):
        analyze = runpy.run_path(str(ROOT / "scripts/check-remount.py"))["analyze"]
        report = self.remount_report(100)
        self.assertEqual(analyze(self.remount_report(99))["assessment"], "short run")
        baseline = analyze(report)
        self.assertEqual(baseline["host"]["active_cpu_percent"], 25)
        self.assertEqual(baseline["helper"]["rss_kib"]["peak"], 8000)
        self.assertEqual(baseline["helper"]["rss_kib"]["start_median"], 1000)
        for growth, expected in [(0, []), (1, ["host.rss_kib", "host.descriptors", "host.threads"])]:
            for row in report["samples"][-10:]:
                point_data = row["detached"]
                point_data["host"] = dict(point_data["host"], rss_kib=1100+growth, descriptors=9+growth,
                                          threads=21+growth)
            self.assertEqual(analyze(report)["flags"], expected)
        for edit in (dict(schema=True), dict(rounds=99), dict(elapsed_seconds=float("inf")),
                     dict(end_workspace_seconds=[]), dict(end_workspace_seconds=[float("nan")]),
                     dict(daemon_after=dict(rss_kib=6000, threads=3, descriptors=6)),
                     dict(daemon_after=dict(rss_kib=6000, threads=1, descriptors=7)),
                     dict(hold_seconds=3), dict(verified_host_mounts=399)):
            with self.subTest(edit=edit), self.assertRaises((ValueError, RuntimeError)):
                analyze(dict(report, **edit))

    def test_invalid_duration_or_capacity_is_rejected_before_startup(self):
        for options in [
            ["--cycles", "0"], ["--cycles", "101"], ["--cycles", "2", "--seconds", "129601"],
            ["--workspaces", "5", "--panes", "8"], ["--workspaces", "1", "--panes", "9"],
            ["--interval", "20"],
        ]:
            with self.subTest(options=options):
                result = subprocess.run([*COMMAND, *options], capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertIn("maximum 72 hours", result.stderr)


class AgentEchoTests(unittest.TestCase):
    @staticmethod
    def stream(*frames):
        return SimpleNamespace(stdin=io.BytesIO(), stdout=io.BytesIO(
            b"".join(json.dumps(frame).encode() + b"\n" for frame in frames)))

    @staticmethod
    def chunk(text, session="target"):
        return {"jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": session, "update": {"sessionUpdate": "agent_message_chunk",
                                                            "content": {"text": text, "type": "text"}}}}

    def test_only_matching_agent_text_and_completed_turn_count(self):
        done = {"jsonrpc": "2.0", "id": 8, "result": {"stopReason": "end_turn"}}
        params = {"sessionId": "target"}
        expected = "echo: abc中文"
        def update(kind):
            return {"jsonrpc": "2.0", "method": "session/update",
                    "params": {"sessionId": "target", "update": {"sessionUpdate": kind}}}

        agent = self.stream(update("available_commands_update"), self.chunk("echo: "),
                            self.chunk("abc中文"), update("usage_update"), done)
        self.assertEqual(echo.request(agent, 8, "session/prompt", params, expected), done["result"])
        self.assertEqual(json.loads(agent.stdin.getvalue())["id"], 8)
        wrong_content = self.chunk(expected)
        wrong_content["params"]["update"]["content"]["type"] = "image"
        for frames in [
            [wrong_content, done],
            [self.chunk(expected), update("tool_call"), done],
            [update("unknown"), self.chunk(expected), done],
            [done], [self.chunk(expected, "stale"), done], [self.chunk("wrong"), done],
            [self.chunk(expected), {**done, "id": 7}], [self.chunk(expected), {**done, "error": {}}],
            [self.chunk(expected), {**done, "result": {"stopReason": "cancelled"}}],
            [self.chunk(expected), {**done, "method": "session/request_permission"}],
            [self.chunk(expected)], [self.chunk("x" * 65536), done], [self.chunk("")] * 64,
        ]:
            with self.assertRaises(RuntimeError):
                echo.request(self.stream(*frames), 8, "session/prompt", params, expected)


if __name__ == "__main__":
    unittest.main()
