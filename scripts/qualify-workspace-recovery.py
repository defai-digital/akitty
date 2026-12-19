#!/usr/bin/env python3
"""Reattach one disposable AppKit host or interrupt a succession of test hosts."""
from __future__ import annotations

import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import runpy
import signal
import subprocess
import sys
import threading
import time
from types import SimpleNamespace


soak = runpy.run_path(str(Path(__file__).with_name("workspace-soak.py")))
connect, rpc, wait_for = soak["connect"], soak["rpc"], soak["wait_for"]

# Each live shell contributes one quiet marker before any host attaches.
# Output starts moving only after the new host has seen all those markers.
SHELL = r"""#!/bin/sh
set -eu
cd "$HOME"
echo "ready=$$"
phase=0
ticks=0
trap 'exit 0' HUP TERM
while [ "$ticks" -lt 72000 ]; do
    ticks=$((ticks+1))
    read -r next <phase
    if [ "$phase" != "$next" ]; then
        phase=$next
        printf '\033[2J\033[Hdetached=%s-%s!\n' "$phase" "$$"
        : >"ack-$phase-$$"
    fi
    if [ -e "live-$phase" ]; then
        printf 'live=%s-%s!\n' "$phase" "$$"
    fi
    sleep 0.15
done
"""

# Keep the long run independent of the rate at which /bin/sh can start
# sleep processes. One test program per PTY emits a changing counter on
# the same line. A new round must first echo its ID while *detached*.
PRODUCER = r"""#!/usr/bin/python3 -I
import os, time
from pathlib import Path
root = Path(os.environ["HOME"])
pid = os.getpid()
print(f"ready={pid}", flush=True)
phase = 0
tick = 0
until = time.monotonic() + 432000
while time.monotonic() < until:
    requested = int((root / "phase").read_text())
    if phase != requested:
        phase, tick = requested, 0
        print(f"\033[2J\033[Hdetached={phase}-{pid}!", flush=True)
        (root / f"ack-{phase}-{pid}").touch(exist_ok=False)
    if phase and tick >= 0 and (root / f"live-{phase}").exists():
        if tick and (root / f"confirm-{phase}").exists():
            print(f"\nconfirmed={phase}-{pid}!", flush=True)
            tick = -1
            continue
        if tick == 0:
            print(f"live={phase}-{pid}!\ncount=0", end="", flush=True)
        else:
            print(f"\rcount={tick}", end="", flush=True)
        tick += 1
    time.sleep(0.15)
"""


