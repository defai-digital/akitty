#!/usr/bin/env python3
"""Compare paired hidden workspace runs, including the compact published samples."""
import argparse
from datetime import datetime, timedelta
import json
from pathlib import Path
import runpy
from statistics import median

resources = runpy.run_path(str(Path(__file__).with_name("check-workspace-resources.py")))
validate_report = resources["validate_report"]
ROLES = ["baseline", "candidate"]
PHASES = ("idle", "active")
FIELDS = ("cpu_percent", "footprint_mib", "rss_mib", "snapshots_per_second_per_pane")
COUNTERS = ("cpu_seconds", "footprint_bytes", "rss_bytes")


def columns(schema):
    names = ["host", "daemon", "relays"] + (["producers"] if schema == 2 else [])
    return ["seconds", "advancing", "snapshots"] + [f"{p}.{k}" for p in names for k in COUNTERS]


def unpack(row, keys):
    if not isinstance(row, list) or len(row) != len(keys):
        raise ValueError("Invalid compact resource sample")
    sample = {}
    for key, value in zip(keys, row):
        group, _, field = key.partition(".")
        if field:
            sample.setdefault(group, {})[field] = value
        else:
            sample[key] = value
    return sample


def clock(value):
    if not isinstance(value, str) or len(value) > 40:
        raise ValueError("Missing sample time")
    stamp = datetime.fromisoformat(value)
    if stamp.utcoffset() != timedelta():
        raise ValueError("Expected UTC sample times")
    return stamp


def expand(record, data, schema):
    report = record.copy()
    if "sample_columns" in data:
        keys = columns(schema)
        if data["sample_columns"] != keys:
            raise ValueError("Unexpected sample columns")
        for phase in PHASES:
            rows = report.get(phase)
            if not isinstance(rows, list) or len(rows) > 101:
                raise ValueError("Invalid phase")
            report[phase] = [unpack(row, keys) for row in rows]
    return report


