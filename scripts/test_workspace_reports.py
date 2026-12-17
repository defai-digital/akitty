"""Reconcile the published workspace measurements without rerunning the workloads."""

import json
from pathlib import Path
import re
import unittest


DOCS = Path(__file__).resolve().parents[1] / "docs"


class WorkspaceReports(unittest.TestCase):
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
                    self.check_programs(data)
                else:
                    self.check_ssh(data)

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
                      data["verified_shell_resize_signals"]]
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

    def check_pty(self, data):
        workspaces, panes = data["workspaces"], data["panes_per_workspace"]
        cycles = data.get("cycles", 1)
        self.assertTrue(1 <= workspaces * panes <= 32 and 1 <= cycles <= 100)
        self.assertGreaterEqual(data["elapsed_seconds"], data["requested_seconds"])
        total = data["verified_output_samples"]
        self.assertGreater(total, 0)
        self.assertEqual(total, sum(data["input_to_snapshot_histogram_upper_ms"].values()))
        rounds, remainder = divmod(total, panes)
        self.assertEqual(remainder, 0)
        every = data["reattach_every"]
        # Each worker can end a cycle partway through a reattachment interval.
        partial = rounds - every * data["verified_reattachments"]
        self.assertTrue(0 <= partial <= (every - 1) * cycles * workspaces)
        samples = data["daemon_samples"]
        self.assertEqual(samples[0], {"seconds": 0, **data["daemon_baseline"]})
        self.assertEqual([s["seconds"] for s in samples], sorted({s["seconds"] for s in samples}))
        for key in ("rss_kib", "threads", "descriptors"):
            self.assertLessEqual(max(row[key] for row in samples), data["daemon_peak"][key])
        self.check_settled(data["daemon_baseline"], data["daemon_after"])
        if cycles > 1:
            self.assertEqual(cycles * data["seconds_per_cycle"], data["requested_seconds"])
            self.assertEqual([row["cycle"] for row in data["cycle_samples"]], list(range(1, cycles + 1)))
            for row in data["cycle_samples"]:
                self.check_settled(data["daemon_baseline"], row)
        if "agent" in data:
            self.assertEqual((data["provider"], data["protocol"]), ("echo", "ACP 1"))
            self.assertEqual(data["verified_agent_exits"], cycles * workspaces * panes)
            self.assertCountEqual([(g["cycle"], g["workspace"]) for g in data["agent_groups"]],
                                  [(c, w) for c in range(1, cycles + 1) for w in range(workspaces)])
            for group in data["agent_groups"]:
                rows = group["rss_samples"]
                self.assertGreaterEqual(len(rows), 2)
                self.assertTrue(all(row["rss_kib"] > 0 for row in rows))

    def check_programs(self, data):
        rounds = data["reattachments"]
        editors = len({"vim", "nvim"} & data["versions"].keys())
        self.assertEqual(data["panes"], 1 + len(data["versions"]))
        self.assertEqual(data["verified_files_after_writes"], rounds * editors)
        self.assertEqual(data["verified_program_grids"], rounds * data["panes"])
        self.assertGreaterEqual(data["elapsed_seconds"], rounds * data["detached_seconds_per_round"])
        self.check_settled(data["daemon_before"], data["daemon_after"])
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
            self.assertEqual([s["round"] for s in resources["samples"]], sorted({1, rounds, *range(100, rounds + 1, 100)}))
            for key in ("threads", "descriptors"):
                self.assertLess(resources["ended"][key], resources["attached"][key])
        else:
            self.assertEqual((reconnects, data["panes"]), (100, 4))
            self.assertEqual(data["verified_output_samples"], (1 + reconnects) * data["panes"])
            self.assertCountEqual(data["remote_permissions"]["cancelled_by"],
                                  ["writer_disconnect", "control_disconnect", "deadline"])
            self.assertEqual(data["remote_permissions"]["reattach_receipts"], 2)


if __name__ == "__main__":
    unittest.main()
