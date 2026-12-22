#!/usr/bin/env python3
"""Measure repeated attachments with a known number of retained rows on macOS."""
import argparse
from contextlib import ExitStack
import hashlib
import json
from pathlib import Path
import platform
import runpy
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
soak = runpy.run_path(str(HERE / "workspace-soak.py"))
connect, rpc, call, wait_for = (soak[k] for k in ("connect", "rpc", "call", "wait_for"))
GROUPS, PANES = 8, 4
SHELL = r"""#!/bin/sh
stty -echo
printf '\033[Hpid=%d\nstep=0000\nthird\n' "$$"
while read -r value; do
    printf 'PREFIX\033[Hpid=%d\nstep=%s\nthird\n' "$$" "$value"
done
"""


def screen(data, pane, step, rows):
    deadline = time.monotonic() + 5
    while True:
        snap = call(data, pane, "snapshot", compact=True)
        if (snap["exited"] or snap["error"] or (snap["cols"], snap["rows"]) != (100, 30)
                or len(snap["lines"]) != 30):
            raise RuntimeError("A test pane stopped or its initial grid changed")
        first, second, third = [line.rstrip() for line in snap["lines"][:3]]
        if second == f"step={step:04d}" and third == "third":
            if (snap["history"] != rows or snap["offset"] != 0 or snap["alternate"]
                    or not first.startswith("pid=") or not first[4:].isdigit() or int(first[4:]) < 2):
                raise RuntimeError(f"Expected the original grid and {rows} retained rows, got {snap['history']}")
            return int(first[4:])
        if time.monotonic() >= deadline:
            raise TimeoutError("Timed out waiting for the test output")
        time.sleep(0.005)


def counters(reader, daemon, start):
    values = subprocess.check_output([reader, str(daemon.pid)], text=True, timeout=5)
    identity, rss, footprint, fds, threads = map(int, values.split())
    if (start is not None and start != identity) or daemon.poll() is not None:
        raise RuntimeError("The private daemon changed")
    return identity, dict(rss_bytes=rss, footprint_bytes=footprint, descriptors=fds, threads=threads)


def check_shutdown(daemon, reader, identity, before, listing, pids):
    if rpc(listing, "list"):
        raise RuntimeError("A test workspace remained after shutdown")
    deadline = time.monotonic() + 10
    while True:
        pairs = subprocess.check_output(["ps", "-ax", "-o", "pid=,ppid="], text=True, timeout=5)
        live = any(int(pid) in pids or int(parent) == daemon.pid
                   for pid, parent in (line.split() for line in pairs.splitlines() if line.strip()))
        _, after = counters(reader, daemon, identity)
        if (not live and after["descriptors"] <= before["descriptors"]
                and after["threads"] <= before["threads"] + 1):
            return after
        if time.monotonic() >= deadline:
            raise TimeoutError("The private daemon or its shells did not settle after shutdown")
        time.sleep(0.02)


