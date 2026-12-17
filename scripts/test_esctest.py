"""Check classification and completeness without an external suite dependency."""
from pathlib import Path
import runpy
import shlex
import sys
import tempfile
import unittest

runner = runpy.run_path(str(Path(__file__).with_name("qualify-esctest.py")))
summarize = runner["summarize"]
check_probe = runner["check_probe"]


class EsctestReportTests(unittest.TestCase):
    def test_reconcile_all_results_even_when_the_external_process_exits_zero(self):
        log = """Run test: Move.test_1
Passed.
Run test: Move.test_2
Fails as expected: profile difference
Run test: Move.test_3
*** TEST Move.test_3 FAILED:
esctypes.TestFailure: mismatch
Run test: Read.test_4
*** TEST Read.test_4 FAILED:
GetChecksumOfRect
esctypes.InternalError: Timeout waiting to read.
Run test: Read.test_5
*** TEST Read.test_5 FAILED:
esctypes.InternalError: Timeout waiting to read.
Run test: Read.test_6
*** TEST Read.test_6 FAILED:
esctypes.InternalError: Should have failed: command was accepted
Run test: Read.test_7
*** TEST Read.test_7 FAILED:
unexpected condition
*** 1 test passed, 1 known bug, 5 TESTS FAILED ***
"""
        result = summarize(log, full=False)
        self.assertEqual((result["cases"], result["failed"]), (7, 5))
        self.assertEqual(result["families"]["Move"], {"passed": 1, "expected_difference": 1, "assertion": 1})
        self.assertEqual(result["families"]["Read"], {"checksum_timeout": 1, "other_timeout": 1,
                                                       "unexpected_success": 1, "other_failure": 1})

    def test_reject_missing_duplicate_or_misreported_results(self):
        case = "Run test: Example.test_one\nPassed.\n"
        end = "*** 1 test passed, 0 known bugs, 0 tests failed ***\n"
        for log in [case, end, case + end + end, end + case, case + case + end.replace("1 test", "2 tests"),
                    case + end.replace("1 test passed, 0 known bugs", "0 tests passed, 1 known bug"),
                    case.replace("Passed.", "Interrupted") + end]:
            with self.subTest(log=log), self.assertRaises(ValueError):
                summarize(log, full=False)
        self.assertEqual(summarize(case + end, full=False)["failed"], 0)
        with self.assertRaises(ValueError):
            summarize(case + end, full=True)

    def test_color_diagnostic_needs_a_complete_result(self):
        start = "Run test: Palette.test_query\n"
        end = "*** 1 test passed, 0 known bugs, 0 tests failed ***\n"
        color = "Read: ;7;rgb:1234/abcd/0000\n"
        self.assertEqual(summarize(start + color + "Passed.\n" + end, full=False)["failed"], 0)
        for invalid in [color, "Read: unexpected\nPassed.\n", "Passed.\nPassed.\n", "Interrupted\nPassed.\n"]:
            with self.subTest(result=invalid), self.assertRaises(ValueError):
                summarize(start + invalid + end, full=False)

    def test_setup_failures_and_mismatched_failure_names_invalidate_the_run(self):
        start = "Run test: View.test_size\n"
        end = "esctypes.InternalError: Timeout waiting to read.\n*** 0 tests passed, 0 known bugs, 1 test failed ***\n"
        for failure in ["*** TEST Other.test_case FAILED:\n",
                        "*** TEST View.test_size FAILED:\nTraceback:\n    reset()\n"]:
            with self.subTest(failure=failure), self.assertRaises(ValueError):
                summarize(start + failure + end, full=False)

    def test_checksum_mismatch_is_distinct_from_unanswered_query(self):
        log = ("Run test: Rect.test_pixels\n*** TEST Rect.test_pixels FAILED:\n"
               "esctypes.ChecksumException: values differ\n"
               "*** 0 tests passed, 0 known bugs, 1 test failed ***\n")
        self.assertEqual(summarize(log, full=False)["counts"], {"checksum_mismatch": 1})

    def test_attribute_mismatches_are_distinct_from_timeouts(self):
        for name in ["GraphicRenditionException", "SGRInRectException"]:
            log = (f"Run test: Attr.test_one\n*** TEST Attr.test_one FAILED:\nesctypes.{name}: mismatch\n"
                   "*** 0 tests passed, 0 known bugs, 1 test failed ***\n")
            self.assertEqual(summarize(log, full=False)["counts"], {"style_mismatch": 1})


