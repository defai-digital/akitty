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
import shlex
import socket
import struct
import subprocess
import sys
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


def open_workspace(data, name, fixture, count, *, scrollback=100):
    if count == 1:
        rpc(data, "create", name=name, shell=str(fixture), scrollback=scrollback)
        return [None], None
    layout = rpc(data, "create_layout", name=name, shell=str(fixture), scrollback=scrollback)["layout"]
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
        raise RuntimeError("workspace process PID changed or duplicated")
    elapsed = (time.monotonic() - sent) * 1000
    bucket = next((bound for bound in BUCKETS_MS if elapsed <= bound), "over")
    samples[str(bucket)] += 1


def agent_pids(data, panes, stop, state):
    # Loading several CLIs can exceed the notification connection's 20-second
    # idle limit. Finish initialization before subscribing or timing prompts.
    pids = {}
    prefix = state + "="
    deadline = time.monotonic() + (90 if state == "ready" else 150)
    while time.monotonic() < deadline and not stop.is_set():
        for pane in panes:
            if pane in pids:
                continue
            screen = call(data, pane, "snapshot", compact=True)
            for line in screen["lines"]:
                value = line.strip()
                if value.startswith(prefix) and value[len(prefix):].isdigit():
                    pids[pane] = int(value[len(prefix):])
                    break
                if value == "agent-failed":
                    raise RuntimeError(f"Muse Code agent failed before reaching {state}")
        if len(pids) == len(panes):
            return pids
        stop.wait(0.2)
    raise TimeoutError(f"not all Muse Code agents reached {state}")


def agent_rss(pids):
    group = ",".join(str(pid) for pid in sorted(pids))
    try:
        lines = subprocess.check_output(["ps", "-p", group, "-o", "pid=,rss="], text=True, timeout=3)
    except subprocess.CalledProcessError as error:
        raise RuntimeError("could not sample the running agent processes") from error
    memory = {int(pid): int(kib) for pid, kib in (line.split() for line in lines.splitlines())}
    if set(memory) != pids or any(kib <= 0 for kib in memory.values()):
        raise RuntimeError("agent process disappeared before shutdown")
    return sum(memory.values())