def compare(data, *, allow_interrupted=False):
    if (not isinstance(data, dict) or type(data.get("schema")) is not int or data["schema"] != 1
            or not isinstance(data.get("pairs"), list) or len(data["pairs"]) > 96):
        raise ValueError("Expected a resource report with at most 96 pairs")
    pairs = data["pairs"]
    interrupted = "interruption" in data
    if interrupted and not allow_interrupted:
        raise ValueError("Interrupted trial. Use --include-interrupted for exploratory results only")
    if not pairs and not interrupted:
        raise ValueError("No complete pairs")
    if any(not isinstance(item, dict) or type(item.get("pair")) is not int or type(item.get("panes")) is not int
           or item["panes"] not in (1, 8, 32) for item in pairs):
        raise ValueError("Invalid pair index or pane count")
    plan = data.get("plan")
    if "plan" in data:
        if (not isinstance(plan, dict) or type(plan.get("rounds")) is not int or not 1 <= plan["rounds"] <= 32
                or type(plan.get("seconds")) is not int or not 3 <= plan["seconds"] <= 100
                or not isinstance(plan.get("sizes"), list) or not 1 <= len(plan["sizes"]) <= 3
                or any(type(n) is not int or n not in (1, 8, 32) for n in plan["sizes"])):
            raise ValueError("Invalid resource measurement plan")
        sizes = plan["sizes"]
        expected = plan["rounds"] * len(sizes)
        if (interrupted and len(pairs) >= expected) or (not interrupted and len(pairs) != expected):
            raise ValueError(f"Expected {expected} complete pairs, found {len(pairs)}. Check the run logs")
    else:
        # Earlier runners did not record the intended number of rounds.
        sizes = [item["panes"] for item in pairs if item["pair"] == 1]
    if not sizes or len(set(sizes)) != len(sizes) or len(pairs) > len(sizes) * 32:
        raise ValueError("Incomplete or duplicated pane counts")
    rounds, offset = divmod(len(pairs), len(sizes))
    trials = list(pairs)
    if interrupted:
        failure = data["interruption"]
        order = ROLES if rounds % 2 == 0 else ROLES[::-1]
        if (not isinstance(failure, dict) or type(failure.get("pair")) is not int or failure["pair"] != rounds + 1
                or type(failure.get("panes")) is not int or failure["panes"] != sizes[offset if rounds % 2 == 0 else -1 - offset]
                or failure.get("role") not in order or rounds >= 32
                or ("preceding" in failure) != (failure["role"] == order[1])
                or not isinstance(failure.get("reason"), str) or not 1 <= len(failure["reason"]) <= 512):
            raise ValueError("Interruption does not follow the last completed pair")
        if "partial_endpoints" in failure:
            partial = failure["partial_endpoints"]
            if (not isinstance(partial, dict) or plan is None
                    or set(partial) != {"scope", "panes", "seconds", "idle", "active"}
                    or partial["scope"] != "incomplete-hidden-workspace-resources"
                    or type(partial["panes"]) is not int or partial["panes"] != failure["panes"]
                    or type(partial["seconds"]) is not int or partial["seconds"] != plan["seconds"]):
                raise ValueError("Invalid partial workload")
            # Never summarize a truncated interval, even when both phases
            # reached their last sample before client shutdown failed.
            resources["validate_endpoints"](expand(partial, data, 2), resources["APPLICATION"] + ("producers",),
                                             partial=True)
        if "preceding" in failure:
            # Validate the lone successful trial against the same clocks,
            # process identities and workload as every completed pair.
            trials.append(dict(pair=rounds + 1, panes=failure["panes"], order=order[:1],
                               **{order[0]: failure["preceding"]}))
    elif offset:
        raise ValueError("Incomplete round")
    results = {n: [] for n in sizes}
    fixed = {}
    last = None
    for index, item in enumerate(trials):
        number, offset = divmod(index, len(sizes))
        order = ROLES if number % 2 == 0 else ROLES[::-1]
        if index == len(pairs):
            order = order[:1]
        panes = sizes[offset if number % 2 == 0 else -1 - offset]
        if item["pair"] != number + 1 or item.get("order") != order or item["panes"] != panes:
            raise ValueError("Inconsistent pair, pane count or execution order")
        stats = {}
        for role in order:
            trial = item.get(role)
            if not isinstance(trial, dict) or not isinstance(trial.get("report"), dict):
                raise ValueError("Incomplete pair")
            start, end = clock(trial.get("start")), clock(trial.get("end"))
            if end <= start or (last is not None and start < last):
                raise ValueError("Overlapping or reversed measurement times")
            last = end
            report = expand(trial["report"], data, trial["report"].get("schema"))
            stats[role] = validate_report(report)
            if (report["panes"] != panes or report["panes_per_workspace"] != 1
                    or (plan is not None and report["seconds"] != plan["seconds"])
                    or (end - start).total_seconds() < 2 * report["seconds"] + report["warmup_seconds"]):
                raise ValueError("Inconsistent workload or duration")
            transport = bool(report["notification_streams"]), bool(report.get("direct_notifications", 0))
            if fixed.setdefault((role, "transport"), transport) != transport:
                raise ValueError("Notification transport changed across pairs")
            for key in ("schema", "seconds", "os", "grid", "producer_sha256", "helper_sha256", "probe_sha256"):
                identity = (role if key in ("helper_sha256", "probe_sha256") else "shared", key)
                if fixed.setdefault(identity, report[key]) != report[key]:
                    raise ValueError(f"Changing {key} across pairs")
        if len(order) == 2:
            results[panes].append(stats)
    if interrupted:
        failed_at = clock(failure.get("start"))
        if last is not None and failed_at < last:
            raise ValueError("Interruption overlaps a completed trial")
    return {panes: {phase: summarize(rows, phase) for phase in PHASES} for panes, rows in results.items() if rows}


def summarize(rows, phase):
    result = {}
    for field in FIELDS:
        before, after = ([row[role][phase][field] for row in rows] for role in ROLES)
        # A zero denominator makes the relative series undefined. Preserve all
        # absolute observations and never choose a more convenient subset.
        changes = [100 * (b / a - 1) for a, b in zip(before, after)] if all(before) else []
        result[field] = dict(pairs=len(rows), baseline=median(before), candidate=median(after),
                             median_change_percent=median(changes) if changes else None,
                             range_percent=[min(changes), max(changes)] if changes else None)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("--include-interrupted", action="store_true",
                        help="Summarize the completed pairs in a separately identified interrupted attempt")
    args = parser.parse_args()
    try:
        if args.report.stat().st_size > 32 * 1024 * 1024:
            raise ValueError("Paired report exceeds 32 MiB")
        data = json.loads(args.report.read_bytes())
        result = compare(data, allow_interrupted=args.include_interrupted)
        if "interruption" in data:
            failed = data["interruption"]
            summary = {key: failed[key] for key in ("pair", "panes", "role", "start", "reason")}
            if "preceding" in failed:
                summary["preceding"] = {key: failed["preceding"][key] for key in ("start", "end")}
            if "partial_endpoints" in failed:
                summary["excluded_endpoints"] = {phase: len(failed["partial_endpoints"][phase]) for phase in PHASES}
            result = {"interruption": summary, "completed_pairs": result}
        print(json.dumps(result, indent=2, sort_keys=True, allow_nan=False))
    except (OSError, ValueError, OverflowError, RecursionError) as error:
        raise SystemExit(str(error))
