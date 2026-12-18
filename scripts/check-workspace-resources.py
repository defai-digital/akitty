#!/usr/bin/env python3
"""Validate raw hidden-workspace probes and summarize measured resource use."""
import json
import math
from pathlib import Path
import re
from statistics import median
import sys


APPLICATION = ("host", "daemon", "relays")


def number(value):
    return type(value) in (float, int) and 0 <= value < 1e12 and math.isfinite(value)


def validate_report(report):
    fields = ("schema", "panes", "panes_per_workspace", "relays", "notification_streams",
              "lines_per_pane", "warmup_seconds", "seconds")
    if not isinstance(report, dict) or any(type(report.get(k)) is not int for k in fields):
        raise ValueError("Incomplete workspace resource report")
    panes, group, seconds = (report[k] for k in ("panes", "panes_per_workspace", "seconds"))
    streams = report["notification_streams"]
    direct = report.get("direct_notifications", 0)
    grid = report.get("grid")
    if (report["schema"] not in (1, 2) or report.get("scope") != "hidden-workspace-resources"
            or not 3 <= seconds <= 100 or panes not in (1, 8, 32) or group not in (1, 8) or group > panes
            or streams not in (0, panes) or (group > 1 and not streams)
            or (report["schema"] == 2 and "direct_notifications" not in report)
            or type(direct) is not int or direct not in (0, streams) or report["relays"] != panes // group + streams - direct
            or report["warmup_seconds"] != 10 or report["lines_per_pane"] != (seconds + 12) * 80
            or not isinstance(grid, list) or len(grid) != 2 or any(type(n) is not int for n in grid)
            or not 32 < grid[0] <= 4096 or not 2 < grid[1] <= 4096
            or not isinstance(report.get("os"), str) or not 1 <= len(report["os"]) <= 200):
        raise ValueError("Invalid workspace workload or process counts")
    for key in ("probe_sha256", "helper_sha256", "producer_sha256"):
        value = report.get(key)
        if not isinstance(value, str) or not re.fullmatch("[0-9a-f]{64}", value):
            raise ValueError("Missing executable digest")

    # Schema 1 was collected before measuring client overhead separately.
    processes = APPLICATION + (("producers",) if report["schema"] == 2 else ())
    validate_endpoints(report, processes)
    return summarize(report, processes)


def validate_endpoints(report, processes, *, partial=False):
    panes, seconds = report["panes"], report["seconds"]
    previous_cpu = {p: 0 for p in processes}
    snapshots = 0
    for phase in ("idle", "active"):
        rows = report.get(phase)
        if not isinstance(rows, list) or len(rows) > seconds + 1:
            raise ValueError("Invalid resource phase")
        if partial:
            if not report["idle"] or (phase == "active" and rows and len(report["idle"]) != seconds + 1):
                raise ValueError("Incomplete endpoints must be a prefix of the workload")
        elif len(rows) != seconds + 1:
            raise ValueError("Each one-second interval needs both endpoints")
        previous = -1
        for i, sample in enumerate(rows):
            if (not isinstance(sample, dict) or set(sample) != {"seconds", "advancing", "snapshots", *processes}
                    or not number(sample.get("seconds"))
                    or sample["seconds"] <= previous or abs(sample["seconds"] - i) > 0.5
                    or type(sample.get("advancing")) is not int
                    or sample["advancing"] != (panes if phase == "active" and i else 0)
                    or type(sample.get("snapshots")) is not int or sample["snapshots"] < snapshots
                    or (phase == "active" and i and sample["snapshots"] == snapshots)):
                raise ValueError("Invalid cadence, pane progress or snapshot counter")
            previous, snapshots = sample["seconds"], sample["snapshots"]
            for name in processes:
                data = sample.get(name)
                if (not isinstance(data, dict) or not number(data.get("cpu_seconds"))
                        or data["cpu_seconds"] < previous_cpu[name]
                        or any(type(data.get(k)) is not int or not 0 < data[k] < 2**60
                               for k in ("rss_bytes", "footprint_bytes"))):
                    raise ValueError(f"Invalid {name} process counters")
                previous_cpu[name] = data["cpu_seconds"]


def summarize(report, processes):
    summary = {}
    panes = report["panes"]
    for phase in ("idle", "active"):
        rows = report[phase]
        first, last = rows[0], rows[-1]
        duration = last["seconds"] - first["seconds"]
        cpu = {p: 100 * (last[p]["cpu_seconds"] - first[p]["cpu_seconds"]) / duration for p in processes}
        summary[phase] = {
            "cpu_percent": sum(cpu[p] for p in APPLICATION),
            "cpu_by_process": cpu,
            "snapshots_per_second_per_pane": (last["snapshots"] - first["snapshots"]) / (duration * panes),
        }
        for name in ("rss", "footprint"):
            key = name + "_bytes"
            summary[phase][name + "_mib"] = median(sum(r[p][key] for p in APPLICATION) for r in rows) / 2**20
            if "producers" in processes:
                summary[phase]["producer_" + name + "_mib"] = median(r["producers"][key] for r in rows) / 2**20
    return summary


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: check-workspace-resources.py REPORT.json")
    try:
        path = Path(sys.argv[1])
        if path.stat().st_size > 512 * 1024:
            raise ValueError("Resource report exceeds 512 KiB")
        print(json.dumps(validate_report(json.loads(path.read_bytes())), indent=2, sort_keys=True))
    except (OSError, ValueError, OverflowError) as error:
        raise SystemExit(str(error))
