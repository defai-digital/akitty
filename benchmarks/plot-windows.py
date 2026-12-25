#!/usr/bin/env python3
"""Rebuild the README's multi-window chart from the published results."""

import json
from html import escape
from pathlib import Path
from statistics import median

RESULTS = Path(__file__).resolve().parent / "results" / "macos-multi-window-2026-12-25-update.json"
ROWS = [
    ("akitty", "standard", "AkiTTY Standard"),
    ("akitty", "ultra", "AkiTTY Ultra"),
    ("ghostty", None, "Ghostty"),
    ("cmux", None, "cmux"),
    ("alacritty", None, "Alacritty"),
    ("kitty", None, "Kitty"),
]
PANELS = [(1, "1 busy window"), (4, "4 busy windows"), (16, "16 busy windows")]
SCALE = 0.42  # points per MiB/s


def rates(record, app, mode, windows):
    runs = [r["mib_per_second"] for r in record["runs"]
            if (r["app"], r["mode"], r["workload"], r["busy_windows"]) == (app, mode, "output", windows)]
    if len(runs) != 5 or max(runs) > 340:
        raise ValueError(f"unexpected runs for {app} {mode} with {windows} windows")
    return runs


def plot():
    record = json.loads(RESULTS.read_bytes())
    host, grid = record["host"], record["configuration"]["grid"]
    print(f'''<svg xmlns="http://www.w3.org/2000/svg" width="1120" height="424" viewBox="0 0 1120 424" role="img" aria-labelledby="title desc">
  <title id="title">Total terminal output with several busy windows, in MiB/s</title>
  <desc id="desc">Six rows per panel for 1, 4 and 16 busy windows. The README table lists the same medians.</desc>
  <style>
    text {{ font-family: Helvetica, Arial, sans-serif; font-size: 16px; fill: #172e43; }}
    .title {{ font-size: 31px; font-weight: 700; }}
    .heading {{ font-size: 21px; font-weight: 700; }}
    .muted, .tick {{ fill: #4b6074; }}
    .tick {{ font-size: 14px; }}
    .number, .highlight {{ font-variant-numeric: tabular-nums; font-weight: 700; }}
    .highlight {{ fill: #006348; }}
  </style>
  <rect width="1120" height="424" fill="white"/>
  <text x="24" y="42" class="title">Total output with several busy windows</text>
  <text x="1096" y="39" class="muted" text-anchor="end">{record["measured_at"][:10]} · UTC</text>
  <text x="24" y="76" class="muted">{escape(host["cpu"])}  ·  macOS {escape(host["macos"])}  ·  Menlo 12 pt  ·  {grid["cols"]} × {grid["rows"]} cells  ·  All windows visible</text>
  <text x="1096" y="76" class="number" text-anchor="end">MiB/s, higher is better</text>''')
    for index, (windows, heading) in enumerate(PANELS):
        print(f'  <g transform="translate({24 + index * 364} 100)">')
        print(f'    <text x="0" y="20" class="heading">{heading}</text>')
        for tick in (0, 100, 200, 300):
            x = 134 + tick * SCALE
            print(f'    <path d="M{x:g} 34v216" stroke="#d9e4ec"/>')
            print(f'    <text x="{x:g}" y="268" text-anchor="middle" class="tick">{tick}</text>')
        for position, (app, mode, label) in enumerate(ROWS):
            runs = rates(record, app, mode, windows)
            rate, ours = median(runs), app == "akitty"
            width = rate * SCALE
            radius = min(4, width / 2)
            name_style = "highlight" if ours else "label"
            print(f'    <g transform="translate(0 {52 + 36 * position})">')
            print(f'      <title>{label} · {heading} · {rate:.1f} MiB/s (runs {min(runs):.1f} to {max(runs):.1f})</title>')
            print(f'      <text x="0" y="6" class="{name_style}">{label}</text>')
            print(f'      <path d="M134 -9h{width - radius:.2f}q{radius:.2f} 0 {radius:.2f} {radius:.2f}v{18 - 2 * radius:.2f}q0 {radius:.2f} {-radius:.2f} {radius:.2f}h{radius - width:.2f}z" fill="{"#007557" if ours else "#8a9bab"}"/>')
            print(f'      <text x="328" y="6" class="{"highlight" if ours else "number"}" text-anchor="end">{rate:.1f}</text>')
            print('    </g>')
        print('  </g>')
    print('''  <text x="24" y="404" class="muted">Medians of five app launches. AkiTTY is an unreleased build after 3.0.3. Standard is its default.</text>
  <text x="1096" y="404" class="muted" text-anchor="end">github.com/defai-digital/akitty#performance</text>
</svg>''')


if __name__ == "__main__":
    plot()