class GridProbeTests(unittest.TestCase):
    def test_comparison_matches_case_identity_and_preserves_profile_verdicts(self):
        passed = "Run test: Cells.test_a\nPassed.\n"
        expected = "Run test: Other.test_a\nFails as expected: difference\n"
        timeout = ("Run test: Cells.test_a\n*** TEST Cells.test_a FAILED:\nGetChecksumOfRect\n"
                   "esctypes.InternalError: Timeout waiting to read.\n")
        native, grid = {}, {}
        summarize(timeout + expected + "*** 0 tests passed, 1 known bug, 1 test failed ***\n",
                  full=False, verdicts=native)
        summarize(expected + passed + "*** 1 test passed, 1 known bug, 0 tests failed ***\n",
                  full=False, verdicts=grid)
        self.assertEqual(runner["compare_cases"](native, grid),
                         {"checksum_timeout": {"passed": 1}, "expected_difference": {"expected_difference": 1}})
        grid["Cells", "test_b"] = grid.pop(("Cells", "test_a"))
        with self.assertRaisesRegex(ValueError, "same cases"):
            runner["compare_cases"](native, grid)

    def test_complete_diagnostic_requires_real_rectangles(self):
        empty = b'{"answered":0,"unsupported":0,"style_answered":0,"style_unsupported":0}'
        self.assertEqual(check_probe(empty, full=False), {"answered": 0, "unsupported": 0,
                                                        "style_answered": 0, "style_unsupported": 0})
        valid = empty.replace(b'answered":0', b'answered":1')
        self.assertEqual(check_probe(valid, full=True)["style_answered"], 1)
        for raw in [empty, b'{"answered":1}', valid.replace(b':1', b':true'), valid.replace(b':0', b':-1'),
                    valid.replace(b'style_answered":1', b'style_answered":0'), valid[:-1] + b',"extra":1}']:
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                check_probe(raw, full=True)

    @unittest.skipUnless(sys.platform == "darwin", "native build host required")
    def test_private_pty_delivers_mixed_replies_and_reports_exit_status(self):
        driver = runner["grid_driver"]()
        with tempfile.TemporaryDirectory(prefix="test-grid-") as directory:
            work = Path(directory).resolve()
            shell = work / "suite-shell"
            shell.write_text("#!/bin/sh\nexec " + shlex.quote(sys.executable) + " -B -s fixture.py\n")
            shell.chmod(0o700)
            fixture = work / "fixture.py"
            fixture.write_text(r"""
import os, signal, tty
signal.alarm(5)
tty.setraw(0)
if os.get_terminal_size(0) != (80, 25):
    raise SystemExit(1)
os.write(1, b"\x1b[1mA\x1b[6n\x1b[7;1;1;1;1;2*y\x1b[1;1;1;1#|")
expected = b"\x1b[1;2R\x1bP7!~0061\x1b\\\x1b[0;1m"
actual = b""
while len(actual) < len(expected):
    chunk = os.read(0, 128)
    if not chunk:
        raise SystemExit(2)
    actual += chunk
raise SystemExit(0 if actual == expected else 3)
""")
            readout = runner["run_grid"](driver, shell, work)
            self.assertEqual(check_probe(readout, full=True), {"answered": 1, "unsupported": 0,
                                                               "style_answered": 1, "style_unsupported": 0})
            fixture.write_text("raise SystemExit(99)\n")
            with self.assertRaisesRegex(ValueError, "suite failed"):
                runner["run_grid"](driver, shell, work)


if __name__ == "__main__":
    unittest.main()
