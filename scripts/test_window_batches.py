"""Check XCTest selection and result accounting with a synthetic SwiftPM listing."""

from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import re
import runpy
import unittest
from unittest.mock import MagicMock, patch

SCRIPT = str(Path(__file__).with_name("run-window-tests.py"))
runner = runpy.run_path(SCRIPT)


class WindowBatches(unittest.TestCase):
    def test_discovery_keeps_new_cases_and_excludes_only_the_named_audits(self):
        isolated = "AkittyKitTests.WorkspaceTests/testOne"
        width = runner["BATCH_SIZE"]
        names = sorted(runner["OPTIONAL"] | {isolated + str(i) for i in range(width - 1)})
        listing = ["OtherTests.Suite/testOther", isolated] + names[::-1]
        batches = []

        def launch(command, **kwargs):
            selected = sorted(name for name in listing if re.search(command[-1], name))
            batches.append(selected)
            process = MagicMock()
            process.__enter__.return_value = process
            process.wait.return_value = 0
            process.stdout = [f"Test Case '-[{name.replace('/', ' ')}]' passed\n" for name in selected]
            return process

        with patch("subprocess.check_output", return_value="\n".join(listing)), \
                patch("subprocess.Popen", side_effect=launch), redirect_stdout(StringIO()):
            runner["run_suites"]("^AkittyKitTests[.]", [isolated])
            self.assertEqual(batches, [names[:width], names[width:]])
            with self.assertRaisesRegex(SystemExit, "Missing isolated"):
                runner["run_suites"]("^AkittyKitTests[.]", [isolated + "Missing"])
            with self.assertRaisesRegex(SystemExit, "Missing opt-in"):
                runner["run_suites"]("^AkittyKitTests[.]Workspace", [isolated])

    def test_success_status_still_needs_one_result_for_each_selected_case(self):
        name = "AkittyKitTests.WorkspaceTests/testOne"
        line = "Test Case '-[AkittyKitTests.WorkspaceTests testOne]' passed (0.123 seconds).\n"
        with patch("subprocess.Popen") as launch, redirect_stdout(StringIO()):
            process = launch.return_value.__enter__.return_value
            process.wait.return_value = 0
            process.stdout = [line]
            runner["run_batch"]([name])
            for output, message in [([], "Missing results"), ([line, line], "extra results"),
                                    ([line.replace("passed", "skipped")], "Unexpected skips"),
                                    ([line.replace("testOne", "testOneMore")], "Missing results")]:
                with self.subTest(output=output), self.assertRaisesRegex(SystemExit, message):
                    process.stdout = output
                    runner["run_batch"]([name])
            process.stdout = [line]
            process.wait.return_value = 1
            with self.assertRaisesRegex(SystemExit, "batch failed"):
                runner["run_batch"]([name])

    def test_isolated_audit_skip_requires_an_accessibility_permission_message(self):
        name = "AkittyKitTests.WorkspaceTests/testAudit"
        result = "Test Case '-[AkittyKitTests.WorkspaceTests testAudit]' skipped (0.01 seconds).\n"
        with patch("subprocess.Popen") as launch, redirect_stdout(StringIO()), redirect_stderr(StringIO()) as log:
            process = launch.return_value.__enter__.return_value
            process.wait.return_value = 0
            process.stdout = ["Test skipped - other reason\n", result]
            with self.assertRaisesRegex(SystemExit, "Unexpected skips"):
                runner["run_batch"]([name], accessibility=True)
            process.stdout = ["Test skipped - Needs the Accessibility permission\n", result]
            runner["run_batch"]([name], accessibility=True)
            self.assertIn(name, log.getvalue())

    def test_accessibility_gate_runs_every_audit_and_reports_only_the_failures(self):
        names = ["AkittyKitTests.WorkspaceTests/test" + n for n in ("First", "Second", "Third")]
        with patch("sys.argv", [SCRIPT, "--accessibility", *names]), \
                patch("subprocess.Popen") as launch, redirect_stdout(StringIO()):
            process = launch.return_value.__enter__.return_value
            process.wait.side_effect = [1, 0, 0]
            process.stdout = ["Test Case '-[AkittyKitTests.WorkspaceTests testSecond]' passed (0.1 seconds).\n"]
            with self.assertRaisesRegex(SystemExit, "Failed accessibility audits") as failed:
                runpy.run_path(SCRIPT, run_name="__main__")
            self.assertEqual(launch.call_count, 3)
            reported = [line.split()[0] for line in str(failed.exception).splitlines()[1:]]
            self.assertEqual(reported, [names[0], names[2]])


if __name__ == "__main__":
    unittest.main()
