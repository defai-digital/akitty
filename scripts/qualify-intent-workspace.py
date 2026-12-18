#!/usr/bin/env python3
"""Private Mac test host driver. Invoke via test-app-intents.sh --soak-muse."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import runpy
import subprocess
import sys
import threading
import time
from types import SimpleNamespace

soak = runpy.run_path(str(Path(__file__).with_name("workspace-soak.py")))
connect, rpc = soak["connect"], soak["rpc"]
name = "intent-soak"


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def detached(path):
    with connect(path) as listing:
        def ready():
            entries = rpc(listing, "list")
            return len(entries) == 1 and entries[0]["name"] == name and not entries[0]["attached"]
        soak["wait_for"](ready)


def sample_rounds(seconds):
    last = seconds // 10 + 1
    return sorted({*range(1, last + 1, 30), last})


def check_updates(updates, rounds):
    fields = {"notifications", "snapshotReplies", "timerTicks", "fallbackTransitions", "snapshotFailures", "queueRejections"}
    if not isinstance(updates, list) or len(updates) != 4:
        raise RuntimeError("Expected four App Intents update reports")
    for row in updates:
        if (not isinstance(row, dict) or set(row) != fields
                or any(type(value) is not int or not 0 <= value < 2**64 for value in row.values())
                or not row["notifications"] or row["snapshotReplies"] < rounds):
            raise RuntimeError("Incomplete App Intents update counters")


def observe(root, host, daemon, agents, seconds):
    start = time.monotonic()
    samples = []
    expected = sample_rounds(seconds)
    progress = root / "round"
    while host.poll() is None:
        if time.monotonic() - start > seconds + 260:
            raise TimeoutError("The private App Intents host did not exit")
        if progress.exists():
            number = int(progress.read_bytes())
            if not samples or number != samples[-1]["round"]:
                if len(samples) >= len(expected) or number != expected[len(samples)]:
                    raise RuntimeError("Unexpected or missed App Intents sampling interval")
                samples.append({"round": number, "elapsed_seconds": round(time.monotonic() - start, 3),
                                "host": soak["resources"](host.pid),
                                "daemon": soak["resources"](daemon.pid), "agents_rss_kib": soak["agent_rss"](agents)})
                print(f"Verified App Intents round {number}/{expected[-1]}", file=sys.stderr, flush=True)
                if number == expected[-1]:
                    (root / "sampled").touch(exist_ok=False)
        try:
            host.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            pass
    elapsed = round(time.monotonic() - start, 3)
    if host.returncode or elapsed < seconds or len(samples) != len(expected):
        raise RuntimeError("Incomplete App Intents run")
    totals = json.loads((root / "checks").read_bytes())
    rounds = expected[-1]
    required = dict(rounds=rounds, status_calls=4 * rounds, list_calls=2 * rounds, ordered_queries=rounds,
                    verified_outputs=4 * rounds, verified_agent_exits=4)
    if totals != required or any(type(number) is not int for number in totals.values()):
        raise RuntimeError("Unexpected App Intents check totals")
    updates = json.loads((root / "updates").read_bytes())
    check_updates(updates, rounds)
    return dict(elapsed_seconds=elapsed, samples=samples, updates=updates, **totals)


def run(root, bundle, daemon, seconds, cli):
    path = root / "runtime/session.sock"
    executable = root / "IntentFixture.app/Contents/MacOS/IntentFixture"
    fixture = root / "fixture-shell"
    if (not re.fullmatch(r"/private/tmp/ak-intents\.[A-Za-z0-9]{8}", str(root)) or root.resolve() != root
            or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077 or fixture.is_symlink()
            or not re.fullmatch(r"com\.defai\.akitty\.tests\.host-[a-f0-9-]{36}", bundle)
            or not 10 <= seconds <= 259200 or seconds % 10 or not executable.is_file()):
        raise ValueError("Expected a private App Intents fixture and a multiple of ten seconds")
    version = soak["write_muse_fixture"](fixture, cli)
    fixture.chmod(0o700)
    baseline = soak["resources"](daemon.pid)
    with connect(path) as data:
        if rpc(data, "list"):
            raise RuntimeError("Expected a fresh private daemon")
        panes, layout = soak["open_workspace"](data, name, fixture, 4)
        pids = soak["agent_pids"](data, panes, threading.Event(), "ready")
        if [tab["panes"] for tab in layout["tabs"]] != [[1, 2], [3, 4]] or len(set(pids.values())) != 4:
            raise RuntimeError("Expected two tabs and four different Muse processes")
        (root / "agents").write_text(json.dumps([pids[pane] for pane in panes]))
    detached(path)
    env = {"HOME": str(root), "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "AKITTY_TEST_FIXTURE_ID": bundle}
    with subprocess.Popen([executable, "--soak-muse", str(seconds)], cwd=root, env=env,
                          stdin=subprocess.DEVNULL, stdout=sys.stderr) as host:
        try:
            report = observe(root, host, daemon, set(pids.values()), seconds)
        finally:
            if host.poll() is None:
                host.kill()
    detached(path)
    with connect(path) as data:
        rpc(data, "attach_layout", name=name)
        rpc(data, "end")
    after = soak["settled_resources"](daemon, path, baseline)
    return dict(schema=1, result="pass", fixture_sha256=digest(executable),
                macos=platform.mac_ver()[0], architecture=platform.machine(), agent=version, provider="echo",
                helper_sha256=digest(root / "akitty-workspace"), metadata_sha256=digest(
                    root / "IntentFixture.app/Contents/Resources/Metadata.appintents/extract.actionsdata"),
                requested_seconds=seconds, interval_seconds=10, daemon_baseline=baseline, daemon_after=after, **report)


if __name__ == "__main__":
    directory, identifier, pid, duration, agent, configuration = sys.argv[1:]
    work = Path(directory)
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    modified = bool(subprocess.check_output(["git", "status", "--porcelain"]))
    result = run(work, identifier, SimpleNamespace(pid=int(pid)), int(duration), Path(agent))
    result["source"] = revision
    result["configuration"] = configuration
    result["modified_source"] = (modified or bool(subprocess.check_output(["git", "status", "--porcelain"]))
                                 or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() != revision)
    (work / "intent-soak.json").write_text(json.dumps(result, indent=2) + "\n")
