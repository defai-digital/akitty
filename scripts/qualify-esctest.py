#!/usr/bin/env python3
"""Run unmodified esctest2 in the native PTY or a separate diagnostic grid."""
from __future__ import annotations

import argparse
from collections import Counter
from contextlib import ExitStack
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[1]
SUITE = "82893b9fcf97cedc5c856d70dc2fbfde8a3bc6bb"
TOTAL = 640
MAX_LOG = 16 * 1024 * 1024
SUMMARY = re.compile(r"^\*{3} (\d+) tests? passed, (\d+) known bugs?, (\d+) tests? failed \*{3}$", re.I | re.M)
CASES = re.compile(r"^Run test: ([A-Za-z0-9_]+)\.([A-Za-z0-9_]+)$", re.M)
COLOR_READ = re.compile(r"Read: ;[0-9]{1,3};rgb:[\da-fA-F]{4}/[\da-fA-F]{4}/[\da-fA-F]{4}\n", re.ASCII)


def summarize(log: str, *, full: bool, verdicts: dict | None = None) -> dict:
    """The upstream runner can exit zero even when tests fail. Check its own totals."""
    summaries = list(SUMMARY.finditer(log))
    if len(summaries) != 1:
        raise ValueError("Missing or ambiguous external test summary")
    summary = summaries[0]
    totals = tuple(map(int, summary.groups()))
    tests = list(CASES.finditer(log))
    if (not tests or tests[-1].start() >= summary.start() or len(tests) != sum(totals)
            or len({t.groups() for t in tests}) != len(tests) or (full and len(tests) != TOTAL)):
        raise ValueError("Incomplete or duplicate test list")
    counts = Counter()
    families = {}
    for case, end in zip(tests, tests[1:] + [summary]):
        result = log[case.end():end.start()].strip()
        # The suite can print a palette read before reporting a result.
        # Require the verdict itself and reject other unrecognized output.
        if diagnostic := COLOR_READ.match(result):
            result = result[diagnostic.end():]
        if result == "Passed.":
            kind = "passed"
        elif result.startswith("Fails as expected:"):
            kind = "expected_difference"
        elif result.startswith(f"*** TEST {case[1]}.{case[2]} FAILED:"):
            if "\n    reset()\n" in result:
                raise ValueError("External test setup failed before the case ran")
            if "esctypes.InternalError: Timeout waiting to read." in result:
                kind = "checksum_timeout" if "GetChecksumOfRect" in result else "other_timeout"
            elif "esctypes.InternalError: Should have failed:" in result:
                kind = "unexpected_success"
            elif "esctypes.ChecksumException:" in result:
                kind = "checksum_mismatch"
            elif "esctypes.GraphicRenditionException:" in result or "esctypes.SGRInRectException:" in result:
                kind = "style_mismatch"
            elif "esctypes.TestFailure:" in result:
                kind = "assertion"
            else:
                kind = "other_failure"
        else:
            raise ValueError("Unrecognized test result")
        counts[kind] += 1
        families.setdefault(case[1], Counter())[kind] += 1
        if verdicts is not None:
            verdicts[case.groups()] = kind
    failed = len(tests) - counts["passed"] - counts["expected_difference"]
    if totals != (counts["passed"], counts["expected_difference"], failed):
        raise ValueError("Case results disagree with the external test summary")
    return {"cases": len(tests), "failed": failed, "counts": counts, "families": families}


class Buffer(ctypes.Structure):
    _fields_ = [("data", ctypes.c_void_p), ("size", ctypes.c_size_t)]


