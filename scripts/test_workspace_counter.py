"""Test the PTY workload's deadline boundaries without relying on system load."""
from contextlib import ExitStack
import os
from pathlib import Path
import runpy
import select
import subprocess
import sys
import tempfile
import unittest


control = runpy.run_path(str(Path(__file__).with_name("check-workspace-counter.py")))


@unittest.skipUnless(sys.platform == "darwin", "The native resource probe targets macOS")
class WorkspaceCounter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        cls.program = Path(work.name) / "counter"
        # Use the actual trigger parser and batch loop. Only the synthetic
        # test binary substitutes timestamps (start, wake, finish, ...).
        harness = r"""
        #include <errno.h>
        #include <stdint.h>
        #include <stdlib.h>
        #include <time.h>
        static uint64_t timestamp(void) {
            static unsigned tick;
            if (++tick == 1) return 1;
            if (tick == 2 && getenv("SLEEP")) {
                static unsigned attempts;
                if (attempts++ < 2) { --tick; return 2; }
            }
            const char *offset = getenv(tick % 2 ? "FINISH" : "WAKE");
            return 1 + tick / 2 * 100000000ULL + strtoull(offset, NULL, 10);
        }
        static int pause_batch(const struct timespec *delay, struct timespec *remaining) {
            (void)remaining;
            if (delay->tv_sec != 0 || delay->tv_nsec != 99999999L) abort();
            errno = getenv("SLEEP")[0] == 'i' ? EINTR : EINVAL;
            return -1;
        }
        #define nanosleep pause_batch
        #define clock_gettime_nsec_np(which) timestamp()
        #include "workspace-counter.c"
        """
        include = Path(__file__).resolve().parents[1] / "benchmarks"
        subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-I", include, "-x", "c", "-", "-o", cls.program],
                       input=harness, text=True, check=True, timeout=30)

    def counter(self, trigger, wake, finish, status, **extra):
        master, slave = os.openpty()
        try:
            with subprocess.Popen([self.program], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env={"WAKE": str(wake), "FINISH": str(finish), **extra}) as process:
                try:
                    # Wait for raw mode, so the PTY never echoes a trigger
                    # or buffers it in canonical mode during process startup.
                    self.assertTrue(select.select([process.stdout], [], [], 5)[0])
                    prefix = os.read(process.stdout.fileno(), 128)
                    self.assertEqual(prefix, b"\x1b[2J\x1b[H\x1b[?25lWS_READY\r\n")
                    self.assertEqual(os.write(master, trigger), len(trigger))
                    output, error = process.communicate(timeout=5)
                finally:
                    if process.poll() is None:
                        process.kill()
                self.assertEqual(process.returncode, status)
                return prefix + output, error
        finally:
            os.close(master)
            os.close(slave)

    def test_bad_triggers_never_start_a_batch(self):
        for trigger, status in [(b"x", 22), (b"r011", 23), (b"r141", 23), (b"r00x", 23)]:
            output, error = self.counter(trigger, 0, 0, status)
            self.assertNotIn(b"BG", output)
            self.assertEqual(error, b"")

    def test_successful_run_is_identical_just_before_the_deadline(self):
        output, error = self.counter(b"r012!", 0, 99_999_999, 0)
        self.assertEqual(error, b"")
        self.assertEqual(output, b"\x1b[2J\x1b[H\x1b[?25lWS_READY\r\n" + b"".join(
            b"BG%06d build \x1b[32mok\x1b[0m\r\n" % row for row in range(1, 961)) + b"WS_DONE:000960!\r\n")

    def test_no_catchup_on_late_wake_or_finish(self):
        for wake, finish, status in [(100_000_000, 100_000_003, 27), (7, 100_000_000, 28)]:
            output, error = self.counter(b"r012", wake, finish, status)
            self.assertEqual(output.count(b"BG"), 8)
            self.assertNotIn(b"WS_DONE", output)
            self.assertEqual(error, f"WS_LATE 1 {wake} {finish}\r\n".encode())

    def test_interrupted_sleep_rechecks_the_due_time_and_other_errors_stop_the_batch(self):
        self.assertEqual(self.counter(b"r012!", 0, 1, 0, SLEEP="interrupt"), (control["stream"](12), b""))
        self.assertEqual(self.counter(b"r012", 0, 1, 25, SLEEP="error"), (control["READY"], b""))
        output, _ = self.counter(b"r012", 1, 0, 24)
        self.assertEqual(output.count(b"BG"), 8)

    def test_the_completion_marker_does_not_prove_a_clean_exit(self):
        output, error = self.counter(b"r012?", 0, 0, 30)
        self.assertEqual(output, control["stream"](12))
        self.assertEqual(error, b"")

    def client(self, args):
        stack = ExitStack()
        self.addCleanup(stack.close)
        return control["start_pty"](stack, {}, args, env={"WAKE": "0", "FINISH": "1"})

    def expect(self, master, expected):
        offset = 0
        while offset < len(expected):
            self.assertTrue(select.select([master], [], [], 5)[0])
            data = os.read(master, 16384)
            self.assertTrue(data and expected.startswith(data, offset))
            offset += len(data)

    def test_shared_pty_silent_after_completion_until_separate_stop(self):
        child, master = self.client([self.program])
        self.expect(master, control["READY"])
        self.assertEqual(os.write(master, b"r012"), 4)
        self.expect(master, control["stream"](12)[len(control["READY"]):])
        self.assertIsNone(child.poll())
        self.assertEqual(os.write(master, b"!"), 1)
        control["check_stopped"]([(child, master)])

    def test_trailing_bytes_invalidate_a_zero_exit(self):
        child, master = self.client(["/bin/sh", "-c", "printf extra"])
        with self.assertRaisesRegex(ValueError, "trailing output"):
            control["check_stopped"]([(child, master)])
        self.assertEqual(child.returncode, 0)
        self.assertEqual(os.read(master, 4), b"xtra")

    def test_failure_preserves_status_while_a_diagnostic_writer_exits(self):
        with tempfile.TemporaryDirectory() as root:
            fixture = Path(root) / "late"
            fixture.write_text(r"""#!/bin/sh
set -e
stty raw -echo
printf '\033[2J\033[H\033[?25lWS_READY\r\n'
test "$(dd bs=1 count=4 2>/dev/null)" = r015
printf 'WS_LATE 1 100000000 100000003\r\n' >&2
sleep 0.05
exit 27
""")
            fixture.chmod(0o700)
            report = {"clients": []}
            offset = len(control["READY"])
            with self.assertRaisesRegex(ValueError, f"pane 1 after {offset} bytes"):
                control["verify"](fixture, 1, 3, report)
            self.assertEqual(report["clients"], [{"pane": 1, "matched_bytes": offset, "status": 27}])
            self.assertEqual((report["idle_hold_seconds"], report["producer_seconds"], report["rows_per_pane"]),
                             (6, 15, 1200))


if __name__ == "__main__":
    unittest.main()
