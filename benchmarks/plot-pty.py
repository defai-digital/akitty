#!/usr/bin/env python3
"""Rebuild the README's PTY chart from the two published timing blocks."""

import json
import random
from datetime import date
from html import escape
from pathlib import Path
from statistics import median, quantiles


RESULTS = Path(__file__).resolve().parent / "results"
RELEASE = "v2.7.2"
DATE = "2026-12-16"
APPS = {
    "akitty": ("AkiTTY", "#007557"),
    "ghostty": ("Ghostty", "#a45b11"),
    "cmux": ("cmux", "#7350a1"),
    "alacritty": ("Alacritty", "#42677c"),
    "kitty": ("Kitty", "#805365"),
}
WORKLOADS = {"ascii": "ASCII", "ansi": "ANSI color", "cjk": "CJK and combining text", "long-lines": "Long lines"}


def read_results():
    first, repeat = [
        json.loads((RESULTS / f"macos-pty-throughput-{RELEASE}-{DATE}{suffix}.json").read_bytes())
        for suffix in ("", "-repeat")
    ]
    apps = first["apps"]
    if apps.keys() != APPS.keys() or apps != repeat["apps"] or first["host"] != repeat["host"]:
        raise ValueError("expected matching apps and host in both timing blocks")
    release = apps["akitty"]
    stamp = release["build_stamp"]
    if (release["release_tag"] != RELEASE or release["version"] != RELEASE.removeprefix("v")
            or stamp["version"] != release["version"] or stamp["build"] != release["bundle_build"]):
        raise ValueError(f"expected the {RELEASE} release")
    expected = {(key, pos) for key in APPS for pos in range(1, len(APPS) + 1)}
    for block in (first, repeat):
        config = block["configuration"]
        if (not block["measured_at"].startswith(DATE) or config["font"] != "Menlo"
                or config["grid"] != {"cols": 98, "rows": 25}
                or config["app_settings"]["akitty"]["scrollback"] != 0
                or any(config["app_settings"][app]["font_pt"] != 12 for app in APPS)):
            raise ValueError("unexpected chart settings")
        actual = [(run["app"], run["position"]) for run in block["runs"]]
        if len(actual) != len(expected) or set(actual) != expected:
            raise ValueError("expected each app once per launch position in each block")
    order = first["configuration"]["app_order_per_round"]
    if repeat["configuration"]["app_order_per_round"] != [row[::-1] for row in reversed(order)]:
        raise ValueError("expected a second block with reversed launch order")
    labels = {key: name + " " + apps[key]["release_tag"].removeprefix("v") for key, (name, _) in APPS.items()}
    rows = {}
    for key in APPS:
        for workload in WORKLOADS:
            fixture = first["workloads"][workload]
            times = []
            for block in (first, repeat):
                runs = [r for r in block["runs"] if r["app"] == key]
                for run in runs:
                    row = run["timings"][workload]
                    if (row["payload_sha256"] != fixture["payload_sha256"] or row["bytes"] != fixture["payload_bytes"]
                            or len(row["elapsed_ns"]) != block["configuration"]["samples_per_launch_and_workload"]
                            or min(row["elapsed_ns"]) <= 0):
                        raise ValueError(f"unexpected payload or sample count for {key} / {workload}")
                    times.extend(row["elapsed_ns"])
            scale = fixture["payload_bytes"] * 1e9 / 2**20
            rows[key, workload] = ([scale / ns for ns in times], scale / median(times))
    return apps, labels, rows, first["host"]