def core(work: Path):
    """Link the existing C ABI for this run only. Keep all terminal I/O inside the core."""
    environment = dict(os.environ, MACOSX_DEPLOYMENT_TARGET="27.2")
    subprocess.run(["/bin/bash", "-ec", "source scripts/rust-toolchain.sh; "
                    "cargo build --locked --lib -p akitty-core --target-dir target"], cwd=ROOT,
                   check=True, env=environment, timeout=600)
    library = work / "native.dylib"
    subprocess.run(["xcrun", "clang", "-dynamiclib", "-mmacosx-version-min=27.2",
                    "-Wl,-u,_akitty_request_v1", "-Wl,-u,_akitty_buffer_free_v1", "-Wl,-u,_akitty_abi_version",
                    "-L", "target/debug", "-lakitty_core", "-framework", "Security", "-framework", "Foundation",
                    "-o", library], cwd=ROOT, check=True, env=environment, timeout=60)
    lib = ctypes.CDLL(str(library))
    lib.akitty_request_v1.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
    lib.akitty_request_v1.restype = Buffer
    lib.akitty_buffer_free_v1.argtypes = [Buffer]
    lib.akitty_buffer_free_v1.restype = None
    if lib.akitty_abi_version() != 1:
        raise ValueError("Expected AkiTTY ABI 1")

    def request(op: str, **fields):
        payload = json.dumps(dict(op=op, **fields)).encode()
        answer = lib.akitty_request_v1(payload, len(payload))
        if not answer.data:
            raise ValueError("No ABI response")
        try:
            if not 0 < answer.size <= 8 * 1024 * 1024:
                raise ValueError("Invalid ABI response length")
            obj = json.loads(ctypes.string_at(answer.data, answer.size))
            if obj.get("version") != 1 or obj.get("ok") is not True:
                raise ValueError(f"Native {op} operation failed")
            return obj["data"]
        finally:
            lib.akitty_buffer_free_v1(answer)
    return request


def git(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", root, *args], text=True, timeout=30).strip()


def grid_driver() -> Path:
    """Only this test executable answers rectangle queries for its own fresh VT."""
    environment = dict(os.environ, MACOSX_DEPLOYMENT_TARGET="27.2")
    subprocess.run(["/bin/bash", "-ec", "source scripts/rust-toolchain.sh; "
                    "cargo build --locked -p akitty-core --example esctest_grid --target-dir target"],
                   cwd=ROOT, check=True, env=environment, timeout=600)
    return ROOT / "target/debug/examples/esctest_grid"


def check_probe(raw: bytes, *, full: bool) -> dict:
    stats = json.loads(raw)
    keys = {"answered", "unsupported", "style_answered", "style_unsupported"}
    if (not isinstance(stats, dict) or set(stats) != keys
            or not all(type(value) is int and 0 <= value <= 2**64 - 1 for value in stats.values())
            or (full and not (stats["answered"] and stats["style_answered"]))):
        raise ValueError("Invalid grid driver results")
    return stats


def run_grid(driver: Path, shell: Path, work: Path) -> bytes:
    """Keep the private PTY master entirely separate from the native app and ABI."""
    stats = work / "probe.json"
    with ExitStack() as processes, stats.open("wb") as output:
        with ExitStack() as fds:
            master, slave = os.openpty()
            fds.callback(os.close, master)
            fds.callback(os.close, slave)
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 25, 80, 0, 0))
            probe = processes.enter_context(subprocess.Popen(
                [driver, "--private-pty"], cwd=work, stdin=master, stdout=master, stderr=output, start_new_session=True))
            processes.callback(probe.kill)
            # The script execs the suite directly, so the timeout covers the actual test process.
            suite = processes.enter_context(subprocess.Popen(
                [shell], cwd=work, stdin=slave, stdout=slave, stderr=subprocess.DEVNULL, start_new_session=True))
            processes.callback(suite.kill)
        if suite.wait(timeout=1800) or probe.wait(timeout=10):
            raise ValueError("The grid driver or external suite failed")
    if not 0 < stats.stat().st_size <= 192:
        raise ValueError("Missing or oversized grid driver results")
    return stats.read_bytes()


