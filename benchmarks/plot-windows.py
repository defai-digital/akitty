#!/usr/bin/env python3
"""Rebuild the README's multi-window chart from the published results."""

import json
from html import escape
from pathlib import Path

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
COLORS = {
    "akitty": "#007557",
    "ghostty": "#a45b11",
    "cmux": "#7350a1",
    "alacritty": "#42677c",
    "kitty": "#805365",
}
SCALE = 0.42  # points per MiB/s


def rates(record, app, mode, windows):
    runs = [r["mib_per_second"] for r in record["runs"]
            if (r["app"], r["mode"], r["workload"], r["busy_windows"]) == (app, mode, "output", windows)]
    if len(runs) != 5 or max(runs) > 340:
        raise ValueError(f"unexpected runs for {app} {mode} with {windows} windows")
    return sorted(runs)


def plot():
    record = json.loads(RESULTS.read_bytes())
    host, grid = record["host"], record["configuration"]["grid"]
    print(f'''<svg xmlns="http://www.w3.org/2000/svg" width="1120" height="486" viewBox="0 0 1120 486" role="img" aria-labelledby="title desc">
  <title id="title">Total terminal output with several busy windows, in MiB/s</title>
  <desc id="desc">Each row shows five launches with 1, 4 or 16 busy windows. Rings and numbers show median total throughput. The README table lists the same medians.</desc>
  <style>
    text {{ font-family: Helvetica, Arial, sans-serif; font-size: 16px; fill: #172e43; }}
    .title {{ font-size: 31px; font-weight: 700; }}
    .heading {{ font-size: 21px; font-weight: 700; }}
    .muted, .tick {{ fill: #4b6074; }}
    .tick {{ font-size: 14px; }}
    .number, .highlight {{ font-variant-numeric: tabular-nums; font-weight: 700; }}
    .highlight {{ fill: #006348; }}
  </style>
  <rect width="1120" height="486" fill="white"/>
  <text x="24" y="42" class="title">Total output with several busy windows</text>
  <text x="1096" y="39" class="muted" text-anchor="end">{record["measured_at"][:10]} · UTC</text>
  <text x="24" y="76" class="muted">{escape(host["cpu"])}  ·  macOS {escape(host["macos"])}  ·  Menlo 12 pt  ·  {grid["cols"]} × {grid["rows"]} cells  ·  All windows visible</text>
  <text x="1096" y="76" class="number" text-anchor="end">MiB/s, higher is better</text>''')
    for index, (windows, heading) in enumerate(PANELS):
        print(f'  <g transform="translate({24 + index * 364} 100)">')
        print(f'    <text x="0" y="20" class="heading">{heading}</text>')
        print('    <rect x="-6" y="35" width="342" height="70" rx="5" fill="#e2f5eb"/>')
        for tick in (0, 100, 200, 300):
            x = 134 + tick * SCALE
            print(f'    <path d="M{x:g} 34v216" stroke="#d9e4ec"/>')
            print(f'    <text x="{x:g}" y="268" text-anchor="middle" class="tick">{tick}</text>')
        for position, (app, mode, label) in enumerate(ROWS):
            runs = rates(record, app, mode, windows)
            # With five launches the inclusive quartiles are observed rates.
            low, q1, rate, q3, high = runs
            ours = app == "akitty"
            color = COLORS[app]
            name_style = "highlight" if ours else "label"
            print(f'    <g transform="translate(0 {52 + 36 * position})">')
            print(f'      <title>{label} · {heading} · {rate:.1f} MiB/s (runs {low:.1f} to {high:.1f})</title>')
            print(f'      <text x="0" y="6" class="{name_style}">{label}</text>')
            print(f'      <g transform="translate(134 0)" stroke="{color}" stroke-linecap="round">')
            print(f'        <path d="M{low * SCALE:.2f} 0H{high * SCALE:.2f}" stroke-width="1.6" opacity=".55"/>')
            print(f'        <path d="M{q1 * SCALE:.2f} 0H{q3 * SCALE:.2f}" stroke-width="8"/>')
            print(f'        <circle cx="{rate * SCALE:.2f}" cy="0" r="5" fill="white" stroke-width="2.5"/>')
            # Stagger close samples vertically, keeping the median inside its ring.
            for speed, y in zip(runs, (-12, 8, 0, -8, 12)):
                print(f'        <circle cx="{speed * SCALE:.2f}" cy="{y}" r="1.75" fill="{color}" stroke="none"/>')
            print('      </g>')
            print(f'      <text x="328" y="6" class="{"highlight" if ours else "number"}" text-anchor="end">{rate:.1f}</text>')
            print('    </g>')
        print('  </g>')
    print('''  <path d="M24 389H1096" stroke="#d9e4ec"/>
  <g transform="translate(24 416)">
    <g fill="#42677c"><circle cx="4" cy="-2" r="2"/><circle cx="11" cy="3" r="2"/><circle cx="17" cy="-4" r="2"/></g>
    <text x="30" y="5">5 launches per row</text>
    <path d="M252 0h30" stroke="#668198" stroke-width="2"/>
    <text x="295" y="5">Full range</text>
    <path d="M451 0h24" stroke="#42677c" stroke-width="8" stroke-linecap="round"/>
    <text x="492" y="5">Middle 50%</text>
    <circle cx="674" cy="0" r="5" stroke="#42677c" stroke-width="2.5" fill="white"/>
    <circle cx="674" cy="0" r="1.75" fill="#42677c"/>
    <text x="690" y="5">Median total output (MiB/s)</text>
  </g>
  <text x="24" y="462" class="muted">AkiTTY is an unreleased build after 3.0.3. Standard is its default.</text>
  <text x="1096" y="462" class="muted" text-anchor="end">github.com/defai-digital/akitty#performance</text>
</svg>''')


if __name__ == "__main__":
    plot()
