#!/usr/bin/env python3
"""Run an external, unmodified esctest2 checkout inside AkiTTY's real PTY."""
from __future__ import annotations

import argparse
from collections import Counter
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SUITE = "82893b9fcf97cedc5c856d70dc2fbfde8a3bc6bb"
TOTAL = 640
MAX_LOG = 16 * 1024 * 1024
SUMMARY = re.compile(r"^\*{3} (\d+) tests? passed, (\d+) known bugs?, (\d+) tests? failed \*{3}$", re.I | re.M)
CASES = re.compile(r"^Run test: ([A-Za-z0-9_]+)\.([A-Za-z0-9_]+)$", re.M)
COLOR_READ = re.compile(r"Read: ;[0-9]{1,3};rgb:[\da-fA-F]{4}/[\da-fA-F]{4}/[\da-fA-F]{4}\n", re.ASCII)


def summarize(log: str, *, full: bool) -> dict:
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
            elif "esctypes.TestFailure:" in result:
                kind = "assertion"
            else:
                kind = "other_failure"
        else:
            raise ValueError("Unrecognized test result")
        counts[kind] += 1
        families.setdefault(case[1], Counter())[kind] += 1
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


def run(suite: Path, group: str | None, work: Path) -> dict:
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
    inputs = ["crates", "Cargo.toml", "Cargo.lock", "rust-toolchain.toml"]
    changed = bool(git(ROOT, "status", "--porcelain", "--", *inputs))
    request = core(work)
    native_digest = hashlib.sha256((work / "native.dylib").read_bytes()).hexdigest()
    command = ["/usr/bin/env", "-i", "HOME=" + str(work), "TMPDIR=" + str(work), "TERM=xterm-256color",
               "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", sys.executable, "-B", "-s", str(script),
               "--logfile", str(work / "suite.log"), "--no-print-logs", "--expected-terminal=xterm", "--timeout=1"]
    if group:
        command.append("--include=^" + group + r"\.")
    shell = work / "suite-shell"
    shell.write_text("#!/bin/sh\nulimit -f 32768 || exit 1\n" + shlex.join(command)
                     + " 2>stderr\nprintf '%s\\n' \"$?\" >result\n", encoding="utf8")
    shell.chmod(0o700)
    start = time.monotonic()
    session = request("create", shell=str(shell), cwd=str(work), cols=80, rows=25, scrollback=0)["id"]
    try:
        while not request("shell_state", id=session)["exited"]:
            if time.monotonic() - start > 1800:
                raise TimeoutError("The suite did not exit within 30 minutes")
            time.sleep(0.1)
    finally:
        request("close", id=session)
    log = work / "suite.log"
    if ((work / "result").read_bytes() != b"0\n" or (work / "stderr").stat().st_size
            or not 0 < log.stat().st_size <= MAX_LOG):
        raise ValueError("The external suite failed to run cleanly")
    if git(ROOT, "rev-parse", "HEAD") != revision or (not changed and git(ROOT, "status", "--porcelain", "--", *inputs)):
        raise ValueError("The source revision changed during the run")
    raw = log.read_bytes()
    results = summarize(raw.decode("utf8"), full=group is None)
    if group and list(results["families"]) != [group]:
        raise ValueError("Unexpected external test selection")
    return {"source": revision, "modified_core": changed, "esctest2": SUITE, "family": group or "all",
            "native_library_sha256": native_digest,
            "profile": "xterm", "tty": "80x25", "timeout_seconds": 1, "scrollback": 0,
            "host": platform.machine(), "macos": platform.mac_ver()[0], "python": platform.python_version(),
            "elapsed_seconds": round(time.monotonic() - start, 3), "log_sha256": hashlib.sha256(raw).hexdigest(),
            **results}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", type=Path, help="path to the pinned esctest2 checkout")
    parser.add_argument("--family", help="limit diagnostics to one family, for example DECALNTests")
    args = parser.parse_args()
    try:
        with tempfile.TemporaryDirectory(prefix="akitty-esctest-") as directory:
            report = run(args.suite, args.family, Path(directory).resolve())
        print(json.dumps(report, sort_keys=True, indent=2))
        return 1 if report["failed"] else 0
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Qualification incomplete. {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