def environment(root, bundle):
    return {"HOME": str(root), "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "AKITTY_TEST_FIXTURE_ID": bundle}


def launch(root, bundle, number, final):
    env = environment(root, bundle)
    mode = "finish" if final else "interrupt"
    executable = root / "IntentFixture.app/Contents/MacOS/IntentFixture"
    started = time.monotonic()
    with subprocess.Popen([executable, "--recovery-host", str(number), mode], cwd=root, env=env,
                          stdin=subprocess.DEVNULL, stdout=sys.stderr) as host:
        try:
            if final:
                if host.wait(timeout=60) != 0:
                    raise RuntimeError("Final recovery host failed")
            else:
                observed = root / f"observed-{number}"
                wait_for(lambda: observed.exists() or host.poll() is not None, timeout=60)
                if host.poll() is not None or not observed.exists():
                    raise RuntimeError("Test host exited before verifying the live panes")
                # Never signal a PID supplied by a report or another process.
                host.kill()
                if host.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError("Unexpected test host exit")
        finally:
            if host.poll() is None:
                host.kill()
    return round(time.monotonic() - started, 3)


def stack_layout(index):
    # Stable expectations independent of the helper and of AppKit.
    shape = index % 4
    if shape == 3:
        return dict(selected=1, tabs=[
            dict(panes=[1], focused=1, weights=[1]),
            dict(panes=[2, 4, 3], focused=4, weights=[3, 7], row_weights=[[7, 3], [1]])])
    tab = [
        dict(panes=[1, 3, 2, 4], focused=3, weights=[7, 13], row_weights=[[1, 3], [7, 3]]),
        dict(panes=[1, 3, 2, 4], focused=2, weights=[3, 2], row_weights=[[2, 5, 3], [1]]),
        dict(panes=[1, 4, 2, 3], focused=4, weights=[1], row_weights=[[5, 6, 4, 7]]),
    ][shape]
    return dict(selected=tab["focused"], tabs=[tab])


def open_stacked(data, name, fixture, index):
    if rpc(data, "hello").get("workspace_stacks") is not True:
        raise RuntimeError("Expected a helper with stacked panes")
    rpc(data, "create_layout", name=name, shell=str(fixture), scrollback=100)
    edits = [
        [(1, "split"), (1, "below"), (2, "below")],
        [(1, "below"), (1, "below"), (3, "split")],
        [(1, "below"), (2, "below"), (1, "below")],
        [(1, "tab"), (2, "split"), (2, "below")],
    ][index % 4]
    for pane, (relative, placement) in enumerate(edits, 2):
        reply = rpc(data, "add_pane", relative_to=relative, placement=placement)
        if reply["pane"] != pane or reply.get("controls") is not None:
            raise RuntimeError("Unexpected identity or review channel in test workspace")
    layout = stack_layout(index)
    if len(reply["layout"]["tabs"]) != len(layout["tabs"]):
        raise RuntimeError("Unexpected tab count")
    for actual, expected in zip(reply["layout"]["tabs"], layout["tabs"]):
        rows = expected.get("row_weights")
        if (actual["panes"] != expected["panes"] or actual.get("row_weights") !=
                ([[1] * len(column) for column in rows] if rows else None)):
            raise RuntimeError("Helper did not create the requested rows")
    rpc(data, "save_layout", layout=layout)
    return [pane for tab in layout["tabs"] for pane in tab["panes"]], layout


def check_frames(groups, count):
    """Recompute each expected rectangle in tab-relative points."""
    def sequence(values, length):
        if not isinstance(values, list) or len(values) != length:
            raise RuntimeError("Missing or excessive mounted frames")
        return values

    def numbers(values, length):
        if any(type(n) not in (float, int) or not -0.01 < n <= 100000 for n in sequence(values, length)):
            raise RuntimeError("Invalid mounted pane measurement")
        return values

    for index, frames in enumerate(sequence(groups, count)):
        layout = stack_layout(index)
        tabs = layout["tabs"]
        for tab, frame in zip(tabs, sequence(frames, len(tabs))):
            if not isinstance(frame, dict) or set(frame) != {"focused", "selected", "size", "dividers", "panes"}:
                raise RuntimeError("Unexpected geometry fields")
            if (type(frame["focused"]) is not int or frame["focused"] != tab["focused"]
                    or frame["selected"] is not (tab["focused"] == layout["selected"])):
                raise RuntimeError("Unexpected mounted tab or keyboard focus")
            widths = tab["weights"]
            rows = tab.get("row_weights", [[1] for _ in widths])
            width, height = numbers(frame["size"], 2)
            gap, *gaps = numbers(frame["dividers"], 1 + len(widths))
            if min(width, height) < 100 or not 0 < gap <= 16 or width <= gap * (len(widths) - 1):
                raise RuntimeError("Invalid column divider or tab size")
            panes = sequence(frame["panes"], len(tab["panes"]))
            available = width - gap * (len(widths) - 1)
            left = slot = 0
            for weight, shares, divider in zip(widths, rows, gaps):
                if (len(shares) == 1 and divider != 0) or (len(shares) > 1 and not 0 < divider <= 16):
                    raise RuntimeError("Invalid row divider")
                top = 0
                column_width = None
                room = height - divider * (len(shares) - 1)
                for share in shares:
                    pane, x, y, w, h = numbers(panes[slot], 5)
                    if (type(pane) is not int or pane != tab["panes"][slot] or min(w, h, room) <= 0
                            or abs(left - x) >= 0.01 or abs(top - y) >= 0.01
                            or abs(w - available * weight / sum(widths)) > 1
                            or abs(h - room * share / sum(shares)) > 1
                            or column_width is not None and abs(w - column_width) >= 0.01):
                        raise RuntimeError("Wrong mounted pane, position or split share")
                    column_width = w
                    top = y + h + divider
                    slot += 1
                if abs(top - divider - height) >= 0.01:
                    raise RuntimeError("Rows do not fill the column")
                left += column_width + gap
            if abs(left - gap - width) >= 0.01:
                raise RuntimeError("Columns do not fill the tab")


HOST_MEMORY = ("footprint_bytes", "malloc_in_use_bytes", "malloc_allocated_bytes", "malloc_blocks_in_use")


def check_sample(record, number, count, hold, previous=None, clock="uptime", *, moves=False, stacks=False,
                 memory=False):
    """Reject partial or out-of-order measurements before reporting a run."""
    def positive(value):
        return type(value) in (int, float) and 0 < value < 1e12 and math.isfinite(value)

    fields = {"round", "released_windows", "released_views", "ready", "mounted", "detached", "updates"}
    if moves:
        fields.add("pane_moves")
    if stacks:
        fields.add("stack_frames")
    if (not isinstance(record, dict) or set(record) != fields
            or any(type(record[k]) is not int or record[k] != n for k, n in
                   [("round", number), ("released_windows", count), ("released_views", count * 4)])):
        raise RuntimeError("Host release count did not match attached panes")
    if moves and (type(record["pane_moves"]) is not int or record["pane_moves"] != count * (1 + number % 2)):
        raise RuntimeError("Unexpected number of pane moves")
    if stacks:
        check_frames(record["stack_frames"], count)
    updates = record["updates"]
    if (not isinstance(updates, dict)
            or set(updates) != {"snapshotFailures", "fallbackTransitions", "queueRejections", "notifications",
                                "timerTicks", "snapshotReplies"}
            or any(type(v) is not int or not 0 <= v < 2**64 for v in updates.values())
            or any(updates[k] for k in ("fallbackTransitions", "queueRejections", "snapshotFailures"))
            or min(updates["snapshotReplies"], updates["notifications"]) < count * 4):
        raise RuntimeError("Incomplete native pane updates")
    point_fields = {clock, "host", "helper"}
    if memory:
        point_fields.add("host_memory")
    for phase in ("ready", "mounted", "detached"):
        point = record[phase]
        if (not isinstance(point, dict) or set(point) != point_fields
                or type(point[clock]) not in (int, float) or not 0 <= point[clock] < 1e12
                or (clock == "uptime" and point[clock] == 0)
                or previous and point[clock] < previous[clock]):
            raise RuntimeError("Invalid sample order")
        if memory:
            counters = point["host_memory"]
            if (not isinstance(counters, dict) or set(counters) != set(HOST_MEMORY)
                    or any(type(n) is not int or not 0 < n < 2**50 for n in counters.values())
                    or counters["malloc_blocks_in_use"] >= 2**32):
                raise RuntimeError("Invalid host memory counters")
        for name in ("host", "helper"):
            item = point[name]
            if (not isinstance(item, dict) or set(item) != {"rss_kib", "threads", "descriptors", "cpu_seconds"}
                    or not positive(item["cpu_seconds"])
                    or any(type(item[k]) is not int or item[k] <= 0 for k in ("rss_kib", "threads", "descriptors"))
                    or previous and item["cpu_seconds"] < previous[name]["cpu_seconds"]):
                raise RuntimeError(f"Invalid process measurement for {name}")
        previous = point
    if record["mounted"][clock] - record["ready"][clock] < hold:
        raise RuntimeError("Active window observation ended early")


def remount(root, bundle, daemon, rounds, hold, prepare, detached, count, *, moves=False, stacks=False, memory=False):
    executable = root / "IntentFixture.app/Contents/MacOS/IntentFixture"
    samples = []
    command = [executable, "--remount-host", str(rounds), str(hold), str(daemon.pid)]
    env = environment(root, bundle)
    if memory:
        env["AKITTY_REMOUNT_MEMORY"] = "1"
    with subprocess.Popen(command, cwd=root, env=env,
                          stdin=subprocess.DEVNULL, stdout=sys.stderr) as host:
        try:
            for number in range(1, rounds + 1):
                prepare(number)
                (root / f"attach-{number}").touch(exist_ok=False)
                closed = root / f"closed-{number}"
                wait_for(lambda: closed.exists() or host.poll() is not None, timeout=hold + 60)
                if not closed.exists():
                    raise RuntimeError(f"Host stopped before closing its windows in round {number}")
                wait_for(detached, timeout=15)
                (root / f"detached-{number}").touch(exist_ok=False)
                sample = root / f"sample-{number}"
                wait_for(lambda: sample.exists() or host.poll() is not None, timeout=15)
                if not sample.exists() or sample.stat().st_size > 8192:
                    raise RuntimeError(f"Missing or excessive sample in native round {number}")
                record = json.loads(sample.read_bytes())
                check_sample(record, number, count, hold, samples[-1]["detached"] if samples else None,
                             moves=moves, stacks=stacks, memory=memory)
                samples.append(record)
                if number == 1 or number % 10 == 0 or number == rounds:
                    print(f"Verified remount {number}/{rounds}, after detach {record['detached']}", file=sys.stderr, flush=True)
            if host.wait(timeout=10) != 0:
                raise RuntimeError("Test host failed after releasing the last views")
        finally:
            if host.poll() is None:
                host.kill()
                host.wait(timeout=10)
    # Keep relative times without publishing the machine's boot time.
    start = samples[0]["ready"]["uptime"]
    for sample in samples:
        for phase in ("ready", "mounted", "detached"):
            point = sample[phase]
            point["elapsed_seconds"] = round(point.pop("uptime") - start, 6)
    return samples


def list_workspaces(path):
    # A mounted observation can last ten minutes, longer than the
    # helper's idle limit on an unattached listing connection.
    with connect(path) as listing:
        return rpc(listing, "list")


def open_starter(data, name, fixture, count):
    if rpc(data, "hello").get("workspace_starters") is not True:
        raise RuntimeError("The helper did not advertise workspace starters")
    response = rpc(data, "create_starter", name=name, shell=str(fixture), scrollback=100,
                   starter={3: "three", 5: "five"}[count])
    panes = list(range(1, count + 1))
    tabs = [panes[index:index+2] for index in range(0, count, 2)]
    expected = dict(selected=1, tabs=[dict(panes=tab, weights=[1] * len(tab), focused=tab[0]) for tab in tabs])
    if response.get("layout") != expected or "controls" in response:
        raise RuntimeError("The helper returned an unexpected starter layout or review channels")
    return panes, expected, response["workspace_id"]


def move_layout(completed):
    # Compute both layouts independently of the host. Pane 2 joins the
    # right tab on odd rounds, then returns as the second split on the left.
    if completed % 2:
        return dict(selected=2, tabs=[dict(panes=[1], focused=1, weights=[1]),
                                      dict(panes=[3, 4, 2], focused=2, weights=[620000, 380000, 500000])])
    return dict(selected=2, tabs=[dict(panes=[1, 2], focused=2, weights=[1, 1]),
                                  dict(panes=[3, 4], focused=4, weights=[620000, 380000])])


def run(root, bundle, daemon, rounds, count, hold=None, starters=0, moves=0, stacks=0, memory=0):
    if (not re.fullmatch(r"/private/tmp/ak-intents\.[A-Za-z0-9]{8}", str(root)) or root.resolve() != root
            or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077
            or not re.fullmatch(r"com\.defai\.akitty\.tests\.host-[a-f0-9-]{36}", bundle)
            or not 1 <= rounds <= (2000 if hold is not None else 100) or not 1 <= count <= 8
            or starters not in (0, 1) or starters and (count % 2 or hold is None)
            or moves not in (0, 1) or moves and (starters or hold is None)
            or stacks not in (0, 1) or stacks and (moves or starters or hold is None)
            or memory not in (0, 1) or memory and hold is None
            or hold is not None and ((hold != 0 and not 2 <= hold <= 600) or hold * rounds > 259200)):
        raise ValueError("Expected a private fixture with bounded rounds, groups and hold time")
    path = root / "runtime/session.sock"
    fixture = root / "fixture-shell"
    with fixture.open("x") as script:
        script.write(SHELL if hold is None else PRODUCER)
    fixture.chmod(0o700)
    (root / "phase").write_text("0\n")
    before = soak["resources"](daemon.pid)
    groups, durations = [], []
    started = time.monotonic()
    if list_workspaces(path):
        raise RuntimeError("Expected a fresh daemon")
    sizes = [3, 5] * (count // 2) if starters else [4] * count
    for i, size in enumerate(sizes):
        name = f"recover-{i}"
        with connect(path) as data:
            if starters:
                panes, layout, created = open_starter(data, name, fixture, size)
            elif stacks:
                panes, layout = open_stacked(data, name, fixture, i)
            else:
                panes, layout = soak["open_workspace"](data, name, fixture, 4)
                if moves:
                    if panes != [1, 2, 3, 4]:
                        raise RuntimeError("Unexpected initial pane order")
                    layout = move_layout(0)
                else:
                    layout["tabs"][0].update(weights=[350000, 650000], focused=2)
                    layout["tabs"][1].update(weights=[620000, 380000], focused=4)
                    layout["selected"] = 2 if i % 2 == 0 else 4
                rpc(data, "save_layout", layout=layout)
            pids = soak["agent_pids"](data, panes, threading.Event(), "ready")
            identity = next(r["workspace_id"] for r in list_workspaces(path) if r["name"] == name)
            if starters and identity != created:
                raise RuntimeError("The listing does not match the new starter identity")
            groups.append(dict(name=name, identity=identity, layout=layout, pids=[pids[p] for p in panes]))
    members = {group["identity"]: len(group["pids"]) for group in groups}
    shells = {pid for group in groups for pid in group["pids"]}
    if len(shells) != count * 4 or len(members) != count:
        raise RuntimeError("Shell or workspace IDs are not distinct")
    (root / "expected.json").write_text(json.dumps(groups))

    def detached():
        entries = list_workspaces(path)
        return (len(entries) == len(members) and
                {e["workspace_id"]: e["pane_count"] for e in entries} == members and
                all(not e["attached"] and not e["exited"] and not e.get("unavailable") for e in entries))

    def prepare(number):
        wait_for(detached, timeout=15)
        if moves:
            layout = move_layout(number - 1)
            ids = [pane for tab in layout["tabs"] for pane in tab["panes"]]
            expected = [dict(group, layout=layout, moved=move_layout(number),
                             pids=[group["pids"][pane - 1] for pane in ids]) for group in groups]
            # The host only reads after the driver creates the attach marker.
            (root / "expected.json").write_text(json.dumps(expected))
        phase = root / "next"
        phase.write_text(f"{number}\n")
        phase.replace(root / "phase")
        wait_for(lambda: all((root / f"ack-{number}-{pid}").exists() for pid in shells), timeout=15)

    if hold is None:
        for number in range(1, rounds + 2):
            prepare(number)
            durations.append(launch(root, bundle, number, number > rounds))
            if number == 1 or number % 10 == 0 or number > rounds:
                print(f"Verified AppKit host {number}/{rounds + 1}", file=sys.stderr, flush=True)
        details = dict(interruptions=rounds, host_lifetime_seconds=durations)
        mounts = len(durations)
    else:
        samples = remount(root, bundle, daemon, rounds, hold, prepare, detached, count,
                          moves=moves, stacks=stacks, memory=memory)
        details = dict(rounds=rounds, hold_seconds=hold, samples=samples)
        if memory:
            details["host_memory_schema"] = 1
        mounts = len(samples)
    wait_for(detached, timeout=15)
    shutdown = []
    for group in groups:
        with connect(path) as data:
            flags = {"supports_stacks": True} if stacks else {}
            reply = rpc(data, "attach_listed", name=group["name"], workspace_id=group["identity"], **flags)
            if reply["layout"] != (move_layout(rounds) if moves else group["layout"]):
                raise RuntimeError("Workspace geometry changed across interruptions")
            end_started = time.monotonic()
            if rpc(data, "end") != {}:
                raise RuntimeError("Workspace cleanup returned a warning")
            shutdown.append(round(time.monotonic() - end_started, 3))
    after = soak["settled_resources"](daemon, path, before)
    executable = root / "IntentFixture.app/Contents/MacOS/IntentFixture"
    geometry = dict(schema=2, starter_pane_counts=sizes) if starters else dict(schema=1, panes_per_workspace=4)
    if moves:
        geometry.update(schema=3, verified_pane_moves=sum(sample["pane_moves"] for sample in samples))
    if stacks:
        geometry.update(schema=4, stack_layouts=[group["layout"] for group in groups])
    return dict(**geometry, result="pass", macos=platform.mac_ver()[0], architecture=platform.machine(),
                fixture_sha256=hashlib.sha256(executable.read_bytes()).hexdigest(),
                workspaces=count, **details,
                verified_shells=len(shells), verified_host_mounts=mounts * len(shells),
                elapsed_seconds=round(time.monotonic() - started, 3),
                end_workspace_seconds=shutdown, daemon_before=before, daemon_after=after,
                helper_sha256=hashlib.sha256((root / "akitty-workspace").read_bytes()).hexdigest())


def encode_report(report):
    # Indenting every coordinate can exceed the 16 MiB read limit in a
    # 2,000-round run. Retain every point and keep the other formats stable.
    options = {"separators": (",", ":")} if report["schema"] == 4 else {"indent": 2}
    return json.dumps(report, allow_nan=False, **options) + "\n"


if __name__ == "__main__":
    directory, identifier, pid, rounds, groups, configuration, *options = sys.argv[1:]
    work = Path(directory)
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output(["git", "status", "--porcelain"]))
    result = run(work, identifier, SimpleNamespace(pid=int(pid)), int(rounds), int(groups), *map(int, options))
    dirty = (dirty or bool(subprocess.check_output(["git", "status", "--porcelain"]))
             or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() != revision)
    result.update(source=revision, modified_source=dirty, configuration=configuration)
    (work / "recovery.json").write_text(encode_report(result))
