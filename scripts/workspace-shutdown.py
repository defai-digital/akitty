#!/usr/bin/env python3
"""Measure a private Mac workspace daemon between groups of 32 shells and during a final idle period."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import runpy
from statistics import median
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace


HERE = Path(__file__).resolve().parent
retention = runpy.run_path(str(HERE / "workspace-retention.py"))
soak = retention["soak"]
MEASURES = ("rss_kib", "physical_footprint_kib")
CYCLES = (2, 500, 2000)


def idle_offsets(cycles):
    return [0, 1, 3] if cycles == 2 else [0, 1, 10, 30, 60, 120, 300, 900]


def measurement_cycles(cycles):
    return [1, 2] if cycles == 2 else [1, *range(50, cycles + 1, 50)]


def change(first, last, field, interval, flags):
    delta = (last - first) * 100
    label = f"{field}.{interval}"
    if delta > first * 10:
        flags.append(label + ".growth")
    if field == "physical_footprint_kib" and delta > first * 5:
        flags.append(label + ".footprint_review")
    return round(delta / first, 5)


def summarize(rows):
    if len(rows) not in CYCLES or any(
        type(row["cycle"]) is not int or row["cycle"] != number or
        any(type(row[k]) is not int or not 0 < row[k] < 2**40 for k in MEASURES)
        for number, row in enumerate(rows, 1)
    ):
        raise ValueError("Expected consecutive shutdowns with positive memory counters")
    flags, series = [], {}
    for field in MEASURES:
        values = [row[field] for row in rows]
        if len(rows) == 2:
            continue
        blocks = [median(values[i:i+50]) for i in range(0, len(values), 50)]
        groups = []
        for start in range(0, len(blocks), 10):
            # Keep warm-up in the raw series. Compare the last eight medians of each 500 cycles.
            group = blocks[start+2:start+10]
            rises = sum(y > x for x, y in zip(group, group[1:]))
            interval = f"{start * 50 + 1}-{start * 50 + 500}"
            percent = change(group[0], group[-1], field, interval, flags)
            if rises >= 6:
                flags.append(f"{field}.{interval}.trend")
            groups.append(dict(rises=rises, change_percent=percent))
        result = dict(medians=blocks, groups=groups, peak_kib=max(values))
        if len(rows) == 2000:
            first, last = median(values[1000:1100]), median(values[-100:])
            result.update(overall_percent=change(blocks[2], blocks[-1], field, "overall", flags),
                          final_thousand_percent=change(first, last, field, "final_thousand", flags))
        series[field] = result
    return dict(series=series, flags=flags)


def allocator_sample(daemon, cycle):
    # Keep only aggregate numeric fields. Never include a raw process map in a report.
    sample = dict(cycle=cycle, pagesize=os.sysconf("SC_PAGESIZE"))
    try:
        raw = subprocess.check_output(["/usr/bin/vmmap", "-pages", "-summary", str(daemon.pid)],
                                      timeout=25, stderr=subprocess.DEVNULL, text=True)
        zones = [line.split()[1:] for line in raw.splitlines() if line.startswith("TOTAL ") and len(line.split()) == 10]
        # vmmap may append an explanatory note after the eight numeric columns.
        empty = [line.split()[3:11] for line in raw.splitlines() if line.startswith("Malloc Small (empty) ")]
        if (len(zones) != 1 or len(empty) > 1 or (empty and len(empty[0]) != 8)
                or not zones[0][4].isdigit()
                or any(not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?[BKMGT%]?", v)
                       for values in zones + empty for v in values)):
            raise ValueError("Unrecognized vmmap summary")
        sample.update(malloc_zones=zones[0], categories={"Malloc Small (empty)": empty[0]} if empty else {})
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sample["failure"] = type(error).__name__
    return sample


def record(name, row):
    # On interruption, preserve completed measurements without writing a partial report to stdout.
    print(json.dumps([name, row], allow_nan=False), file=sys.stderr, flush=True)


def run(helper, cycles, sample_maps, work):
    reader = retention["build_reader"](work)
    idle, maps = [], []
    identity = None
    checkpoints = measurement_cycles(cycles)

    def measure(daemon):
        nonlocal identity
        identity, counters = retention["counters"](reader, daemon, identity)
        return dict(rss_kib=counters["rss_bytes"] // 1024,
                    physical_footprint_kib=counters["footprint_bytes"] // 1024,
                    descriptors=counters["descriptors"], threads=counters["threads"])

    def observe(daemon, row):
        cycle = row["cycle"]
        record("settled", row)
        if sample_maps and cycle in checkpoints:
            maps.append(allocator_sample(daemon, cycle))
            record("regions", maps[-1])
        if cycle != cycles:
            return
        start = time.monotonic()
        # No new daemon connections or allocator queries while watching it idle.
        for offset in idle_offsets(cycles):
            time.sleep(max(0, start + offset - time.monotonic()))
            point = measure(daemon)
            if soak["daemon_children"](daemon.pid):
                raise RuntimeError("A child survived shutdown")
            idle.append(dict(point, scheduled=offset, seconds=round(time.monotonic() - start, 3)))
            record("idle", idle[-1])

    args = SimpleNamespace(helper=helper, workspaces=8, panes=4, cycles=cycles, seconds=6,
                           interval=.5, reattach_every=3, muse_echo=None, verify_overlap=False, record_cadence=True)
    # Use one counter reader from startup through the end of the idle interval.
    data = soak["run"](args, work, read_resources=measure, observe_shutdown=observe,
                       daemon_env={"PATH": "/bin:/usr/bin"})
    data["daemon_after"] = {key: idle[-1][key] for key in data["daemon_baseline"]}
    data.update(schema="workspace-shutdown-2", cycles=cycles, seconds_per_cycle=args.seconds,
                interval_seconds=args.interval, reattach_every=args.reattach_every,
                maps=maps, idle=idle, elapsed_includes_idle=True, vmmap=sample_maps)
    return data


def check_workers(data):
    """Reconcile completed batches with both aggregate counters before reporting cadence."""
    rows = data["cycle_samples"]
    if data.get("schema", "workspace-shutdown-1") == "workspace-shutdown-1":
        if any("workers" in row for row in rows):
            raise ValueError("Unexpected worker samples in a legacy report")
        return None
    if data["schema"] != "workspace-shutdown-2":
        raise ValueError("Unknown shutdown report format")
    fields = {"workspace", "batches", "reattachments", "ready_ms", "last_send_ms",
              "max_batch_ms", "max_reattach_ms", "max_gap_ms"}
    batches = reattachments = 0
    first = None
    for row in rows:
        workers = row.get("workers")
        if not isinstance(workers, list) or len(workers) != data["workspaces"]:
            raise ValueError("Missing per-workspace shutdown observations")
        for index, worker in enumerate(workers):
            if (not isinstance(worker, dict) or worker.keys() != fields
                    or any(type(v) is not int or not 0 <= v < 2**31 for v in worker.values())
                    or worker["workspace"] != index or not 1 <= worker["batches"] <= 12
                    or worker["reattachments"] != worker["batches"] // data["reattach_every"]
                    or not worker["ready_ms"] <= worker["last_send_ms"] < 1000 * data["seconds_per_cycle"]):
                raise ValueError("Invalid shutdown worker counters or timing")
            batches += worker["batches"]
            reattachments += worker["reattachments"]
            if first is None and worker["batches"] < 12:
                first = dict(cycle=row["cycle"], workspace=index, batches=worker["batches"],
                             reattachments=worker["reattachments"])
    if (data["verified_output_samples"] != batches * data["panes_per_workspace"]
            or data["verified_reattachments"] != reattachments):
        raise ValueError("Shutdown worker counts disagree with totals")
    return first


def review(data):
    cycles = data["cycles"]
    if (type(cycles) is not int or cycles not in CYCLES or data["result"] != "pass" or
            data["elapsed_includes_idle"] is not True or
            (data["workspaces"], data["panes_per_workspace"], data["seconds_per_cycle"],
             data["interval_seconds"], data["reattach_every"]) != (8, 4, 6, .5, 3) or
            len(data["cycle_samples"]) != cycles or
            [row["scheduled"] for row in data["idle"]] != idle_offsets(cycles)):
        raise ValueError("Incomplete shutdown observations")
    histogram = data.get("input_to_snapshot_histogram_upper_ms")
    buckets = {str(bound) for bound in soak["BUCKETS_MS"]} | {"over"}
    if (any(type(data.get(k)) is not int for k in ("verified_output_samples", "verified_reattachments"))
            or not 0 < data["verified_output_samples"] <= 384 * cycles
            or not 0 <= data["verified_reattachments"] <= 32 * cycles
            or not isinstance(histogram, dict) or not histogram.keys() <= buckets
            or any(type(v) is not int or not 0 <= v <= 384 * cycles for v in histogram.values())
            or data["verified_output_samples"] != sum(histogram.values())):
        raise ValueError("Invalid shutdown totals or timing histogram")
    baseline = data.get("daemon_baseline")
    points = data["cycle_samples"] + data["idle"]
    # A malformed initial count could otherwise hide leaked descriptors or threads.
    if any(not isinstance(row, dict) or type(row.get(key)) is not int or not 0 < row[key] < 2**40
           for row in [baseline, *points] for key in (*MEASURES, "threads", "descriptors")):
        raise ValueError("Expected positive resource counters")
    result = summarize(data["cycle_samples"])
    first = check_workers(data)
    if first is not None:
        result["first_shortfall"] = first
    flags = result["flags"]
    if data["verified_output_samples"] != 384 * cycles or data["verified_reattachments"] != 32 * cycles:
        flags.append("cadence")
    if any(row["descriptors"] > baseline["descriptors"] or row["threads"] > baseline["threads"] + 1
           for row in points):
        flags.append("cleanup")
    if cycles != 2:
        for field in MEASURES:
            begin, end = data["idle"][0][field], data["idle"][-1][field]
            result["series"][field]["idle_percent"] = change(begin, end, field, "idle", flags)
    if any(not 0 <= row["seconds"] - row["scheduled"] <= 5 for row in data["idle"]):
        flags.append("idle.timing")
    maps = data["maps"]
    expected = measurement_cycles(cycles) if data["vmmap"] else []
    if [m["cycle"] for m in maps] != expected:
        raise ValueError("Missing allocator samples")
    if any("failure" in m for m in maps):
        flags.append("allocator.unavailable")
    elif len(maps) >= 8:
        counts = [int(m["malloc_zones"][4]) for m in maps]
        if any(sum(y > x for x, y in zip(counts[i:i+7], counts[i+1:i+8])) >= 6
               for i in range(len(counts) - 7)):
            flags.append("allocator.trend")
    result["assessment"] = "inspect" if flags else "smoke only" if cycles == 2 else "no flags"
    return result


def write_report(data):
    data["review"] = review(data)
    print(json.dumps(data, indent=2, allow_nan=False))
    record("review", data["review"])
    if data["review"]["flags"]:
        sys.exit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--cycles", type=int, choices=CYCLES, default=2)
    parser.add_argument("--vmmap", action="store_true", help="sample allocator totals on cycle 1 and every 50 cycles")
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("This diagnostic needs macOS")
    helper = args.helper.resolve(strict=True)
    files = dict(helper=helper, driver=HERE / "workspace-soak.py", observer=Path(__file__),
                 retention=HERE / "workspace-retention.py", counters=HERE.parent / "benchmarks/workspace-retained.c")

    def hashes():
        checks = {}
        for key, path in files.items():
            if not path.is_file() or not 0 < path.stat().st_size <= 128 * 1024 * 1024:
                parser.error(f"Expected a regular {key} file of at most 128 MiB")
            digest = hashlib.sha256()
            with path.open("rb") as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(chunk)
            checks[key + "_sha256"] = digest.hexdigest()
        return checks

    inputs = hashes()
    start = datetime.now(timezone.utc)
    record("start", dict(inputs, start_utc=start.isoformat(), cycles=args.cycles, vmmap=args.vmmap))
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ak-close-") as tmp:
        data = run(helper, args.cycles, args.vmmap, Path(tmp))
    if hashes() != inputs:
        sys.exit("The helper or measurement code changed during the run")
    data.update(inputs, platform=platform.system(), macos=platform.mac_ver()[0], architecture=platform.machine(),
                start_utc=start.isoformat(), end_utc=datetime.now(timezone.utc).isoformat())
    write_report(data)


if __name__ == "__main__":
    main()