def run(args, root, daemon, reader, path, listing):
    started = time.monotonic()
    # Keep one listing socket from baseline through shutdown. The FD
    # sample cannot race a newly closed probe connection.
    if rpc(listing, "list"):
        raise RuntimeError("Expected an empty private workspace daemon")
    identity, before = counters(reader, daemon, None)
    fixture = root / "produce"
    fixture.write_text(SHELL.replace("PREFIX", r"\033[2J" if args.output == "clear" else ""))
    fixture.chmod(0o700)
    layouts, pids, samples = {}, {}, []
    for index in range(GROUPS):
        name = f"retain-{index}"
        with connect(path) as data:
            panes, layout = soak["open_workspace"](data, name, fixture, PANES, scrollback=args.history)
            for pane in panes:
                pids[name, pane] = screen(data, pane, 0, 0)
            layouts[name] = layout
    if len(set(pids.values())) != GROUPS * PANES:
        raise RuntimeError("Expected distinct shells")

    def detached():
        entries = rpc(listing, "list")
        if len(entries) != len(layouts) or any(entry["attached"] for entry in entries):
            return None
        return {entry["name"]: entry["workspace_id"] for entry in entries}

    wait_for(detached)
    names = detached()
    if not names or set(names) != set(layouts):
        raise RuntimeError("Unexpected private workspace listing")
    for number in range(1, args.rounds + 1):
        rows = min(args.history, 3 * number) if args.output == "clear" else 0
        step = 0 if args.output == "quiet" else number
        with ExitStack() as stack:
            active = {}
            for name, expected in layouts.items():
                data = stack.enter_context(connect(path))
                reply = rpc(data, "attach_listed", name=name, workspace_id=names[name])
                if reply["layout"] != expected or reply["workspace_id"] != names[name]:
                    raise RuntimeError("A layout or workspace changed")
                for tab in expected["tabs"]:
                    for pane in tab["panes"]:
                        active[name, pane] = data
                        if step:
                            call(data, pane, "input", text=f"{step:04d}\r")
            for key, data in active.items():
                if screen(data, key[1], step, rows) != pids[key]:
                    raise RuntimeError("Unexpected shell identity after attachment")
        wait_for(lambda: detached() == names)
        _, point = counters(reader, daemon, identity)
        samples.append(dict(round=number, seconds=round(time.monotonic() - started, 6),
                            history_per_pane=rows, **point))
        if number == 1 or number % 100 == 0 or number == args.rounds:
            print(f"Verified {args.output} cap {args.history} round {number}/{args.rounds}, {rows} rows, {point}",
                  file=sys.stderr, flush=True)
    for name in names:
        with connect(path) as data:
            rpc(data, "attach_listed", name=name, workspace_id=names[name])
            if rpc(data, "end") != {}:
                raise RuntimeError("Unexpected shutdown warning")
    after = check_shutdown(daemon, reader, identity, before, listing, set(pids.values()))
    return dict(schema=1, output=args.output, history_limit=args.history, rounds=args.rounds, workspaces=GROUPS,
                panes_per_workspace=PANES, verified_shells=len(pids), verified_grids=len(pids) * args.rounds,
                before=before, after=after, samples=samples, elapsed_seconds=round(time.monotonic() - started, 6))


def build_reader(root):
    reader = root / "resources"
    subprocess.run(["clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-o", reader,
                    HERE.parent / "benchmarks/workspace-retained.c"], check=True, timeout=60)
    return reader


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--output", choices=("quiet", "rewrite", "clear"), required=True)
    parser.add_argument("--history", type=int, choices=(0, 100, 400), default=100)
    parser.add_argument("--rounds", type=int, default=1000)
    args = parser.parse_args()
    if platform.system() != "Darwin" or not 1 <= args.rounds <= 2000:
        parser.error("Expected macOS and 1–2000 rounds")
    args.helper = args.helper.resolve(strict=True)
    digest = hashlib.sha256(args.helper.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ak-rows-") as name:
        root = Path(name)
        reader = build_reader(root)
        directory = root / "runtime"
        daemon = subprocess.Popen([args.helper, "serve"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                  env=dict(PATH="/bin:/usr/bin", HOME=name, AKITTY_WORKSPACE_DIR=str(directory)))
        try:
            path = directory / "session.sock"
            wait_for(lambda: path.exists() or daemon.poll() is not None)
            with connect(path) as listing:
                report = run(args, root, daemon, reader, path, listing)
        finally:
            if daemon.poll() is None:
                daemon.terminate()
                try:
                    daemon.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    daemon.wait(timeout=8)
                    raise
    if digest != hashlib.sha256(args.helper.read_bytes()).hexdigest():
        raise RuntimeError("Helper changed during the run")
    report.update(result="pass", macos=platform.mac_ver()[0], architecture=platform.machine(), helper_sha256=digest)
    print(json.dumps(report, allow_nan=False, separators=(",", ":")))


if __name__ == "__main__":
    main()
