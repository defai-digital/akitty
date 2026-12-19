#!/usr/bin/env python3
"""Check reattachment samples, including reports from earlier private test hosts."""
import json
from pathlib import Path
import runpy
from statistics import median
import sys


recovery = runpy.run_path(str(Path(__file__).with_name("qualify-workspace-recovery.py")))
check_sample = recovery["check_sample"]


def host_memory_summary(samples, window):
    """Keep the optional allocator measurements separate from the RSS budget."""
    summary = {}
    for field in recovery["HOST_MEMORY"]:
        values = [row["detached"]["host_memory"][field] for row in samples]
        item = {"peak": max(values)}
        if window:
            first = median(values[window:2 * window])
            last = median(values[-window:])
            # Anchor the final five windows at the end even if there is
            # a partial tenth. Leave all warm-up samples in the peak.
            tail = values[-5 * window:]
            late = [median(tail[i:i + window]) for i in range(0, len(tail), window)]
            item.update(start_median=first, end_median=last,
                        change_percent=round(100 * (last - first) / first, 3),
                        late_medians=late, late_rises=sum(b > a for a, b in zip(late, late[1:])))
        summary[field] = item
    return summary


def analyze(report):
    rounds, groups, hold = (report[k] for k in ("rounds", "workspaces", "hold_seconds"))
    samples = report["samples"]
    if (any(type(report[key]) is not int for key in ("schema", "rounds", "workspaces", "hold_seconds",
                                                     "verified_shells", "verified_host_mounts"))
            or not 1 <= rounds <= 2000
            or not 1 <= groups <= 8 or not (hold == 0 or 2 <= hold <= 600) or hold * rounds > 259200
            or report["result"] != "pass"
            or report["verified_shells"] != groups * 4 or report["verified_host_mounts"] != rounds * groups * 4
            or not isinstance(samples, list) or len(samples) != rounds):
        raise ValueError("Unexpected workload or incomplete report")
    # Each pair of starters also has eight shells. Check the actual
    # per-workspace counts before applying the common totals and budgets.
    sizes = report.get("starter_pane_counts")
    moves = report["schema"] == 3
    stacks = report["schema"] == 4
    memory = "host_memory_schema" in report
    if memory and (type(report["host_memory_schema"]) is not int or report["host_memory_schema"] != 1):
        raise ValueError("Unsupported host memory counters")
    if stacks:
        layouts = [recovery["stack_layout"](i) for i in range(groups)]
        if json.dumps(report.get("stack_layouts"), sort_keys=True) != json.dumps(layouts, sort_keys=True):
            raise ValueError("Unexpected stack geometry or focus")
    elif "stack_layouts" in report:
        raise ValueError("Unexpected stacked layouts in another workload")
    if moves:
        if (type(report.get("verified_pane_moves")) is not int
                or report["verified_pane_moves"] != groups * (rounds + (rounds + 1) // 2)):
            raise ValueError("Unexpected total pane moves")
    elif "verified_pane_moves" in report:
        raise ValueError("Unexpected pane moves in a fixed layout run")
    if report["schema"] == 1 or moves or stacks:
        if ("starter_pane_counts" in report or type(report.get("panes_per_workspace")) is not int
                or report["panes_per_workspace"] != 4):
            raise ValueError("Expected four panes in each workspace")
    elif (report["schema"] != 2 or "panes_per_workspace" in report or groups % 2
          or not isinstance(sizes, list) or sizes != [3, 5] * (groups // 2)
          or any(type(n) is not int for n in sizes)):
        raise ValueError("Expected pairs of three-shell and five-shell starters")
    previous = None
    for number, row in enumerate(samples, 1):
        check_sample(row, number, groups, hold, previous, clock="elapsed_seconds",
                     moves=moves, stacks=stacks, memory=memory)
        previous = row["detached"]
    elapsed = report["elapsed_seconds"]
    if (samples[0]["ready"]["elapsed_seconds"] != 0 or type(elapsed) not in (float, int)
            or not 0 < previous["elapsed_seconds"] <= elapsed < 1e12):
        raise ValueError("Unexpected time range")
    shutdown = report["end_workspace_seconds"]
    if (not isinstance(shutdown, list) or len(shutdown) != groups
            or any(type(value) not in (float, int) or not 0 < value <= elapsed for value in shutdown)
            or sum(shutdown) > elapsed):
        raise ValueError("Missing or invalid workspace shutdown times")
    before, after = report["daemon_before"], report["daemon_after"]
    for point in (before, after):
        if (not isinstance(point, dict) or set(point) != {"threads", "descriptors", "rss_kib"}
                or any(type(value) is not int or value <= 0 for value in point.values())):
            raise ValueError("Invalid helper cleanup measurement")
    if after["descriptors"] > before["descriptors"] or after["threads"] > before["threads"] + 1:
        raise ValueError("Helper resources did not settle after shutdown")

    # Repeated mounts warm fonts, reusable buffers and AppKit worker pools.
    # Compare the next tenth after warm-up with the last tenth, including all
    # rounds in the reported peaks. Short smoke runs get no stability verdict.
    window = rounds // 10 if rounds >= 100 else 0
    flags = []
    summary = dict(rounds=rounds, window=window, flags=flags)
    if memory:
        summary["host_memory"] = host_memory_summary(samples, window)
        if window:
            for field in ("footprint_bytes", "malloc_in_use_bytes"):
                measured = summary["host_memory"][field]
                if 10 * measured["end_median"] > 11 * measured["start_median"]:
                    flags.append(f"host_memory.{field}")
    if moves:
        summary["pane_moves"] = report["verified_pane_moves"]
    if stacks:
        summary["pane_frames"] = sum(len(tab["panes"]) for row in samples for group in row["stack_frames"]
                                     for tab in group)
    for process in ("host", "helper"):
        stats = {}
        for field in ("rss_kib", "descriptors", "threads"):
            values = [row["detached"][process][field] for row in samples]
            item = dict(peak=max(values))
            if window:
                first, last = median(values[window:2*window]), median(values[-window:])
                budget = {"rss_kib": first / 10, "descriptors": 1, "threads": max(4, first / 10)}
                item.update(start_median=first, end_median=last, change_percent=round(100 * (last - first) / first, 3))
                if last - first > budget[field]:
                    flags.append(f"{process}.{field}")
            stats[field] = item
        if hold:
            # Percent of one logical CPU, integrated over the observed
            # ready-to-mounted intervals. Exclude setup, detach and gaps.
            cpu = sum(row["mounted"][process]["cpu_seconds"] - row["ready"][process]["cpu_seconds"]
                      for row in samples)
            active = sum(row["mounted"]["elapsed_seconds"] - row["ready"]["elapsed_seconds"] for row in samples)
            stats["active_cpu_percent"] = round(cpu * 100 / active, 3)
        summary[process] = stats
    summary["assessment"] = "inspect" if flags else ("within budget" if window else "short run")
    return summary


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: check-remount.py REPORT.json")
    try:
        limit = 16 * 1024 * 1024
        path = Path(sys.argv[1])
        if not path.is_file():
            raise ValueError("Expected a regular report file")
        with path.open("rb") as source:
            raw = source.read(limit + 1)
        if len(raw) > limit:
            raise ValueError("Report exceeds 16 MiB")
        result = analyze(json.loads(raw))
    except (KeyError, OSError, TypeError, ValueError, RuntimeError) as error:
        sys.exit(f"Invalid remount report: {error}")
    print(json.dumps(result, indent=2, allow_nan=False))
    if result["flags"]:
        sys.exit("Detached resource growth needs review")
