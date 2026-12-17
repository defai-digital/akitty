"""Exercise measurement and cleanup on a private daemon with real PTYs."""
import json
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
COMMAND = [sys.executable, str(ROOT / "scripts/workspace-soak.py"),
           "--helper", str(ROOT / "target/debug/akitty-workspace")]


class WorkspaceSoakTests(unittest.TestCase):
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

    def test_invalid_duration_or_capacity_is_rejected_before_startup(self):
        for options in [
            ["--cycles", "0"], ["--cycles", "101"], ["--cycles", "2", "--seconds", "129601"],
            ["--workspaces", "5", "--panes", "8"], ["--workspaces", "1", "--panes", "9"],
        ]:
            with self.subTest(options=options):
                result = subprocess.run([*COMMAND, *options], capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertIn("maximum 72 hours", result.stderr)


if __name__ == "__main__":
    unittest.main()
