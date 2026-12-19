#!/usr/bin/env python3
"""Compare fixed time windows in a single 32-PTY, 72-hour qualification run."""
import json
from pathlib import Path
import runpy
from statistics import median
import sys


SCRIPTS = Path(__file__).resolve().parent
BLOCK = 6 * 3600
SECONDS = 12 * BLOCK
FIELDS = ("rss_kib", "descriptors", "threads")


def check_windows(data):
    """Recompute shell overlap and counts, including the first detach before the barrier."""
    groups, panes = data["workspaces"], data["panes_per_workspace"]
    every, seconds = data["reattach_every"], data["requested_seconds"]
    elapsed = data["elapsed_seconds"]
    windows = data["workspace_windows"]
    if (any(type(v) is not int for v in (groups, panes, every, seconds))
            or not 1 <= groups <= 32 or not 1 <= panes <= 8 or groups * panes > 32
            or not 1 <= every <= 1000 or not 1 <= seconds <= SECONDS
            or type(elapsed) not in (int, float) or not seconds <= elapsed < 1e12
            or "cycles" in data or data["result"] != "pass"
            or not isinstance(windows, list) or len(windows) != groups):
        raise ValueError("Expected a complete single-cycle shell run")
    fields = {"first_complete_ns", "released_ns", "first_live_send_ns", "final_send_ns",
              "max_send_gap_ns", "rounds", "reattachments"}
    for row in windows:
        if (not isinstance(row, dict) or set(row) != fields
                or any(type(v) is not int or v < 0 for v in row.values())
                or row["rounds"] < 3 or row["reattachments"] != 1 + (row["rounds"] - 2) // every
                or not 0 < row["max_send_gap_ns"] <= (elapsed + .001) * 1e9
                or row["first_live_send_ns"] - row["first_complete_ns"] > row["max_send_gap_ns"]
                or row["final_send_ns"] - row["first_live_send_ns"] > (row["rounds"] - 2) * row["max_send_gap_ns"]
                or row["final_send_ns"] > (elapsed + .001) * 1e9):
            raise ValueError("Invalid per-workspace observation window")
    overlap = runpy.run_path(str(SCRIPTS / "workspace-soak.py"))["overlap_report"](windows, groups, seconds)
    counts = dict(verified_reattachments=sum(row["reattachments"] for row in windows),
                  verified_output_samples=panes * sum(row["rounds"] for row in windows),
                  verified_overlap_ns=overlap["verified_overlap_ns"])
    if (windows != overlap["workspace_windows"]
            or any(type(data[k]) is not int or data[k] != v for k, v in counts.items())):
        raise ValueError("Inconsistent overlap or sample counts")