def one_workspace(path, fixture, name, args, stop, ready):
    samples = Counter()
    rounds = attachments = 0
    pids = {}
    started = time.monotonic()
    startup = 0
    memory = []
    window = None
    previous_send = None
    max_gap = 0
    measure_batches = getattr(args, "record_cadence", False)
    ready_ms = last_send_ms = longest_batch = longest_reattach = 0
    with ExitStack() as stack:
        data = stack.enter_context(connect(path))
        panes, layout = open_workspace(data, name, fixture, args.panes)
        if layout is not None:
            workspace_id = next(item["workspace_id"] for item in rpc(data, "list") if item["name"] == name)
        failure = None
        try:
            if args.muse_echo:
                pids = agent_pids(data, panes, stop, "ready")
                startup = round(time.monotonic() - started, 3)
                ready.wait()
                started = time.monotonic()
            watchers = {pane: watch(path, data, name, pane, stack) for pane in panes}
            while not stop.is_set():
                if not args.verify_overlap:
                    elapsed = time.monotonic() - started
                    if elapsed >= args.seconds:
                        break
                    if measure_batches:
                        last_send_ms = int(elapsed * 1000)
                        if not rounds:
                            ready_ms = last_send_ms
                sent_at = time.monotonic_ns()
                if previous_send is not None:
                    max_gap = max(max_gap, sent_at - previous_send)
                previous_send = sent_at
                # Send to all shells before waiting for any one response.
                pending = {}
                for pane in panes:
                    marker = f"{name}-{pane}-{rounds:06d}"
                    pending[pane] = (time.monotonic(), marker)
                    call(data, pane, "input", text=marker + "\r")
                for pane, (sent, marker) in pending.items():
                    collect_sample(data, watchers[pane], pane, sent, marker, pids, samples)
                if measure_batches:
                    longest_batch = max(longest_batch, time.monotonic_ns() - sent_at)
                rounds += 1
                initial = args.verify_overlap and rounds == 1
                if args.verify_overlap:
                    if initial:
                        first_complete = time.monotonic_ns()
                    elif rounds == 2:
                        first_live_send = sent_at
                        if first_live_send - released >= args.seconds * 1_000_000_000:
                            raise TimeoutError("no marker sent within the workspace overlap window")
                    elif sent_at - released >= args.seconds * 1_000_000_000:
                        # This batch *started* after the deadline and all
                        # replies matched. Do not count a final untested attach.
                        window = dict(first_complete_ns=first_complete, released_ns=released,
                                      first_live_send_ns=first_live_send,
                                      final_send_ns=sent_at, max_send_gap_ns=max_gap,
                                      rounds=rounds, reattachments=attachments)
                        break
                if args.muse_echo:
                    elapsed = round(time.monotonic() - started, 2)
                    if not memory or elapsed >= memory[-1]["seconds"] + 300:
                        memory.append({"seconds": elapsed, "rss_kib": agent_rss(set(pids.values()))})
                if (rounds - int(args.verify_overlap)) % args.reattach_every == 0:
                    if measure_batches:
                        detach_at = time.monotonic_ns()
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
                    if initial:
                        # A slow peer can exceed the watcher idle timeout.
                        # Wait with every PID verified and no sockets open.
                        ready.wait()
                        released = time.monotonic_ns()
                    data = stack.enter_context(connect(path))
                    if layout is None:
                        rpc(data, "attach", name=name)
                    else:
                        restored = rpc(data, "attach_listed", name=name, workspace_id=workspace_id)
                        if restored["workspace_id"] != workspace_id or restored["layout"] != layout:
                            raise RuntimeError("workspace identity or layout changed on reattachment")
                    watchers = {pane: watch(path, data, name, pane, stack) for pane in panes}
                    attachments += 1
                    if measure_batches:
                        longest_reattach = max(longest_reattach, time.monotonic_ns() - detach_at)
                if not initial:
                    stop.wait(args.interval)
            if args.muse_echo and not stop.is_set():
                # Require the agent to close its ACP stream and exit successfully.
                # Shutdown messages are not prompt samples.
                memory.append({"seconds": round(time.monotonic() - started, 2),
                               "rss_kib": agent_rss(set(pids.values()))})
                for watcher in watchers.values():
                    watcher.close()
                for pane in panes:
                    call(data, pane, "input", text="end\r")
                if agent_pids(data, panes, stop, "stopped") != pids:
                    raise RuntimeError("a different agent exited")
        except BaseException as error:
            failure = error
            stop.set()
            if ready is not None:
                ready.abort()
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
    # A timed worker can finish early by a batch without losing any sent output.
    # Retain only durations and counts, never terminal data or host timestamps.
    cadence = None
    if measure_batches:
        cadence = dict(batches=rounds, reattachments=attachments, ready_ms=ready_ms, last_send_ms=last_send_ms,
                       max_batch_ms=longest_batch // 1_000_000, max_reattach_ms=longest_reattach // 1_000_000,
                       max_gap_ms=max_gap // 1_000_000)
    return sum(samples.values()), attachments, samples, set(pids.values()), startup, memory, window, cadence


def overlap_report(windows, count, seconds):
    if len(windows) != count or not all(windows):
        raise RuntimeError("incomplete workspace overlap evidence")
    first = max(row["first_complete_ns"] for row in windows)
    last = min(row["final_send_ns"] for row in windows)
    required = seconds * 1_000_000_000
    if last - first < required or any(
        not first <= row["released_ns"] <= row["first_live_send_ns"] < row["released_ns"] + required
        or row["final_send_ns"] - row["released_ns"] < required
        for row in windows
    ):
        raise RuntimeError("short workspace overlap or early release")
    # Strip the host uptime. Preserve each endpoint to let readers recompute the intersection.
    base = min(row["first_complete_ns"] for row in windows)
    timestamps = ("first_complete_ns", "released_ns", "first_live_send_ns", "final_send_ns")
    relative = [dict(row, **{key: row[key] - base for key in timestamps})
                for row in windows]
    return {"verified_overlap_ns": last - first, "workspace_windows": relative}


def resources(pid):
    """Sample only the test daemon, with no process command lines in the report."""
    rss = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True, timeout=10)
    proc = Path(f"/proc/{pid}")
    if proc.is_dir():
        return {
            "rss_kib": int(rss),
            "descriptors": len(list((proc / "fd").iterdir())),
            "threads": len(list((proc / "task").iterdir())),
        }
    threads = subprocess.check_output(["ps", "-M", "-p", str(pid)], text=True, timeout=10)
    descriptors = subprocess.check_output(["lsof", "-a", "-p", str(pid), "-Ff"], text=True, timeout=10)
    return {
        "rss_kib": int(rss),
        "descriptors": sum(line.startswith("f") and line[1:].isdigit() for line in descriptors.splitlines()),
        "threads": len(threads.strip().splitlines()) - 1,
    }