def run(suite: Path, group: str | None, work: Path, *, grid: bool = False, verdicts: dict | None = None) -> dict:
    suite = suite.resolve(strict=True)
    if (git(suite, "rev-parse", "HEAD") != SUITE or
            git(suite, "status", "--porcelain", "--ignored", "--untracked-files=all", "--", "esctest")):
        raise ValueError(f"Provide an unmodified esctest2 checkout at {SUITE}")
    script = suite / "esctest/esctest.py"
    if not script.is_file() or script.resolve() != script:
        raise ValueError("Missing esctest2 runner")
    if group is not None and not re.fullmatch(r"[A-Za-z0-9_]{1,80}", group):
        raise ValueError("Provide a single test family name")
    revision = git(ROOT, "rev-parse", "HEAD")
    inputs = ["crates", "Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "scripts/qualify-esctest.py"]
    changed = bool(git(ROOT, "status", "--porcelain", "--untracked-files=all", "--", *inputs))
    if grid:
        driver = grid_driver()
        evidence = {"grid_driver_sha256": hashlib.sha256(driver.read_bytes()).hexdigest(),
                    "profile": "xterm-checksum-334", "mode": "test-only-vt-grid"}
    else:
        request = core(work)
        evidence = {"native_library_sha256": hashlib.sha256((work / "native.dylib").read_bytes()).hexdigest(),
                    "profile": "xterm", "mode": "native-pty"}
    command = ["/usr/bin/env", "-i", "HOME=" + str(work), "TMPDIR=" + str(work), "TERM=xterm-256color",
               "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", sys.executable, "-B", "-s", str(script),
               "--logfile", str(work / "suite.log"), "--no-print-logs", "--expected-terminal=xterm", "--timeout=1"]
    if group:
        command.append("--include=^" + group + r"\.")
    if grid:
        command.append("--xterm-checksum=334")
    shell = work / "suite-shell"
    line = shlex.join(command) + " 2>stderr\n"
    line = "exec " + line if grid else line + "printf '%s\\n' \"$?\" >result\n"
    shell.write_text("#!/bin/sh\nulimit -f 32768 || exit 1\n" + line, encoding="utf8")
    shell.chmod(0o700)
    start = time.monotonic()
    if grid:
        evidence["grid_queries"] = check_probe(run_grid(driver, shell, work), full=group is None)
    else:
        session = request("create", shell=str(shell), cwd=str(work), cols=80, rows=25, scrollback=0)["id"]
        try:
            while not request("shell_state", id=session)["exited"]:
                if time.monotonic() - start > 1800:
                    raise TimeoutError("The suite did not exit within 30 minutes")
                time.sleep(0.1)
        finally:
            request("close", id=session)
        if (work / "result").read_bytes() != b"0\n":
            raise ValueError("The external suite exited unsuccessfully")
    log = work / "suite.log"
    if (work / "stderr").stat().st_size or not 0 < log.stat().st_size <= MAX_LOG:
        raise ValueError("The external suite failed to run cleanly")
    if git(ROOT, "rev-parse", "HEAD") != revision or (not changed and git(ROOT, "status", "--porcelain", "--", *inputs)):
        raise ValueError("The source revision changed during the run")
    raw = log.read_bytes()
    results = summarize(raw.decode("utf8"), full=group is None, verdicts=verdicts)
    if group and list(results["families"]) != [group]:
        raise ValueError("Unexpected external test selection")
    return {"source": revision, "modified_core": changed, "esctest2": SUITE, "family": group or "all",
            **evidence, "tty": "80x25", "timeout_seconds": 1, "scrollback": 0,
            "host": platform.machine(), "macos": platform.mac_ver()[0], "python": platform.python_version(),
            "elapsed_seconds": round(time.monotonic() - start, 3), "log_sha256": hashlib.sha256(raw).hexdigest(),
            **results}


def compare_cases(native: dict, grid: dict) -> dict:
    if not native or native.keys() != grid.keys():
        raise ValueError("Native and grid runs must cover the same cases")
    pairs = {}
    for name, result in native.items():
        pairs.setdefault(result, Counter())[grid[name]] += 1
    return pairs


def compare(suite: Path, group: str | None, work: Path) -> dict:
    native_cases, grid_cases = {}, {}
    (work / "native").mkdir()
    (work / "grid").mkdir()
    native = run(suite, group, work / "native", verdicts=native_cases)
    grid = run(suite, group, work / "grid", grid=True, verdicts=grid_cases)
    if native["source"] != grid["source"] or native["modified_core"] or grid["modified_core"]:
        raise ValueError("Compare the two runs on one clean source revision")
    return {"native": native, "grid": grid, "native_to_grid": compare_cases(native_cases, grid_cases)}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", type=Path, help="path to the pinned esctest2 checkout")
    parser.add_argument("--family", help="limit diagnostics to one family, for example DECALNTests")
    profiles = parser.add_mutually_exclusive_group()
    profiles.add_argument("--grid", action="store_true",
                          help="diagnose text and style with a private VT outside the native app")
    profiles.add_argument("--compare-grid", action="store_true",
                          help="run native and diagnostic profiles on one clean revision and match individual cases")
    args = parser.parse_args()
    try:
        with tempfile.TemporaryDirectory(prefix="akitty-esctest-") as directory:
            work = Path(directory).resolve()
            if args.compare_grid:
                report = compare(args.suite, args.family, work)
                failed = report["native"]["failed"] or report["grid"]["failed"]
            else:
                report = run(args.suite, args.family, work, grid=args.grid)
                failed = report["failed"]
        print(json.dumps(report, sort_keys=True, indent=2))
        return 1 if failed else 0
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Qualification incomplete. {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
