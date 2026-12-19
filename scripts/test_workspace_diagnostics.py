"""Exercise the offline checker with the same closed shape as WorkspaceDiagnostics."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().with_name("check-workspace-diagnostics.py")
analyze = runpy.run_path(str(SCRIPT))["analyze"]
TOTALS = {"notifications": 0, "fallbackTransitions": 0, "timerTicks": 0,
          "snapshotReplies": 0, "snapshotFailures": 0, "queueRejections": 0}


def report(**changes):
    data = {"schema": 1, "transport": "local", "tabs": 1, "panes": 1, "paneLimit": 1,
            "displayStates": {"polling": 1}, "softwareFallbacks": 0, "totals": TOTALS}
    return json.dumps({**data, **changes}, separators=(",", ":")).encode()


def cli(*args):
    return subprocess.run([sys.executable, "-IB", SCRIPT, *args], capture_output=True, timeout=5)


class WorkspaceDiagnostics(unittest.TestCase):
    def test_reduced_helper_capacity_still_bounds_active_panes(self):
        for limit in range(1, 9):
            raw = report(panes=limit, paneLimit=limit, displayStates={"notifications": limit})
            matches, lines = analyze(raw, expected=limit)
            self.assertTrue(matches)
            self.assertIn(f"(limit {limit})", lines[0])
            with self.assertRaises(ValueError):
                analyze(report(panes=limit + 1, paneLimit=limit, displayStates={"notifications": limit + 1}))

    def test_only_the_exported_display_states_determine_the_active_count(self):
        active = report(transport="ssh", tabs=3, panes=5, paneLimit=8, softwareFallbacks=1,
                        displayStates={"notifications": 4, "polling": 1},
                        totals={**TOTALS, "fallbackTransitions": 9, "snapshotFailures": 4})
        matches, lines = analyze(active, expected=5)
        self.assertTrue(matches)
        self.assertIn("SSH at export time.", lines[0])
        self.assertIn("4 snapshot failures", " ".join(lines))
        self.assertIn("Software rendering was active in 1 pane.", lines)
        self.assertIn("Live updates (4)", " ".join(lines))
        self.assertFalse(analyze(active, expected=4)[0])
        self.assertTrue(analyze(report(), expected=1)[0])
        for state in ("connecting", "stale", "exited", "failed", "disconnected"):
            raw = report(tabs=2, panes=2, paneLimit=8, displayStates={"notifications": 1, state: 1},
                         totals={**TOTALS, "snapshotReplies": 100})
            self.assertTrue(analyze(raw)[0])
            for expected in (1, 2):
                self.assertFalse(analyze(raw, expected)[0])
            self.assertIn("Expected 1 pane in total, all active. Found 1 active out of 2.", " ".join(analyze(raw, 1)[1]))
            if state in ("stale", "disconnected", "failed"):
                self.assertIn("before repeating", " ".join(analyze(raw)[1]))
            elif state == "connecting":
                self.assertIn("Wait for the initial screen", " ".join(analyze(raw)[1]))
            else:
                self.assertIn("stays stopped", " ".join(analyze(raw)[1]))

    def test_past_queue_rejections_do_not_imply_a_current_failure(self):
        matches, lines = analyze(report(totals={**TOTALS, "queueRejections": 1}), expected=1)
        self.assertTrue(matches)
        self.assertIn("1 queue rejection.", " ".join(lines))
        self.assertIn("supports a single pane", " ".join(lines))
        self.assertIn("cannot confirm current connectivity", lines[-1])

    def test_only_known_fields_and_consistent_pane_counts_are_accepted(self):
        for key in json.loads(report()):
            missing = json.loads(report())
            del missing[key]
            with self.assertRaises(ValueError):
                analyze(json.dumps(missing).encode())
        for n in (True, 0, 9):
            with self.assertRaises(ValueError):
                analyze(report(), n)
        for change in (dict(extra=1), dict(schema=True), dict(schema=2), dict(transport="remote"),
                       dict(paneLimit=0), dict(paneLimit=9), dict(paneLimit=True), dict(paneLimit=2.0),
                       dict(tabs=0), dict(tabs=True), dict(tabs=2),
                       dict(panes=0), dict(panes=2, displayStates={"notifications": 2}),
                       dict(softwareFallbacks=-1), dict(softwareFallbacks=2), dict(softwareFallbacks=0.0)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                analyze(report(**change))
        for states in ({}, {"active": 2}, {"notifications": 0, "polling": 2}, {"polling": -1, "stale": 3},
                       {"polling": 1}, {"polling": 3}, {"polling": 2.0}, {"polling": True, "stale": 1}):
            with self.subTest(states=states), self.assertRaises(ValueError):
                analyze(report(panes=2, paneLimit=8, displayStates=states))

    def test_totals_are_unsigned_64_bit_counts(self):
        self.assertTrue(analyze(report(totals={**TOTALS, "queueRejections": 2**64 - 1}))[0])
        for key in TOTALS:
            missing = dict(TOTALS)
            del missing[key]
            with self.assertRaises(ValueError):
                analyze(report(totals=missing))
        for bad in ([], {**TOTALS, "extra": 0}, *({**TOTALS, "timerTicks": n} for n in (True, 0.0, -1, 2**64))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                analyze(report(totals=bad))

    def test_duplicate_keys_invalid_bytes_and_excess_input(self):
        raw = report()
        exact = raw.ljust(4096)
        self.assertTrue(analyze(exact)[0])
        for bad in (exact + b" ", b"\xff", b"[" * 1500 + b"]" * 1500, b"", b"[]", raw[:-1],
                    raw.replace(b'"schema":1', b'"schema":1,"schema":1'),
                    raw.replace(b'"timerTicks":0', b'"timerTicks":0,"timerTicks":0')):
            with self.assertRaises(ValueError):
                analyze(bad)

    def test_cli_uses_regular_files_and_does_not_echo_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            good = root / "private name.json"
            good.write_bytes(report())
            self.assertEqual(cli(good).returncode, 0)
            ok = cli(good, "--expect-active", "1")
            self.assertEqual((ok.returncode, ok.stderr), (0, b""))
            self.assertIn(b"Count and states match.", ok.stdout)
            miss = cli(good, "--expect-active", "2")
            self.assertEqual(miss.returncode, 1)
            self.assertIn(b"Count or states differ.", miss.stdout)
            self.assertNotIn(b"private", miss.stdout + miss.stderr)
            bad = root / "private-file"
            bad.write_bytes(report(extra="do-not-echo"))
            link, fifo = root / "link", root / "pipe"
            link.symlink_to(good)
            os.mkfifo(fifo)
            self.assertIn(b"Check the saved file's path", cli(root / "missing").stderr)
            self.assertIn(b"invalid report", cli(bad).stderr)
            for args in ((bad,), (root,), (link,), (fifo,), (root / "missing",), (good, "--expect-active", "9"),
                         (good, "--expect-active", "0"), (good, "--expect-active", "do-not-echo"), (good, bad)):
                result = cli(*args)
                self.assertEqual(result.returncode, 2)
                self.assertFalse(result.stdout)
                self.assertTrue(result.stderr)
                for value in (b"private", b"do-not-echo", os.fsencode(tmp)):
                    self.assertNotIn(value, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
