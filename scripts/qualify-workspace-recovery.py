#!/usr/bin/env python3
"""Repeatedly interrupt only the disposable AppKit host created by test-app-intents.sh."""
from __future__ import annotations

import hashlib
import json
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


def launch(root, bundle, number, final):
    env = {"HOME": str(root), "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "AKITTY_TEST_FIXTURE_ID": bundle}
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


def run(root, bundle, daemon, interruptions, count):
    if (not re.fullmatch(r"/private/tmp/ak-intents\.[A-Za-z0-9]{8}", str(root)) or root.resolve() != root
            or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077
            or not re.fullmatch(r"com\.defai\.akitty\.tests\.host-[a-f0-9-]{36}", bundle)
            or not 1 <= interruptions <= 100 or not 1 <= count <= 8):
        raise ValueError("Expected a private fixture, 1–100 interruptions and 1–8 groups")
    path = root / "runtime/session.sock"
    fixture = root / "fixture-shell"
    with fixture.open("x") as script:
        script.write(SHELL)
    fixture.chmod(0o700)
    (root / "phase").write_text("0\n")
    before = soak["resources"](daemon.pid)
    groups, durations = [], []
    started = time.monotonic()
    with connect(path) as listing:
        if rpc(listing, "list"):
            raise RuntimeError("Expected a fresh daemon")
        for i in range(count):
            name = f"recover-{i}"
            with connect(path) as data:
                panes, layout = soak["open_workspace"](data, name, fixture, 4)
                layout["tabs"][0].update(weights=[350000, 650000], focused=1)
                layout["tabs"][1].update(weights=[620000, 380000], focused=3)
                layout["selected"] = 3
                rpc(data, "save_layout", layout=layout)
                pids = soak["agent_pids"](data, panes, threading.Event(), "ready")
                identity = next(r["workspace_id"] for r in rpc(listing, "list") if r["name"] == name)
                groups.append(dict(name=name, identity=identity, layout=layout, pids=[pids[p] for p in panes]))
        members = {group["identity"] for group in groups}
        shells = {pid for group in groups for pid in group["pids"]}
        if len(shells) != count * 4 or len(members) != count:
            raise RuntimeError("Shell or workspace IDs are not distinct")
        (root / "expected.json").write_text(json.dumps(groups))

        def detached():
            entries = rpc(listing, "list")
            return ({entry["workspace_id"] for entry in entries} == members and
                    all(not e["attached"] and not e["exited"] and e["pane_count"] == 4 for e in entries))

        for number in range(1, interruptions + 2):
            wait_for(detached, timeout=15)
            phase = root / "next"
            phase.write_text(f"{number}\n")
            phase.replace(root / "phase")
            wait_for(lambda: all((root / f"ack-{number}-{pid}").exists() for pid in shells), timeout=15)
            durations.append(launch(root, bundle, number, number > interruptions))
            if number == 1 or number % 10 == 0 or number > interruptions:
                print(f"Verified AppKit host {number}/{interruptions + 1}", file=sys.stderr, flush=True)
        wait_for(detached, timeout=15)
        shutdown = []
        for group in groups:
            with connect(path) as data:
                reply = rpc(data, "attach_listed", name=group["name"], workspace_id=group["identity"])
                if reply["layout"] != group["layout"]:
                    raise RuntimeError("Workspace geometry changed across interruptions")
                end_started = time.monotonic()
                if rpc(data, "end") != {}:
                    raise RuntimeError("Workspace cleanup returned a warning")
                shutdown.append(round(time.monotonic() - end_started, 3))
    after = soak["settled_resources"](daemon, path, before)
    executable = root / "IntentFixture.app/Contents/MacOS/IntentFixture"
    return dict(schema=1, result="pass", macos=platform.mac_ver()[0], architecture=platform.machine(),
                fixture_sha256=hashlib.sha256(executable.read_bytes()).hexdigest(),
                workspaces=count, panes_per_workspace=4, interruptions=interruptions,
                verified_shells=len(shells), verified_host_mounts=len(durations) * len(shells),
                elapsed_seconds=round(time.monotonic() - started, 3), host_lifetime_seconds=durations,
                end_workspace_seconds=shutdown, daemon_before=before, daemon_after=after,
                helper_sha256=hashlib.sha256((root / "akitty-workspace").read_bytes()).hexdigest())


if __name__ == "__main__":
    directory, identifier, pid, rounds, groups, configuration = sys.argv[1:]
    work = Path(directory)
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output(["git", "status", "--porcelain"]))
    result = run(work, identifier, SimpleNamespace(pid=int(pid)), int(rounds), int(groups))
    dirty = (dirty or bool(subprocess.check_output(["git", "status", "--porcelain"]))
             or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() != revision)
    result.update(source=revision, modified_source=dirty, configuration=configuration)
    (work / "recovery.json").write_text(json.dumps(result, indent=2) + "\n")
