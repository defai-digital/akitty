#!/usr/bin/env python3
"""Run window-heavy XCTest suites in small processes after the Swift build."""
from collections import Counter
import re
import subprocess
import sys

BATCH_SIZE = 24
OPTIONAL = {
    "AkittyKitTests.AgentLiveTests/testThreeRealAgentsAreAnsweredThroughAkiTTYAtOnce",
    "AkittyKitTests.WorkspaceTests/testAppIntentsAndSSHReviewWithLinuxPTY",
}
# SwiftPM can exit successfully when a filter matches zero tests. Check
# XCTest outcomes so a missing or duplicated case fails the gate.
OUTCOME = re.compile(r"Test Case '-\[([^ ]+) ([^]]+)\]' (passed|skipped)\b")


def run_batch(names, *, accessibility=False):
    if not 1 <= len(names) <= BATCH_SIZE or len(names) != len(set(names)):
        raise SystemExit("Expected a nonempty batch of up to 24 distinct tests")
    pattern = "^(" + "|".join(map(re.escape, names)) + ")$"
    command = ["swift", "test", "--package-path", "macos", "--skip-build", "--filter", pattern]
    completed = Counter()
    skipped = []
    missing_permission = False
    with subprocess.Popen(command, encoding="utf-8", errors="backslashreplace",
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            # Each audit runs alone. Its XCTest skip message explicitly
            # names the permission that macOS has not granted.
            if accessibility and "Accessibility permission" in line:
                missing_permission = True
            if match := OUTCOME.search(line):
                suite, method, result = match.groups()
                name = f"{suite}/{method}"
                completed[name] += 1
                if result == "skipped":
                    skipped.append(name)
        if process.wait():
            raise SystemExit("Window XCTest batch failed")
    expected = Counter(names)
    if skipped:
        if missing_permission:
            print(f"Accessibility permission missing. Audit skipped for {skipped}", file=sys.stderr)
        elif accessibility or set(skipped) - OPTIONAL:
            raise SystemExit(f"Unexpected skips {skipped}")
    if completed != expected:
        raise SystemExit(f"Missing results {expected - completed}, extra results {completed - expected}")


def run_suites(pattern, isolated):
    listing = subprocess.check_output(["swift", "test", "list", "--package-path", "macos", "--skip-build"],
                                      text=True).splitlines()
    found = [name for name in listing if re.search(pattern, name)]
    if len(set(found)) != len(found) or len(isolated) != len(set(isolated)):
        raise SystemExit("Duplicate window test identifiers")
    if missing := set(isolated) - set(found):
        raise SystemExit(f"Missing isolated tests {sorted(missing)}")
    names = sorted(set(found) - set(isolated))
    if missing := OPTIONAL - set(names):
        raise SystemExit(f"Missing opt-in tests {sorted(missing)}")
    for start in range(0, len(names), BATCH_SIZE):
        run_batch(names[start:start + BATCH_SIZE])
    print(f"Verified results for {len(names)} window tests outside the isolated cases.")


if __name__ == "__main__":
    args = sys.argv[1:]
    if len(args) >= 3 and args[0] == "--batches":
        run_suites(args[1], args[2:])
    elif len(args) >= 2 and args[0] == "--accessibility":
        # Keep independent AppKit launches isolated. Report every unavailable
        # window, even if an earlier audit failed, and still fail the gate.
        if len(set(args[1:])) != len(args) - 1:
            raise SystemExit("Duplicate accessibility test identifiers")
        failures = []
        for audit in args[1:]:
            try:
                run_batch([audit], accessibility=True)
            except SystemExit as error:
                failures.append(f"{audit} ({error})")
        if failures:
            raise SystemExit("Failed accessibility audits\n" + "\n".join(failures))
    elif args and not args[0].startswith("-"):
        run_batch(args)
    else:
        raise SystemExit("Expected test identifiers, --batches PATTERN ISOLATED... or --accessibility TEST...")