def daemon_children(pid):
    pairs = subprocess.check_output(["ps", "-ax", "-o", "pid=,ppid="], text=True, timeout=10)
    return sum(int(parent) == pid for _, parent in (line.split() for line in pairs.splitlines() if line.strip()))


def daemon_resources(daemon):
    return resources(daemon.pid)


def run_cycle(args, daemon, path, fixture, peak, series, started, next_sample, read_resources):
    stop = threading.Event()
    ready = threading.Barrier(args.workspaces, timeout=45) if args.muse_echo or args.verify_overlap else None
    next_progress = started + 1800
    with ThreadPoolExecutor(max_workers=args.workspaces) as pool:
        jobs = [pool.submit(one_workspace, path, fixture, f"soak-{n}", args, stop, ready)
                for n in range(args.workspaces)]
        try:
            while not all(job.done() for job in jobs):
                if any(job.done() and job.exception() is not None for job in jobs):
                    break
                now = time.monotonic()
                if now >= next_sample:
                    current = read_resources(daemon)
                    for key in peak:
                        peak[key] = max(peak[key], current[key])
                    seconds = round(now - started, 2)
                    # Track the shape of RSS over time without writing
                    # every poll or running lsof at the input cadence.
                    if seconds >= series[-1]["seconds"] + 30:
                        series.append({"seconds": seconds, **current})
                    if args.verify_overlap and now >= next_progress:
                        print(f"Elapsed {seconds:.0f}s including setup, daemon RSS {current['rss_kib']} KiB",
                              file=sys.stderr, flush=True)
                        next_progress = now + 1800
                    next_sample = now + 5
                if stop.wait(0.25):
                    break
        finally:
            stop.set()
            if ready is not None and any(not job.done() for job in jobs):
                ready.abort()
    return jobs, next_sample


def settled_resources(daemon, path, baseline, read_resources=daemon_resources):
    with connect(path) as client:
        if rpc(client, "list"):
            raise RuntimeError("test workspaces remained after shutdown")

    # Compare every cycle with the same fresh daemon, including the final
    # listing connection. A slowly growing descriptor count must fail.
    deadline = time.monotonic() + 10
    while True:
        after = read_resources(daemon)
        if (daemon_children(daemon.pid) == 0
                and after["descriptors"] <= baseline["descriptors"]
                and after["threads"] <= baseline["threads"] + 1):
            return after
        if time.monotonic() >= deadline:
            raise TimeoutError(f"daemon resources did not settle: baseline {baseline}, observed {after}")
        time.sleep(0.02)


def write_muse_fixture(fixture, cli):
    work = fixture.parent
    agent = cli.resolve(strict=True)
    version = subprocess.check_output([agent, "--version"], env={"HOME": str(work), "PATH": "/usr/bin:/bin"},
                                      cwd=work, timeout=10, text=True).strip()
    if not version.startswith("Muse Code ") or len(version) > 128:
        raise RuntimeError("expected the Muse Code CLI")
    script = Path(__file__).resolve().with_name("workspace-muse-echo.py")
    command = shlex.join([sys.executable, "-I", str(script), str(agent)])
    fixture.write_text(f"#!/bin/sh\nstty -echo\nexec {command}\n")
    return version


