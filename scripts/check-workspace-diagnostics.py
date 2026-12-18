#!/usr/bin/env python3
"""Read an exported workspace report offline and optionally check its active pane count."""
import argparse
import json
import os
import stat
import sys


LIMIT = 4096
FIELDS = {"schema", "transport", "tabs", "panes", "paneLimit", "displayStates", "softwareFallbacks", "totals"}
STATES = {"notifications": "Live updates", "polling": "Polling", "connecting": "Connecting",
          "stale": "Stale screen", "disconnected": "Disconnected", "failed": "Terminal error", "exited": "Exited"}
COUNTERS = {"notifications", "fallbackTransitions", "timerTicks", "snapshotReplies", "snapshotFailures", "queueRejections"}


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Repeated field")
    return result


def count(value, low, high):
    return type(value) is int and low <= value <= high


def quantity(n, noun):
    return f"{n} {noun}" + ("" if n == 1 else "s")


def analyze(raw, expected=None):
    if len(raw) > LIMIT or (expected is not None and not count(expected, 1, 8)):
        raise ValueError("Out of range")
    try:
        data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    except RecursionError:
        raise ValueError("Too deeply nested") from None
    if not isinstance(data, dict) or data.keys() != FIELDS or not count(data["schema"], 1, 1):
        raise ValueError("Unknown workspace report")
    tabs, panes, limit = data["tabs"], data["panes"], data["paneLimit"]
    states, totals = data["displayStates"], data["totals"]
    if (data["transport"] not in ("local", "ssh") or type(limit) is not int or limit not in (1, 8)
            or not count(panes, 1, limit) or not count(tabs, 1, panes)
            or not count(data["softwareFallbacks"], 0, panes)
            or not isinstance(states, dict) or not set(states).issubset(STATES)
            or not all(count(n, 1, panes) for n in states.values()) or sum(states.values()) != panes
            or not isinstance(totals, dict) or totals.keys() != COUNTERS
            or not all(count(n, 0, 2**64 - 1) for n in totals.values())):
        raise ValueError("Inconsistent workspace report")

    # These are the states at export time. A positive reply count can
    # outlive the underlying connection, even when a pane is still visible.
    active = states.get("notifications", 0) + states.get("polling", 0)
    matches = expected is None or active == panes == expected
    mode = "Local" if data["transport"] == "local" else "SSH"
    lines = [
        f"{mode} at export time. {quantity(tabs, 'tab')}, {quantity(panes, 'pane')} (limit {limit}).",
        "  ".join(f"{label} ({states[key]})" for key, label in STATES.items() if key in states),
        f"Since attach, {quantity(totals['notifications'], 'notification')}, "
        f"{quantity(totals['timerTicks'], 'timer tick')}, {quantity(totals['snapshotReplies'], 'snapshot response')}.",
    ]
    if expected is not None:
        result = "Count and states match" if matches else "Count or states differ"
        lines.append(f"{result}. Expected {quantity(expected, 'pane')} in total, "
                     f"all active. Found {active} active out of {panes}.")
    if limit == 1:
        lines.append("This attachment supports a single pane. Check the helper version before adding panes.")
    if "connecting" in states:
        lines.append("Wait for the initial screen before typing.")
    if any(key in states for key in ("stale", "disconnected", "failed")):
        lines.append("Check the connection and the last command's outcome before repeating any input.")
    if "exited" in states:
        lines.append("An exited shell stays stopped when you reattach.")
    if data["softwareFallbacks"]:
        lines.append(f"Software rendering was active in {quantity(data['softwareFallbacks'], 'pane')}.")
    if any(totals[k] for k in ("fallbackTransitions", "snapshotFailures", "queueRejections")):
        lines.append(f"Since attach, {quantity(totals['fallbackTransitions'], 'change')} to polling, "
                     f"{quantity(totals['snapshotFailures'], 'snapshot failure')}, "
                     f"{quantity(totals['queueRejections'], 'queue rejection')}.")
    lines.append("This file cannot confirm current connectivity, approval or command execution.")
    return matches, lines


class Arguments(argparse.ArgumentParser):
    def error(self, message):
        # Unknown arguments can include part of an unquoted file name.
        self.print_usage(sys.stderr)
        self.exit(2, "Expected one JSON report and an optional active pane count from 1 to 8.\n")


def main():
    parser = Arguments(description=__doc__, allow_abbrev=False)
    parser.add_argument("report", help="JSON from Export Workspace Diagnostics in the Shell menu")
    parser.add_argument("--expect-active", choices=range(1, 9), type=int,
                        help="require exactly this many panes, all using notifications or polling")
    args = parser.parse_args()
    try:
        fd = os.open(args.report, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("Expected a regular file")
            with open(fd, "rb", closefd=False) as report:
                matches, lines = analyze(report.read(LIMIT + 1), args.expect_active)
        finally:
            os.close(fd)
    except OSError:
        print("Cannot open the report. Check the saved file's path and permissions. Choose a regular file directly.",
              file=sys.stderr)
        return 2
    except ValueError:
        print("Unsupported or invalid report. Export a fresh workspace diagnostics file.", file=sys.stderr)
        return 2
    print("\n".join(lines))
    return 0 if matches else 1


if __name__ == "__main__":
    raise SystemExit(main())
