#!/usr/bin/env python3
"""Validate and summarize an offline AppKit SSH reconnect report."""
import json
import math
from pathlib import Path
import platform
import re
from statistics import median
import subprocess
import sys

MAX_BYTES = 1024 * 1024
MAX_ELAPSED = 73 * 3600
RAW_KEYS = {"schema", "result", "ssh_reconnects", "hold_seconds", "panes", "tabs",
            "unique_shells", "elapsed_seconds", "samples"}
SAMPLE_KEYS = {"round", "elapsed_seconds", "connected_seconds", "detached_seconds",
               "reconnect_ms", "host_rss_kib", "descriptors"}
STAMP_KEYS = {"source", "modified_source", "helper_sha256", "os_version", "arch"}


def validate(report, *, stamped=True):
    if not isinstance(report, dict) or set(report) != RAW_KEYS | (STAMP_KEYS if stamped else set()):
        raise ValueError("Unexpected SSH report fields")
    rounds, hold, elapsed = (report[k] for k in ("ssh_reconnects", "hold_seconds", "elapsed_seconds"))
    samples = report["samples"]
    if (any(type(report[k]) is not int for k in ("schema", "ssh_reconnects", "hold_seconds",
                                                  "panes", "tabs", "unique_shells"))
            or (report["schema"], report["panes"], report["tabs"], report["unique_shells"]) != (1, 4, 2, 4)
            or report["result"] != "pass" or not 1 <= rounds <= 250 or not 6 <= hold <= 600
            or type(elapsed) not in (int, float) or not 0 < elapsed <= MAX_ELAPSED
            or not isinstance(samples, list) or len(samples) != rounds):
        raise ValueError("Invalid workload or incomplete SSH report")
    if stamped and (type(report["modified_source"]) is not bool or report["arch"] != "arm64"
                    or any(type(report[k]) is not str for k in ("source", "helper_sha256", "os_version"))
                    or not re.fullmatch(r"[0-9a-f]{40}", report["source"])
                    or not re.fullmatch(r"[0-9a-f]{64}", report["helper_sha256"])
                    or not re.fullmatch(r"[0-9]{1,3}(\.[0-9]{1,3}){1,2}", report["os_version"])):
        raise ValueError("Invalid SSH provenance")
    previous = 0
    for number, sample in enumerate(samples, 1):
        if (not isinstance(sample, dict) or set(sample) != SAMPLE_KEYS
                or any(type(sample[k]) is not int for k in ("round", "host_rss_kib", "descriptors"))
                or sample["round"] != number or not 0 < sample["host_rss_kib"] < 2**50
                or not 0 < sample["descriptors"] < 1024):
            raise ValueError("Missing, unordered or invalid SSH samples")
        durations = ("elapsed_seconds", "connected_seconds", "detached_seconds", "reconnect_ms")
        if any(type(sample[k]) not in (int, float) or not 0 < sample[k] <= MAX_ELAPSED * 1000 for k in durations):
            raise ValueError("Invalid sample duration")
        current, connected, detached, latency = (sample[k] for k in durations)
        if (current > elapsed or current - previous > hold + 90
                or connected < hold // 2 or detached < hold - hold // 2
                or connected + detached + latency / 1000 > current - previous + 1e-6):
            raise ValueError("SSH sample timing does not match the requested hold")
        previous = current
    if elapsed - previous > 300:
        raise ValueError("Unaccounted time at the end of the SSH run")

    latencies = sorted(s["reconnect_ms"] for s in samples)
    summary = dict(rounds=rounds, hold_seconds=hold, elapsed_seconds=elapsed,
                   reconnect_ms=dict(p50=latencies[math.ceil(rounds * .5) - 1],
                                     p95=latencies[math.ceil(rounds * .95) - 1], max=latencies[-1]))
    # Include every sample in the peaks. Compare the second and final tenths
    # after warm-up only for long series, as in the local reattachment probe.
    summary["flags"] = []
    for field in ("descriptors", "host_rss_kib"):
        values = [s[field] for s in samples]
        stats = dict(min=min(values), max=max(values))
        if rounds >= 100:
            window = rounds // 10
            first, last = median(values[window:2 * window]), median(values[-window:])
            stats.update(warm_median=first, final_median=last)
            if last > (first + 2 if field == "descriptors" else first * 1.10):
                summary["flags"].append(field)
        summary[field] = stats
    return summary


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Duplicate field")
    return result


def load_report(path):
    if not path.is_file():
        raise ValueError("Expected a regular report file")
    with path.open("rb") as source:
        raw = source.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES:
        raise ValueError("Report exceeds 1 MiB")
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)


def git_output(*args):
    return subprocess.check_output(["git", *args], text=True, timeout=15).strip()


def stamp_report(report, helper, rounds, hold, revision):
    validate(report, stamped=False)
    if str(report["ssh_reconnects"]) != rounds or str(report["hold_seconds"]) != hold:
        raise ValueError("Expected the requested count and hold")
    source = git_output("rev-parse", "HEAD")
    modified = bool(git_output("--no-optional-locks", "status", "--porcelain"))
    if revision != source + ("-modified" if modified else ""):
        raise ValueError("Source revision or working copy state changed during the test")
    stamped = dict(report, source=source, modified_source=modified, helper_sha256=helper,
                   os_version=platform.mac_ver()[0], arch=platform.machine())
    validate(stamped)
    return stamped


if __name__ == "__main__":
    try:
        if len(sys.argv) == 2:
            result = validate(load_report(Path(sys.argv[1])))
        elif len(sys.argv) == 7 and sys.argv[2] == "--stamp":
            result = stamp_report(load_report(Path(sys.argv[1])), *sys.argv[3:])
        else:
            raise ValueError("Usage: check-ssh-reconnects.py REPORT [--stamp HELPER_SHA ROUNDS HOLD REVISION]")
        print(json.dumps(result, indent=2, allow_nan=False))
    except (OSError, ValueError, subprocess.SubprocessError, RecursionError) as error:
        sys.exit(f"Invalid SSH reconnect report: {error}")