def run(args, work, *, read_resources=daemon_resources, observe_shutdown=None, daemon_env=None):
    fixture = work / "shell"
    evidence = {}
    if args.muse_echo:
        version = write_muse_fixture(fixture, args.muse_echo)
        evidence = {"agent": version, "provider": "echo", "protocol": "ACP 1",
                    "verified_agent_exits": 0, "max_workspace_startup_seconds": 0, "agent_groups": []}
    else:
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
        env = os.environ if daemon_env is None else daemon_env
        daemon = subprocess.Popen([args.helper, "serve"], stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                  env=dict(env, HOME=str(work), AKITTY_WORKSPACE_DIR=str(directory)))
        try:
            wait_for(lambda: path.exists() or daemon.poll() is not None)
            if daemon.poll() is not None:
                log.seek(0)
                raise RuntimeError(f"workspace daemon exited during startup ({daemon.returncode}): {log.read(4096)}")
            baseline = read_resources(daemon)
            peak = dict(baseline)
            started = time.monotonic()
            series = [{"seconds": 0, **baseline}]
            next_sample = started
            totals = Counter()
            samples = reattachments = 0
            cycles = []
            for cycle in range(1, args.cycles + 1):
                jobs, next_sample = run_cycle(args, daemon, path, fixture, peak, series, started,
                                              next_sample, read_resources)
                distinct = set()
                windows, workers = [], []
                for index, job in enumerate(jobs):
                    count, moved, timings, pids, startup, memory, window, cadence = job.result()
                    if cadence is not None:
                        workers.append(dict(workspace=index, **cadence))
                    distinct.update(pids)
                    if args.verify_overlap:
                        windows.append(window)
                    if args.muse_echo:
                        evidence["max_workspace_startup_seconds"] = max(
                            evidence["max_workspace_startup_seconds"], startup)
                        evidence["agent_groups"].append({"cycle": cycle, "workspace": index,
                                                         "rss_samples": memory})
                    samples += count
                    reattachments += moved
                    totals.update(timings)
                if len(distinct) != args.workspaces * args.panes:
                    raise RuntimeError("expected one distinct process per pane")
                if args.verify_overlap:
                    evidence.update(overlap_report(windows, args.workspaces, args.seconds))
                if args.muse_echo:
                    evidence["verified_agent_exits"] += len(distinct)
                after = settled_resources(daemon, path, baseline, read_resources)
                if args.cycles > 1:
                    cycles.append({"cycle": cycle, "seconds": round(time.monotonic() - started, 2), **after})
                    if workers:
                        cycles[-1]["workers"] = workers
                    if observe_shutdown is not None:
                        observe_shutdown(daemon, cycles[-1])
            return {
                **evidence,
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
    parser.add_argument("--verify-overlap", action="store_true",
                        help="verify a full common interval between first and last shell replies in a single cycle")
    parser.add_argument("--muse-echo", type=Path, metavar="CLI",
                        help="run an installed Muse Code CLI with the local echo provider per pane")
    args = parser.parse_args()
    if args.verify_overlap and (args.muse_echo or args.cycles != 1):
        parser.error("verify-overlap requires a single cycle of shell fixtures")
    if not (1 <= args.workspaces <= 32 and 1 <= args.panes <= 8 and args.workspaces * args.panes <= 32
            and 1 <= args.cycles <= 100 and 1 <= args.seconds and args.seconds * args.cycles <= 72 * 3600
            and 0.25 <= args.interval <= 15 and 1 <= args.reattach_every <= 1000):
        parser.error("workspaces 1–32, panes 1–8 (maximum 32 PTYs), cycles 1–100, seconds per cycle ≥1 "
                     "(maximum 72 hours total), interval 0.25–15, reattach-every 1–1000")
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
