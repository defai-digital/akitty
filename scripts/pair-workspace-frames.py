#!/usr/bin/env python3
"""Compare daemon CPU for the same eight compact screens at a fixed cadence on macOS."""
import argparse
from contextlib import ExitStack
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import runpy
import select
from statistics import median
import struct
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
soak = runpy.run_path(str(ROOT / "scripts/workspace-soak.py"))
connect, rpc, call, wait_for = (soak[k] for k in ("connect", "rpc", "call", "wait_for"))
PANES, RATE, WARMUP = 8, 29, 20
PERIOD = 1_000_000_000 // RATE
ROLES = ["before", "after", "poll", "repeat"]
COUNTERS = ["rss_bytes", "footprint_bytes", "descriptors", "threads", "user_ns", "kernel_ns"]
COLUMNS = ["waits_sent_ns", "trigger_ns", "collect_ns", "end_ns", "snapshot_bytes"]


def order(index):
    first = index // 2 % len(ROLES)
    roles = ROLES[first:] + ROLES[:first]
    return roles[::-1] if index % 2 else roles


def stamp():
    return datetime.now(tz=timezone.utc).isoformat(timespec="milliseconds")


def sleep_until(deadline):
    # A single long sleep can be coalesced past the trigger window. Keep
    # the final sleep short without burning a CPU in the test driver.
    while (remaining := deadline - time.monotonic_ns()) > 0:
        time.sleep((remaining if remaining <= 2_000_000 else remaining * .75) / 1e9)


def send(sock, **fields):
    frame = json.dumps(dict(version=1, **fields), separators=(",", ":")).encode()
    sock.sendall(struct.pack(">I", len(frame)))
    sock.sendall(frame)


def receive(sock):
    read = soak["read_bytes"]
    length, = struct.unpack(">I", read(sock, 4))
    if not 0 < length <= 8 * 1024 * 1024:
        raise ValueError("Invalid workspace frame length")
    head, _, block = read(sock, length).partition(b"\0")
    result = json.loads(head)
    if result.get("version") != 1 or result.get("ok") is not True:
        raise ValueError(result.get("error", "Invalid workspace reply"))
    return result["data"], block, length


def counters(reader, daemon):
    raw = subprocess.check_output([reader, str(daemon.pid), "--cpu"], timeout=5)
    values = list(map(int, raw.split()))
    if len(values) != 7 or daemon.poll() is not None:
        raise RuntimeError("Missing daemon resource counters")
    return values


def batches(tick, origin, count, events, early, progress, *, warmup=False):
    samples = []
    progress.update(phase="warmup" if warmup else "measured", samples=samples)
    for step in range(count):
        try:
            sample = tick(origin, step, step if warmup else WARMUP + step)
            samples.append(sample)
            check_timing(sample, step, events, early)
        except Exception as error:
            # The outer driver still has the samples if cleanup raises a second error.
            progress.update(batch=step + 1, batch_error=type(error).__name__)
            raise
    return samples


