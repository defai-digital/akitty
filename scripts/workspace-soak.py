#!/usr/bin/env python3
"""Stress a private workspace daemon with real PTYs and asynchronous output hints."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import platform
import socket
import struct
import subprocess
import tempfile
import threading
import time


BUCKETS_MS = (1, 2, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 15000)


def read_bytes(sock, count):
    data = bytearray()
    while len(data) < count:
        piece = sock.recv(count - len(data))
        if not piece:
            raise EOFError("workspace connection closed")
        data.extend(piece)
    return data


def rpc(sock, op, **fields):
    request = json.dumps(dict(version=1, op=op, **fields)).encode()
    sock.sendall(struct.pack(">I", len(request)) + request)
    size, = struct.unpack(">I", read_bytes(sock, 4))
    if not 0 < size <= 8 * 1024 * 1024:
        raise RuntimeError("invalid workspace response length")
    result = json.loads(read_bytes(sock, size))
    if result.get("version") != 1 or result.get("ok") is not True:
        raise RuntimeError(f'{op} failed: {result.get("error", "invalid envelope")}')
    return result["data"]


def connect(path):
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(15)
    try:
        sock.connect(str(path))
    except BaseException:
        sock.close()
        raise
    return sock


def wait_for(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise TimeoutError("workspace state did not settle")
        time.sleep(0.02)


def watch(path, data, name, pane, stack):
    offer = rpc(data, "prepare_pane_updates", pane=pane) if pane else rpc(data, "prepare_updates")
    watcher = stack.enter_context(connect(path))
    rpc(watcher, "subscribe_updates", name=name, key=offer["key"])
    return watcher


def call(sock, pane, op, **fields):
    request = dict(op=op, id=0, **fields)
    if pane:
        return rpc(sock, "pane_call", pane=pane, request=request)
    return rpc(sock, "call", request=request)


def open_workspace(data, name, fixture, count):
    if count == 1:
        rpc(data, "create", name=name, shell=str(fixture), scrollback=100)
        return [None], None
    layout = rpc(data, "create_layout", name=name, shell=str(fixture), scrollback=100)["layout"]
    panes = [layout["selected"]]
    for index in range(1, count):
        added = rpc(data, "add_pane", relative_to=panes[-1], placement="tab" if index % 2 == 0 else "split")
        panes.append(added["pane"])
        layout = added["layout"]
    if len(set(panes)) != count or panes != [pane for tab in layout["tabs"] for pane in tab["panes"]]:
        raise RuntimeError("workspace pane identities did not match the layout")
    return panes, layout


def collect_sample(data, watcher, pane, sent, marker, pids, samples):
    while time.monotonic() - sent < 15:
        if not rpc(watcher, "wait_update")["changed"]:
            continue
        snapshot = call(data, pane, "snapshot", compact=True)
        lines = [line.strip() for line in snapshot["lines"]]
        observed = next((int(line[4:]) for line in lines if line.startswith("pid=") and line[4:].isdigit()), None)
        if "output=" + marker in lines and observed is not None:
            break
    else:
        raise TimeoutError("no snapshot with the expected PID and output after its notification")
    if pids.setdefault(pane, observed) != observed or len(set(pids.values())) != len(pids):
        raise RuntimeError("workspace shell PID changed or duplicated")
    elapsed = (time.monotonic() - sent) * 1000
    bucket = next((bound for bound in BUCKETS_MS if elapsed <= bound), "over")
    samples[str(bucket)] += 1


def one_workspace(path, fixture, name, args, stop):
    samples = Counter()
    rounds = attachments = 0
    pids = {}
    started = time.monotonic()
    with ExitStack() as stack:
        data = stack.enter_context(connect(path))
        panes, layout = open_workspace(data, name, fixture, args.panes)
        failure = None
        try:
            watchers = {pane: watch(path, data, name, pane, stack) for pane in panes}
            while not stop.is_set() and time.monotonic() - started < args.seconds:
                # Send to all shells before waiting for any one response.
                pending = {}
                for pane in panes:
                    marker = f"{name}-{pane}-{rounds:06d}"
                    pending[pane] = (time.monotonic(), marker)
                    call(data, pane, "input", text=marker + "\r")
                for pane, (sent, marker) in pending.items():
                    collect_sample(data, watchers[pane], pane, sent, marker, pids, samples)
                rounds += 1
                if rounds % args.reattach_every == 0:
                    data.close()
                    for watcher in watchers.values():
                        watcher.settimeout(5)
                        if watcher.recv(1):
                            raise RuntimeError("revoked notification connection produced an unsolicited frame")
                    stack.close()
                    with connect(path) as listing:
                        wait_for(lambda: any(
                            item["name"] == name and not item["attached"] for item in rpc(listing, "list")
                        ))
                    data = stack.enter_context(connect(path))
                    if layout is None:
                        rpc(data, "attach", name=name)
                    elif rpc(data, "attach_layout", name=name)["layout"] != layout:
                        raise RuntimeError("workspace layout changed on reattachment")
                    watchers = {pane: watch(path, data, name, pane, stack) for pane in panes}
                    attachments += 1
                stop.wait(args.interval)
        except BaseException as error:
            failure = error
            stop.set()
            raise
        finally:
            if data.fileno() >= 0:
                try:
                    rpc(data, "end")
                except Exception as error:
                    if failure is None:
                        raise
                    failure.add_note(f"Workspace cleanup also failed: {error}")
    if rounds == 0:
        raise RuntimeError("No output samples were collected for this workspace")
    return sum(samples.values()), attachments, samples


def resources(pid):
    """Sample only the test daemon, with no process command lines in the report."""
    rss = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True)
    proc = Path(f"/proc/{pid}")
    if proc.is_dir():
        return {
            "rss_kib": int(rss),
            "descriptors": len(list((proc / "fd").iterdir())),
            "threads": len(list((proc / "task").iterdir())),
        }
    threads = subprocess.check_output(["ps", "-M", "-p", str(pid)], text=True)
    descriptors = subprocess.check_output(["lsof", "-a", "-p", str(pid), "-Ff"], text=True)
    return {
        "rss_kib": int(rss),
        "descriptors": sum(line.startswith("f") and line[1:].isdigit() for line in descriptors.splitlines()),
        "threads": len(threads.strip().splitlines()) - 1,
    }


def daemon_children(pid):
    pairs = subprocess.check_output(["ps", "-ax", "-o", "pid=,ppid="], text=True)
    return sum(int(parent) == pid for _, parent in (line.split() for line in pairs.splitlines() if line.strip()))


def run_cycle(args, daemon, path, fixture, peak, series, started, next_sample):
    stop = threading.Event()
    with ThreadPoolExecutor(max_workers=args.workspaces) as pool:
        jobs = [pool.submit(one_workspace, path, fixture, f"soak-{n}", args, stop)
                for n in range(args.workspaces)]
        try:
            while not all(job.done() for job in jobs):
                if any(job.done() and job.exception() is not None for job in jobs):
                    break
                now = time.monotonic()
                if now >= next_sample:
                    current = resources(daemon.pid)
                    for key in peak:
                        peak[key] = max(peak[key], current[key])
                    seconds = round(now - started, 2)
                    # Track the shape of RSS over time without writing
                    # every poll or running lsof at the input cadence.
                    if seconds >= series[-1]["seconds"] + 30:
                        series.append({"seconds": seconds, **current})
                    next_sample = now + 5
                if stop.wait(0.25):
                    break
        finally:
            stop.set()
    return jobs, next_sample


def settled_resources(daemon, path, baseline):
    with connect(path) as client:
        if rpc(client, "list"):
            raise RuntimeError("test workspaces remained after shutdown")

    # Compare every cycle with the same fresh daemon, including the final
    # listing connection. A slowly growing descriptor count must fail.
    deadline = time.monotonic() + 10
    while True:
        after = resources(daemon.pid)
        if (daemon_children(daemon.pid) == 0
                and after["descriptors"] <= baseline["descriptors"]
                and after["threads"] <= baseline["threads"] + 1):
            return after
        if time.monotonic() >= deadline:
            raise TimeoutError(f"daemon resources did not settle: baseline {baseline}, observed {after}")
        time.sleep(0.02)


def run(args, work):
    fixture = work / "shell"
    fixture.write_text(r'''#!/bin/sh
stty -echo
trap 'exit 0' HUP TERM
while IFS= read -r marker; do
    printf '\033[2J\033[Hpid=%d\noutput=%s\n' "$$" "$marker"
done
''')
    fixture.chmod(0o700)
    directory = work / "runtime"
    path = directory / "session.sock"
    with (work / "daemon.log").open("w+") as log:
        daemon = subprocess.Popen([args.helper, "serve"], stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=log, env={**os.environ, "HOME": str(work),
                                                               "AKITTY_WORKSPACE_DIR": str(directory)})
        try:
            wait_for(lambda: path.exists() or daemon.poll() is not None)
            if daemon.poll() is not None:
                log.seek(0)
                raise RuntimeError(log.read())
            baseline = resources(daemon.pid)
            peak = dict(baseline)
            started = time.monotonic()
            series = [{"seconds": 0, **baseline}]
            next_sample = started
            totals = Counter()
            samples = reattachments = 0
            cycles = []
            for cycle in range(1, args.cycles + 1):
                jobs, next_sample = run_cycle(args, daemon, path, fixture, peak, series, started, next_sample)
                for job in jobs:
                    count, moved, timings = job.result()
                    samples += count
                    reattachments += moved
                    totals.update(timings)
                after = settled_resources(daemon, path, baseline)
                if args.cycles > 1:
                    cycles.append({"cycle": cycle, "seconds": round(time.monotonic() - started, 2), **after})
            return {
                "elapsed_seconds": round(time.monotonic() - started, 3),
                "workspaces": args.workspaces,
                "panes_per_workspace": args.panes,
                "verified_output_samples": samples,
                "verified_reattachments": reattachments,
                "input_to_snapshot_histogram_upper_ms": dict(totals),
                "daemon_baseline": baseline,
                "daemon_peak": peak,
                "daemon_after": after,
                **({"cycle_samples": cycles} if cycles else {}),
                "daemon_samples": series,
                "result": "pass",
            }
        finally:
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, default=Path("target/release/akitty-workspace"))
    parser.add_argument("--workspaces", type=int, default=8)
    parser.add_argument("--panes", type=int, default=1)
    parser.add_argument("--seconds", type=int, default=30, help="seconds of output per cycle")
    parser.add_argument("--cycles", type=int, default=1, help="open and close all PTYs on the same daemon")
    parser.add_argument("--interval", type=float, default=1)
    parser.add_argument("--reattach-every", type=int, default=10)
    args = parser.parse_args()
    if not (1 <= args.workspaces <= 32 and 1 <= args.panes <= 8 and args.workspaces * args.panes <= 32
            and 1 <= args.cycles <= 100 and 1 <= args.seconds and args.seconds * args.cycles <= 72 * 3600
            and 0.25 <= args.interval <= 30 and 1 <= args.reattach_every <= 1000):
        parser.error("workspaces 1–32, panes 1–8 (maximum 32 PTYs), cycles 1–100, seconds per cycle ≥1 "
                     "(maximum 72 hours total), interval 0.25–30, reattach-every 1–1000")
    args.helper = args.helper.resolve(strict=True)
    binary = hashlib.sha256(args.helper.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="ak-soak-", dir="/tmp") as work:
        result = run(args, Path(work))
    result.update(schema=1, helper_sha256=binary, platform=platform.system(),
                  os_release=platform.release(), architecture=platform.machine(),
                  requested_seconds=args.seconds * args.cycles, interval_seconds=args.interval,
                  reattach_every=args.reattach_every)
    if args.cycles > 1:
        result.update(cycles=args.cycles, seconds_per_cycle=args.seconds)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