def plot():
    apps, labels, rows, host = read_results()
    samples = len(rows["akitty", "ascii"][0])
    measured = date.fromisoformat(DATE)
    month = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()[measured.month - 1]
    # Five rows per panel. Tick labels sit below the last row; the second panel follows.
    tick_y = 236
    panel_pitch = 267
    rule_y = 99 + panel_pitch + tick_y + 22
    legend_y = rule_y + 26
    builds_y = legend_y + 41
    note_y = builds_y + 26
    height = note_y + 21
    print(f'''<svg xmlns="http://www.w3.org/2000/svg" width="1120" height="{height}" viewBox="0 0 1120 {height}" role="img" aria-labelledby="title desc">
  <title id="title">Terminal output throughput in MiB/s</title>''')
    print('  <desc id="desc">' + escape(", ".join(labels.values())) +
          f'. Each panel shows {samples} transfers per app. The README table lists the rates at median elapsed time.</desc>')
    print(f"""  <style>
    text {{ font-family: Helvetica, Arial, sans-serif; font-size: 16px; fill: #172e43; }}
    .title {{ font-size: 31px; font-weight: 700; }}
    .heading {{ font-size: 21px; font-weight: 700; }}
    .muted, .tick {{ fill: #4b6074; }}
    .tick {{ font-size: 14px; }}
    .number, .highlight {{ font-variant-numeric: tabular-nums; font-weight: 700; }}
    .highlight {{ fill: #006348; }}
  </style>
  <rect width="1120" height="{height}" fill="white"/>
  <text x="24" y="42" class="title">Terminal output throughput</text>
  <text x="1096" y="39" class="muted" text-anchor="end">{measured.day} {month} {measured.year} · UTC</text>
  <text x="24" y="76" class="muted">{escape(host["cpu"])}  ·  macOS {escape(host["macos"])}  ·  Menlo 12 pt  ·  98 × 25 cells  ·  Hidden windows  ·  Zero scrollback</text>
  <text x="1096" y="76" class="number" text-anchor="end">Higher is better</text>""")
    # The small vertical offsets separate overlapping observations. Only x encodes throughput.
    jitter = random.Random(int(apps["akitty"]["bundle_build"]))
    for index, (workload, heading) in enumerate(WORKLOADS.items()):
        print(f'  <g transform="translate({24 + index % 2 * 548} {99 + index // 2 * panel_pitch})">')
        print(f'    <text x="0" y="20" class="heading">{heading}</text>')
        print('    <text x="524" y="20" class="muted" text-anchor="end">MiB/s</text>')
        print('    <rect x="0" y="35" width="524" height="34" rx="5" fill="#e2f5eb"/>')
        for tick in range(0, 401, 100):
            x = 158 + tick * 0.70
            print(f'    <path d="M{x:g} 32v188" stroke="#d9e4ec"/>')
            print(f'    <text x="{x:g}" y="{tick_y}" text-anchor="middle" class="tick">{tick}</text>')
        for position, (key, (_, color)) in enumerate(APPS.items()):
            values, rate = rows[key, workload]
            if min(values) < 0 or max(values) > 430:
                raise ValueError("a sample falls outside the chart")
            q1, _, q3 = quantiles(values, method="inclusive")
            label = escape(labels[key])
            print(f'    <g transform="translate(0 {52 + 36 * position})">')
            print(f'      <title>{label} · {heading} · {rate:.2f} MiB/s</title>')
            print(f'      <text x="8" y="6" class="{"highlight" if not position else "label"}">{label}</text>')
            print(f'      <text x="516" y="6" class="{"highlight" if not position else "number"}" text-anchor="end">{rate:.1f}</text>')
            print(f'      <g transform="translate(158 0)" stroke="{color}" stroke-linecap="round">')
            print(f'        <path d="M{min(values)*.7:.2f} 0H{max(values)*.7:.2f}" stroke-width="1.6" opacity=".55"/>')
            print(f'        <g fill="{color}" stroke="none" fill-opacity=".35">')
            for speed in values:
                print(f'          <circle cx="{speed*.7:.2f}" cy="{jitter.uniform(-8,8):.2f}" r="1.5"/>')
            print('        </g>')
            print(f'        <path d="M{q1*.7:.2f} 0H{q3*.7:.2f}" stroke-width="8"/>')
            print(f'        <circle cx="{rate*.7:.2f}" cy="0" r="5" fill="white" stroke-width="2.5"/>')
            print('      </g>\n    </g>')
        print('  </g>')
    print(f"""  <path d="M24 {rule_y}H1096" stroke="#d9e4ec"/>
  <g transform="translate(24 {legend_y})">
    <g fill="#42677c"><circle cx="4" cy="-2" r="2"/><circle cx="11" cy="3" r="2"/><circle cx="17" cy="-4" r="2"/></g>
    <text x="30" y="5">{samples} transfers per row</text>
    <path d="M252 0h30" stroke="#668198" stroke-width="2"/>
    <text x="295" y="5">Full range</text>
    <path d="M451 0h24" stroke="#42677c" stroke-width="8" stroke-linecap="round"/>
    <text x="492" y="5">Middle 50%</text>
    <circle cx="674" cy="0" r="5" stroke="#42677c" stroke-width="2.5" fill="white"/>
    <text x="690" y="5">Throughput at the median elapsed time</text>
  </g>""")
    builds = "  ·  ".join(f'{labels[k]} ({apps[k]["bundle_build"]})' for k in APPS if k != "cmux")
    print(f'  <text x="24" y="{builds_y}" class="muted">Builds  ·  {escape(builds)}</text>')
    cmux = apps["cmux"]
    note = f'cmux release {cmux["release_tag"]} reports version {cmux["version"]} (build {cmux["bundle_build"]}).'
    print(f'  <text x="24" y="{note_y}" class="muted">{escape(note)}</text>')
    print(f'  <text x="1096" y="{note_y}" class="muted" text-anchor="end">github.com/defai-digital/akitty#performance</text>')
    print('</svg>')


if __name__ == "__main__":
    plot()