def collect(stack, root, producer, reader, daemon, events, count, early, progress):
    path = root / "daemon/session.sock"
    wait_for(lambda: path.exists() or daemon.poll() is not None)
    data, watchers, triggers = [], [], []
    for i in range(PANES):
        channel = stack.enter_context(connect(path))
        data.append(channel)
        name = f"log-{i}"
        folder = root / name
        folder.mkdir()
        fifo = folder / "ticks"
        os.mkfifo(fifo, 0o600)
        fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
        stack.callback(os.close, fd)
        triggers.append(fd)
        rpc(channel, "create", name=name, shell=str(producer), scrollback=512, cwd=str(folder))
        call(channel, None, "resize", cols=35, rows=7)
        wait_for(lambda: call(channel, None, "snapshot", compact=True)["lines"][0].startswith("WS_READY"))
        if events:
            watchers.append(soak["watch"](path, channel, name, None, stack))
    for i, channel in enumerate(data):
        call(channel, None, "input", text=f"t{i}")
    for channel in data:
        wait_for(lambda: call(channel, None, "snapshot", compact=True)["lines"][0].startswith("WS_ARMED"))
    # Consume setup hints before the first wait. Otherwise every early
    # wait can return immediately on the previous batch's notification.
    for watcher in watchers:
        if not rpc(watcher, "wait_update")["changed"]:
            raise RuntimeError("Missing setup notification")

    revisions = [0] * PANES
    hashes = [sha256() for _ in data]

    def subscribe(origin):
        for watcher in watchers:
            send(watcher, op="wait_update")
        return time.monotonic_ns() - origin if watchers else 0

    def tick(origin, step, index):
        # Send all wait requests before the burst or after giving it half
        # a period to settle. The schedule is independent of the last reply.
        deadline = origin + (step + 1) * PERIOD
        queued = subscribe(origin) if early else 0
        sleep_until(deadline - PERIOD // 2)
        if early and watchers and select.select(watchers, [], [], 0)[0]:
            raise RuntimeError(f"Notification before trigger at batch {index + 1}")
        trigger = time.monotonic_ns() - origin
        for fd in triggers:
            if os.write(fd, b".") != 1:
                raise RuntimeError("Missing producer trigger")
        sleep_until(deadline)
        started = time.monotonic_ns() - origin
        if not early:
            queued = subscribe(origin)
        for watcher in watchers:
            hint, block, _ = receive(watcher)
            if not hint["changed"] or block:
                raise RuntimeError("Missing workspace notification")
        for channel, last in zip(data, revisions):
            send(channel, op="call", request=dict(op="snapshot", id=0, compact=True, cells="binary",
                                                  allow_shift=True, since=last))
        total = 0
        end = (index + 1) * 16
        for i, channel in enumerate(data):
            screen, block, length = receive(channel)
            expected = [f"B{i}{n:08d} 0123456789 ABCDEF build".ljust(35) for n in range(end - 6, end)]
            # After the full first frame, only the blank cursor row is unchanged.
            partial = screen.get("partial") is True
            if (not screen["changed"] or screen["revision"] <= revisions[i] or screen["error"] or screen["exited"]
                    or screen["cells"] or not block
                    or screen["cells_binary"] != dict(version=1, count=6 * 31, bytes=len(block))
                    or (screen["cols"], screen["rows"]) != (35, 7)
                    or "shift" in screen or partial and (not index or screen["dirty"] != list(range(6)))
                    or screen["lines"] != (expected if partial else expected + [" " * 35])):
                raise RuntimeError(f"Unexpected frame in pane {i + 1} at batch {index + 1}")
            hashes[i].update(json.dumps([screen["lines"], 35, 7]).encode())
            hashes[i].update(block)
            revisions[i] = screen["revision"]
            total += length
        return [queued, trigger, started, time.monotonic_ns() - origin, total]

    batches(tick, time.monotonic_ns(), WARMUP, events, early, progress, warmup=True)
    start = stamp()
    before = counters(reader, daemon)
    origin = time.monotonic_ns()
    samples = batches(tick, origin, count, events, early, progress)
    elapsed = time.monotonic_ns() - origin
    after = counters(reader, daemon)
    progress["phase"] = "cleanup"
    for channel in data:
        rpc(channel, "end")
    with connect(path) as listing:
        if rpc(listing, "list"):
            raise RuntimeError("Test workspaces remained attached")
    return dict(start=start, end=stamp(), daemon_start=[before[0], after[0]],
                before=before[1:], after=after[1:], elapsed_ns=elapsed,
                hashes=[h.hexdigest() for h in hashes], samples=samples)


def check_timing(sample, index, events, early):
    queued, trigger, started, end, size = sample
    base = index * PERIOD
    if (any(type(value) is not int for value in sample)
            or not base + PERIOD // 2 <= trigger <= base + PERIOD * 3 // 4
            or not base + PERIOD <= started < end <= base + PERIOD * 3 // 2
            or not PANES * 6 * 31 * 17 < size <= PANES * 8 * 1024 * 1024
            or not events and queued != 0
            or events and early and not base < queued < trigger
            or events and not early and not started <= queued < end):
        raise ValueError(f"Invalid frame or missed cadence at batch {index + 1} (base {base}, sample {sample})")


def check_trial(row, index, hashes, count, early):
    """Check a finished trial, including one from a round that later stopped."""
    pair, position = divmod(index, len(ROLES))
    role = order(pair)[position]
    if (row["role"] != role or row["pair"] != pair + 1 or len(row["samples"]) != count
            or row["hashes"] != hashes):
        raise ValueError("Wrong trial order, sample count or screen content")
    end = 0
    for j, sample in enumerate(row["samples"]):
        check_timing(sample, j, role != "poll", early)
        if role != "poll" and early and sample[0] < end:
            raise ValueError("Overlapping waits")
        end = sample[3]
    if type(row["elapsed_ns"]) is not int or not end <= row["elapsed_ns"] < (count + 1) * PERIOD:
        raise ValueError("Invalid measured duration")
    start, finish = row["daemon_start"]
    if type(start) is not int or start <= 0 or finish != start:
        raise ValueError("Daemon identity changed")
    a, b = row["before"], row["after"]
    if (len(a) != len(COUNTERS) or len(b) != len(COUNTERS)
            or any(type(n) is not int or n < 0 for n in a + b)
            or min(a[:4] + b[:4]) <= 0 or a[2:4] != b[2:4] or a[4] > b[4] or a[5] > b[5]):
        raise ValueError("Invalid daemon counters")
    cpu = sum(b[4:]) - sum(a[4:])
    if not cpu:
        raise ValueError("Missing CPU time")
    return role, cpu


def check_workload(report):
    rounds, seconds, early = report["rounds"], report["seconds"], report["early"]
    if (report["schema"] != 1 or report["panes"] != PANES or report["rate"] != RATE
            or report["warmup"] != WARMUP or report["columns"] != COLUMNS or report["counters"] != COUNTERS
            or type(rounds) is not int or not 1 <= rounds <= 24 or type(seconds) is not int or not 1 <= seconds <= 20
            or type(early) is not bool):
        raise ValueError("Unexpected workload")
    helpers = report["helpers"]
    if (set(helpers) != set(ROLES) or helpers["before"] != helpers["repeat"] or len(set(helpers.values())) != 3
            or not all(re.fullmatch("[0-9a-f]{64}", digest) for digest in helpers.values())):
        raise ValueError("Invalid helper identity or repeat control")
    if not report["trials"]:
        return None
    hashes = report["trials"][0]["hashes"]
    if (len(hashes) != PANES or len(set(hashes)) != PANES
            or not all(re.fullmatch("[0-9a-f]{64}", digest) for digest in hashes)):
        raise ValueError("Missing or repeated screen hash")
    return hashes


def analyze(report):
    """Validate an entire comparison before computing daemon CPU per measured screen."""
    hashes = check_workload(report)
    if "incomplete" in report or len(report["trials"]) != report["rounds"] * len(ROLES):
        raise ValueError("Unexpected workload or incomplete comparison")
    results = {role: [] for role in ROLES}
    count = report["seconds"] * RATE
    for i, row in enumerate(report["trials"]):
        role, cpu = check_trial(row, i, hashes, count, report["early"])
        results[role].append(cpu / (count * PANES * 1000))
    return results


def summarize(report):
    values = analyze(report)
    print("Daemon CPU in microseconds per snapshot")
    for role in ROLES:
        samples = values[role]
        print(f"{role}: {median(samples):.2f} median, {min(samples):.2f} to {max(samples):.2f}")
    changes = [100 * (b / a - 1) for a, b in zip(values["before"], values["after"])]
    print(f"Paired change: {median(changes):+.2f}% median, {min(changes):+.2f}% to {max(changes):+.2f}%")


def trial(helper, producer, reader, events, count, early, progress):
    with tempfile.TemporaryDirectory(prefix="ak-frame-", dir="/private/tmp") as temp:
        root = Path(temp)
        env = dict(PATH="/bin:/usr/bin", HOME=temp, AKITTY_WORKSPACE_DIR=str(root / "daemon"))
        daemon = subprocess.Popen([helper, "serve"], env=env, cwd=root, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL)
        try:
            with ExitStack() as stack:
                return collect(stack, root, producer, reader, daemon, events, count, early, progress)
        finally:
            if daemon.poll() is None:
                daemon.terminate()
                try:
                    daemon.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    daemon.wait()
                    raise


def record_trial(report, output, helper, producer, reader, pair, role):
    progress = dict(pair=pair, role=role, phase="setup")
    count = RATE * report["seconds"]
    completed = report["trials"]
    try:
        result = trial(helper, producer, reader, role != "poll", count, report["early"], progress)
        result.update(role=role, pair=pair)
        progress = dict(pair=pair, role=role, phase="validation", rejected=result)
        if sha256(helper.read_bytes()).hexdigest() != report["helpers"][role]:
            raise RuntimeError(f"Changed helper for {role}")
        hashes = (completed[0] if completed else result)["hashes"]
        if len(set(hashes)) != PANES:
            raise ValueError("Repeated screen hash")
        check_trial(result, len(completed), hashes, count, report["early"])
    except Exception as error:
        report["incomplete"] = dict(progress, stopped=stamp(), error=type(error).__name__)
        (output / "incomplete.json").write_text(json.dumps(report, separators=(",", ":")) + "\n")
        raise
    (output / f"{pair}-{role}.json").write_text(json.dumps(result) + "\n")
    completed.append(result)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--report":
        path = Path(sys.argv[2])
        if path.stat().st_size > 8 * 1024 * 1024:
            raise ValueError("Report exceeds 8 MiB")
        summarize(json.loads(path.read_bytes()))
        return
    parser = argparse.ArgumentParser(description=__doc__, epilog="Use --report paired.json to check saved measurements.")
    for key in ("before", "after", "poll", "output"):
        parser.add_argument(key, type=Path)
    parser.add_argument("--rounds", type=int, default=8)
    parser.add_argument("--seconds", type=int, default=10)
    parser.add_argument("--early", action="store_true", help="send wait_update before triggering the producers")
    args = parser.parse_args()
    if sys.platform != "darwin" or not 1 <= args.rounds <= 24 or not 1 <= args.seconds <= 20:
        parser.error("Use macOS, 1–24 rounds and 1–20 seconds per trial")
    helpers = {name: getattr(args, name).resolve(strict=True) for name in ROLES[:-1]}
    helpers["repeat"] = helpers["before"]
    digests = {role: sha256(path.read_bytes()).hexdigest() for role, path in helpers.items()}
    if len(set(digests.values())) != 3:
        parser.error("Use three different helper builds")
    args.output.mkdir()
    report = dict(schema=1, panes=PANES, rate=RATE, warmup=WARMUP, rounds=args.rounds, seconds=args.seconds,
                  early=args.early, counters=COUNTERS, columns=COLUMNS, helpers=digests, trials=[])
    with tempfile.TemporaryDirectory(prefix="ak-counter-", dir="/private/tmp") as temp:
        producer, reader = Path(temp) / "logs", Path(temp) / "usage"
        for binary, source in ((producer, "workspace-producer.c"), (reader, "workspace-retained.c")):
            subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-O2", ROOT / "benchmarks" / source,
                            "-o", binary], check=True, timeout=60)
        for i in range(args.rounds):
            for role in order(i):
                print(stamp(), i + 1, role, flush=True)
                record_trial(report, args.output, helpers[role], producer, reader, i + 1, role)
    summarize(report)
    (args.output / "paired.json").write_text(json.dumps(report, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
