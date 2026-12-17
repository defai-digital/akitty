"""Check classification and completeness without an external suite dependency."""
from pathlib import Path
import runpy
import unittest

summarize = runpy.run_path(str(Path(__file__).with_name("qualify-esctest.py")))["summarize"]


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


if __name__ == "__main__":
    unittest.main()
