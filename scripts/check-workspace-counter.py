#!/usr/bin/env python3
"""Drain a saved resource probe's producers on plain PTYs, without running the app."""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import selectors
import subprocess
import tempfile
import time


READY = b"\x1b[2J\x1b[H\x1b[?25lWS_READY\r\n"
SETTLE, WARMUP, TAIL = 3, 10, 2


def stream(seconds):
    rows = seconds * 80
    return READY + b"".join(b"BG%06d build \x1b[32mok\x1b[0m\r\n" % i for i in range(1, rows + 1)) + \
        b"WS_DONE:%06d!\r\n" % rows


def reap(child, result):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=2)
    result["status"] = child.returncode


def start_pty(stack, result, args, **options):
    master, slave = os.openpty()
    stack.callback(os.close, master)
    # Keep a slave reference through the final read. On macOS the last
    # close can discard unread output before wait() returns.
    stack.callback(os.close, slave)
    child = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave, **options)
    stack.callback(reap, child, result)
    os.set_blocking(master, False)
    return child, master


def unexpected_output(child, pane, offset):
    # A client may still be exiting after writing its diagnostic. Give
    # just that child a bounded chance to preserve its own exit status.
    try:
        child.wait(timeout=0.25)
    except subprocess.TimeoutExpired:
        pass
    raise ValueError(f"Unexpected output or exit in pane {pane} after {offset} bytes")


def check_stopped(processes):
    deadline = time.monotonic() + 5
    for pane, (child, master) in enumerate(processes, 1):
        if child.wait(timeout=max(0, deadline - time.monotonic())) != 0:
            raise ValueError(f"Producer did not exit cleanly in pane {pane}")
        try:
            extra = os.read(master, 1)
        except BlockingIOError:
            continue
        if not extra:
            raise ValueError(f"Unexpected closed PTY in pane {pane}")
        raise ValueError(f"Unexpected trailing output in pane {pane}")


def verify(program, panes, seconds, report):
    # The same bounded byte string covers every producer. No terminal
    # contents, PIDs or executable paths are copied into the report.
    duration = WARMUP + seconds + TAIL
    report.update(idle_hold_seconds=SETTLE + seconds, producer_seconds=duration, rows_per_pane=duration * 80)
    expected = stream(duration)
    started = []
    processes = []
    results = report["clients"]
    with ExitStack() as stack:
        directory = stack.enter_context(tempfile.TemporaryDirectory())
        selector = stack.enter_context(selectors.DefaultSelector())
        for index in range(panes):
            result = dict(pane=index + 1, matched_bytes=0)
            child, master = start_pty(stack, result, [program], cwd=directory,
                                      env={"HOME": directory, "PATH": "/usr/bin:/bin"})
            results.append(result)
            processes.append((child, master))
            selector.register(master, selectors.EVENT_READ, index)

        def drain(limit, interval, hold=False):
            deadline = time.monotonic() + interval
            while hold or any(r["matched_bytes"] < limit for r in results):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    if hold:
                        return
                    raise ValueError("Timed out waiting for the synthetic output")
                for key, _ in selector.select(min(remaining, 1)):
                    client = results[key.data]
                    offset = client["matched_bytes"]
                    try:
                        data = os.read(key.fd, 16384)
                    except BlockingIOError:
                        continue
                    if not data or offset + len(data) > limit or not expected.startswith(data, offset):
                        unexpected_output(processes[key.data][0], key.data + 1, offset)
                    client["matched_bytes"] += len(data)
                    if client["matched_bytes"] == len(expected):
                        client["elapsed_seconds"] = time.monotonic() - started[key.data]
                for i, (child, _) in enumerate(processes):
                    if child.poll() is not None:
                        raise ValueError(f"Early exit in pane {i + 1}")

        drain(len(READY), 12)
        drain(len(READY), SETTLE + seconds, hold=True)
        for _, master in processes:
            started.append(time.monotonic())
            if os.write(master, f"r{duration:03d}".encode()) != 4:
                raise ValueError("Short start write")
        drain(len(expected), duration + 12)
        drain(len(expected), 0.25, hold=True)
        for client, (_, master) in zip(results, processes):
            if not duration - 0.5 <= client["elapsed_seconds"] <= duration + 3:
                raise ValueError(f"Unexpected duration in pane {client['pane']}")
            if os.write(master, b"!") != 1:
                raise ValueError("Short stop write")
        check_stopped(processes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="locally built background probe bundle")
    parser.add_argument("--panes", type=int, choices=(1, 8, 32), default=8)
    parser.add_argument("--seconds", type=int, default=100)
    args = parser.parse_args()
    if not 3 <= args.seconds <= 100:
        parser.error("Specify 3–100 seconds per phase, excluding setup, warmup and tail")
    program = args.app.resolve(strict=True) / "Contents/MacOS/WorkspaceProducer"
    if not program.is_file() or program.stat().st_size > 16 * 1024 * 1024:
        parser.error("Expected a local probe with a bounded producer executable")
    digest = hashlib.sha256(program.read_bytes()).hexdigest()
    report = dict(schema=1, scope="plain-pty-control", producer_sha256=digest,
                  seconds=args.seconds, panes=args.panes, clients=[], result="failed")
    try:
        verify(program, args.panes, args.seconds, report)
        report["result"] = "pass"
    except ValueError as error:
        report["failure"] = str(error)
    except (OSError, subprocess.SubprocessError) as error:
        report["failure"] = type(error).__name__
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(report["result"] != "pass")


if __name__ == "__main__":
    raise SystemExit(main())