def summarize(points, period, label, flags, *, mounted_time=False):
    """Keep the first day visible. Compare hours 24–30 to hours 66–72."""
    blocks = [[] for _ in range(12)]
    previous = None
    gaps = []
    for index, (seconds, sample) in enumerate(points):
        if (type(seconds) not in (float, int) or not 0 <= seconds < 1e12
                or previous is not None and seconds <= previous
                or any(type(sample[k]) is not int or sample[k] <= 0 for k in FIELDS)):
            raise ValueError("Invalid or out-of-order resource samples")
        gaps.append(seconds - (previous or 0))
        previous = seconds
        # A remount consumes time between successive holds. Use the requested
        # hold time to include every round, and elapsed time to detect stalls.
        offset = index * period if mounted_time else seconds
        if offset < SECONDS:
            blocks[int(offset // BLOCK)].append(sample)
    if any(not block for block in blocks):
        raise ValueError("Missing a six-hour resource window")
    gaps.append(max(0, SECONDS - previous))
    if max(gaps) > 3 * period or any(len(block) * period < .9 * BLOCK for block in blocks):
        flags.append(f"{label}.coverage")
    summary = dict(counts=[len(block) for block in blocks], largest_gap_seconds=round(max(gaps), 3))
    for field in FIELDS:
        values = [median(row[field] for row in block) for block in blocks]
        start, end = values[4], values[-1]
        increases = sum(b > a for a, b in zip(values[4:], values[5:]))
        change = (end - start) * 100 / start
        threshold = 10 if field == "rss_kib" else 0
        if change > threshold:
            flags.append(f"{label}.{field}.growth")
        if increases >= 6:
            flags.append(f"{label}.{field}.trend")
        summary[field] = dict(medians=values, increases=increases, change_percent=round(change, 3))
    return summary


def flagged_sections(result):
    # The round comparison can catch growth that stopped before hour 24.
    sections = ["flags"] if result["flags"] else []
    if result.get("remount", {}).get("flags"):
        sections.append("remount.flags")
    return sections


def analyze(data):
    flags = []
    result = dict(block_hours=6, flags=flags)
    if "workspace_windows" in data:
        check_windows(data)
        interval = data["interval_seconds"]
        buckets = data["input_to_snapshot_histogram_upper_ms"]
        if (data["workspaces"] * data["panes_per_workspace"] != 32 or data["requested_seconds"] != SECONDS
                or type(interval) not in (float, int) or not .25 <= interval <= 15
                or any(type(n) is not int or n <= 0 for n in buckets.values())
                or sum(buckets.values()) != data["verified_output_samples"]):
            raise ValueError("Expected 32 shells and a full 72 hours of common observations")
        result["max_send_gap_ns"] = max(row["max_send_gap_ns"] for row in data["workspace_windows"])
        result["max_startup_wait_ns"] = max(row["first_live_send_ns"] - row["first_complete_ns"]
                                            for row in data["workspace_windows"])
        if result["max_send_gap_ns"] > 5 * interval * 1e9:
            # The writer includes the initial barrier. The aggregate cannot
            # tell us whether there was a second, later gap of similar size.
            flags.append("shell.send_gap_including_setup")
        before = data["daemon_baseline"]
        samples = data["daemon_samples"]
        if (not samples or samples[0] != {"seconds": 0, **before}
                or samples[-1]["seconds"] > data["elapsed_seconds"] + .01
                or any(max(row[k] for row in samples) > data["daemon_peak"][k] for k in FIELDS)):
            raise ValueError("Inconsistent shell daemon samples")
        result["daemon"] = summarize(((s["seconds"], s) for s in samples[1:]), 30, "daemon", flags)
    else:
        result["remount"] = runpy.run_path(str(SCRIPTS / "check-remount.py"))["analyze"](data)
        hold = data["hold_seconds"]
        if data["verified_shells"] != 32 or data["rounds"] * hold != SECONDS:
            raise ValueError("Expected 32 shells and 72 hours of mounted time")
        before = data["daemon_before"]
        for phase in ("mounted", "detached"):
            for process in ("host", "helper"):
                label = f"{phase}.{process}"
                points = ((s[phase]["elapsed_seconds"], s[phase][process]) for s in data["samples"])
                result[label] = summarize(points, hold, label, flags, mounted_time=True)
    after = data["daemon_after"]
    for point in (before, after):
        if set(point) != set(FIELDS) or any(type(point[k]) is not int or point[k] < 1 for k in FIELDS):
            raise ValueError("Invalid final daemon resources")
    result["cleanup"] = dict(before=before, after=after)
    if after["descriptors"] > before["descriptors"]:
        flags.append("cleanup.descriptors")
    # The first child reserves a single process-wide reaper for daemon life.
    if after["threads"] > max(2, before["threads"]):
        flags.append("cleanup.threads")
    result["assessment"] = "inspect" if flagged_sections(result) else "within budget"
    return result


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: check-workspace-duration.py REPORT.json")
    try:
        path = Path(sys.argv[1])
        if not path.is_file():
            raise ValueError("Expected a regular report file")
        limit = 16 * 1024 * 1024
        with path.open("rb") as f:
            raw = f.read(limit + 1)
        if len(raw) > limit:
            raise ValueError("Report exceeds 16 MiB")
        result = analyze(json.loads(raw))
    except (IndexError, KeyError, OSError, TypeError, ValueError, RuntimeError) as error:
        sys.exit(f"Invalid duration report: {error}")
    print(json.dumps(result, indent=2, allow_nan=False))
    if sections := flagged_sections(result):
        sys.exit("Review the observations in " + " and ".join(sections))
