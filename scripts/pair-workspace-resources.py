#!/usr/bin/env python3
"""Alternate two locally built background probes without rebuilding between samples."""
import argparse
from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time

validate_report = runpy.run_path(str(Path(__file__).with_name("check-workspace-resources.py")))["validate_report"]
PROGRAMS = dict(probe="NativePipelineProbe", helper="akitty-workspace", producer="WorkspaceProducer")


def stamp():
    return datetime.now(tz=timezone.utc).isoformat(timespec="milliseconds")


def trial(app, panes, seconds, output):
    binaries = app.resolve(strict=True) / "Contents/MacOS"
    with tempfile.TemporaryDirectory(prefix="ak-hidden.", dir="/private/tmp") as root, \
            output.with_suffix(".log").open("x") as log:
        env = dict(HOME=root, SHELL="/bin/sh", PATH="/usr/bin:/bin", TMPDIR=root + "/",
                   AKITTY_WORKSPACE_DIR=root, LC_ALL="en_US.UTF-8")
        options = dict(env=env, cwd=root, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        daemon = subprocess.Popen([binaries / PROGRAMS["helper"], "serve"], **options)
        try:
            deadline = time.monotonic() + 5
            while not (Path(root) / "session.sock").is_socket():
                if daemon.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("The private workspace daemon did not start")
                time.sleep(0.02)
            env.update(AKITTY_NATIVE_PROBE_DAEMON=str(daemon.pid), AKITTY_NATIVE_PROBE_PANES=str(panes),
                       AKITTY_NATIVE_PROBE_GROUP="1", AKITTY_NATIVE_PROBE_SAMPLES=str(seconds),
                       AKITTY_NATIVE_PROBE_OUTPUT=str(output))
            start = stamp()
            subprocess.run([binaries / PROGRAMS["probe"]], **options, check=True, timeout=2 * seconds + 140)
            end = stamp()
            if daemon.poll() is not None:
                raise RuntimeError("The daemon exited during the measurement")
        finally:
            pending = sys.exc_info()[1]
            if daemon.poll() is None:
                daemon.terminate()
                try:
                    daemon.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    daemon.kill()
                    daemon.wait()
                    print("The test daemon did not stop within eight seconds.", file=log)
                    if pending is None:
                        raise
    if output.stat().st_size > 512 * 1024:
        raise ValueError("Oversized report")
    report = json.loads(output.read_bytes())
    validate_report(report)
    for name, binary in PROGRAMS.items():
        if report[name + "_sha256"] != sha256((binaries / binary).read_bytes()).hexdigest():
            raise ValueError(f"Executable changed during {output.name}")
    if (report["schema"], report["panes"], report["panes_per_workspace"], report["seconds"]) != (2, panes, 1, seconds):
        raise ValueError("Reported workload does not match requested workload")
    return dict(start=start, end=end, report=report)


def run(baseline, candidate, output, rounds, seconds, sizes):
    if baseline.samefile(candidate) or len(sizes) != len(set(sizes)):
        raise ValueError("Use distinct app bundles and unique pane counts")
    output = output.resolve()
    output.mkdir(parents=True)
    bundles = dict(baseline=baseline, candidate=candidate)
    identities = {}
    pairs = []
    # A stop after a complete round must not look like a shorter successful run.
    plan = dict(rounds=rounds, seconds=seconds, sizes=list(sizes))

    def checkpoint(interruption=None):
        temporary = output / "paired.tmp"
        data = dict(schema=1, plan=plan, pairs=pairs)
        if interruption is not None:
            data["interruption"] = interruption
        temporary.write_text(json.dumps(data, allow_nan=False))
        temporary.replace(output / "paired.json")

    checkpoint()
    for index in range(1, rounds + 1):
        order = list(bundles) if index % 2 else list(reversed(bundles))
        for panes in (sizes if index % 2 else reversed(sizes)):
            item = dict(pair=index, panes=panes, order=order)
            for role in order:
                saved = output / f"{index}-{panes}-{role}.json"
                start = stamp()
                print(start, saved.name, flush=True)
                try:
                    item[role] = trial(bundles[role], panes, seconds, saved)
                    report = item[role]["report"]
                    for key in ("os", "grid", "producer_sha256", "helper_sha256", "probe_sha256"):
                        label = (role if key in ("helper_sha256", "probe_sha256") else "shared", key)
                        if identities.setdefault(label, report[key]) != report[key]:
                            raise ValueError(f"Cannot compare samples with changing {key}")
                except (OSError, RuntimeError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
                    # Keep the completed half for inspection but never count it
                    # as a pair. Leave local command paths in the log directory.
                    failure = dict(pair=index, panes=panes, role=role, start=start,
                                   reason=f"{type(error).__name__} during {saved.stem}. Check the trial log.")
                    if role == order[1]:
                        failure["preceding"] = item[order[0]]
                    checkpoint(failure)
                    raise
            pairs.append(item)
            checkpoint()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--rounds", type=int, default=12)
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--sizes", type=int, nargs="+", choices=(1, 8, 32), default=[1, 8, 32])
    args = parser.parse_args()
    if not 1 <= args.rounds <= 32 or not 3 <= args.seconds <= 100:
        parser.error("Use 1–32 rounds and 3–100 seconds per phase")
    try:
        run(**vars(args))
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
