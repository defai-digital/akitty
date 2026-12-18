#!/bin/bash
# Run a local, instrumented AppKit app using the normal PTY/snapshot/raster/Metal code.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
workspace=
hidden=
group=1
if [[ ${1:-} == --workspace-hidden ]]; then
  if [[ $# -lt 4 || $# -gt 5 || ! $2 =~ ^(1|8|32)$ || ! $3 =~ ^(1|8)$ || $2 -lt $3 ||
        -z $4 || ! ${5-60} =~ ^([3-9]|[1-9][0-9]|100)$ ]]; then
    echo 'Usage: benchmark-native.sh --workspace-hidden PANES(1|8|32) GROUP(1|8) OUTPUT.json [SECONDS(3-100)=60]' >&2
    exit 2
  fi
  workspace=$1; hidden=$2; group=$3; shift 3
elif [[ ${1:-} == --workspace || ${1:-} == --workspace-single ]]; then
  workspace=$1; shift
fi
[[ $# -ge 1 && $# -le 2 ]] || { echo 'Usage: benchmark-native.sh [--workspace|--workspace-single] OUTPUT.json [SAMPLES=60]' >&2; exit 2; }
output=$1
if [[ $output != /* ]]; then output="$PWD/$output"; fi
[[ ! -e $output ]] || { echo 'Output already exists.' >&2; exit 1; }
mkdir -p "$(dirname "$output")"
source scripts/rust-toolchain.sh
export MACOSX_DEPLOYMENT_TARGET=27.2
probe_sources=(benchmarks/native-pipeline.swift benchmarks/native-input-trace.swift)
if [[ -n $workspace ]]; then
  probe_sources+=(-D PROBE_WORKSPACE benchmarks/workspace-trace.swift benchmarks/workspace-pipeline.swift)
  # The same sources are copied onto earlier revisions for paired runs.
  if [[ -f macos/Sources/AkittyKit/WorkspaceLayout.swift ]] &&
      grep -q 'enum WorkspacePlacement:' macos/Sources/AkittyKit/WorkspaceLayout.swift; then
    probe_sources+=(-D PROBE_PLACEMENT)
  fi
  if [[ $workspace == --workspace ]]; then probe_sources+=(-D PROBE_GROUPED); fi
  if grep -q workspaceCounters macos/Sources/AkittyKit/TerminalView.swift; then
    probe_sources+=(-D PROBE_HAS_UPDATES)
    if [[ -n $hidden ]]; then probe_sources+=(-D PROBE_GROUPED); fi
  elif [[ -n $hidden && $group != 1 ]]; then
    echo 'This version only supports single-pane workspaces.' >&2
    exit 2
  fi
  if [[ -n $hidden ]]; then
    if grep -q hasDirectWorkspaceUpdates macos/Sources/AkittyKit/TerminalView.swift; then probe_sources+=(-D PROBE_DIRECT_HINTS); fi
    probe_sources+=(-D PROBE_BACKGROUND benchmarks/workspace-resources.swift)
  fi
  cargo build --release --locked -p akitty-core --bin akitty-workspace >&2
fi
# Match the release app's single-crate-type ThinLTO build instead of disabling it
# by emitting the core's staticlib and rlib together.
cargo rustc --release --locked -p akitty-core --lib --crate-type staticlib >&2
export AKITTY_RUST_LIB_DIR="$PWD/target/release"
swift test --package-path macos -c release --filter '^$' >&2
native_bin=$(swift build --package-path macos -c release --show-bin-path)
mkdir -p build
stage=$(mktemp -d "$PWD/build/native-pipeline.XXXXXX")
runtime=
daemon=
cleanup() {
  if [[ -n $daemon ]]; then
    kill "$daemon" 2>/dev/null || true
    wait "$daemon" 2>/dev/null || true
  fi
  if [[ -n $runtime ]]; then rm -rf "$runtime"; fi
  rm -rf "$stage"
}
trap cleanup EXIT
app="$stage/NativePipelineProbe.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.defai.akitty.native-probe</string>
<key>CFBundleExecutable</key><string>NativePipelineProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>LSMinimumSystemVersion</key><string>27.2</string>
</dict></plist>
PLIST
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx27.2 -I "$native_bin" -I macos/Bridge -F "$native_bin" \
  "${probe_sources[@]}" "$native_bin/AkittyKit.o" "$native_bin/AgentIPC.o" \
  -L "$AKITTY_RUST_LIB_DIR" -lakitty_core -framework Sparkle -framework AppKit -framework MetalKit \
  -framework Carbon -framework CoreText -framework AppIntents \
  -Xlinker -rpath -Xlinker "$native_bin" -Xlinker -rpath -Xlinker "$AKITTY_RUST_LIB_DIR" \
  -o "$app/Contents/MacOS/NativePipelineProbe"
if [[ -n $workspace ]]; then
  cp target/release/akitty-workspace "$app/Contents/MacOS/"
  producer=benchmarks/workspace-producer.c
  if [[ -n $hidden ]]; then producer=benchmarks/workspace-counter.c; fi
  clang -Wall -Wextra -Werror -O2 "$producer" -o "$app/Contents/MacOS/WorkspaceProducer"
  runtime=$(mktemp -d /tmp/akitty-measure.XXXXXXXX)
  if [[ -z $hidden ]]; then mkfifo -m 600 "$runtime/ticks"; fi
  AKITTY_WORKSPACE_DIR="$runtime" "$app/Contents/MacOS/akitty-workspace" serve >"$stage/daemon.log" 2>&1 &
  daemon=$!
  for ((i=0; i<100; i++)); do
    if [[ -S "$runtime/session.sock" ]]; then break; fi
    sleep 0.05
  done
  if [[ ! -S "$runtime/session.sock" ]]; then cat "$stage/daemon.log" >&2; exit 1; fi
fi
if [[ -n ${AKITTY_NATIVE_PROBE_SAVE_APP:-} ]]; then
  [[ ! -e $AKITTY_NATIVE_PROBE_SAVE_APP ]] || { echo 'Saved probe app already exists.' >&2; exit 1; }
  ditto "$app" "$AKITTY_NATIVE_PROBE_SAVE_APP"
fi
if [[ -n $hidden ]]; then
  AKITTY_WORKSPACE_DIR="$runtime" AKITTY_NATIVE_PROBE_DAEMON="$daemon" \
    AKITTY_NATIVE_PROBE_PANES="$hidden" AKITTY_NATIVE_PROBE_GROUP="$group" \
    AKITTY_NATIVE_PROBE_SAMPLES="${2:-60}" AKITTY_NATIVE_PROBE_OUTPUT="$output" \
    "$app/Contents/MacOS/NativePipelineProbe"
  [[ -s $output ]] || { echo 'Missing background measurements.' >&2; exit 1; }
  exit 0
fi
native_node=$(command -v node)
open -n -W --stdout "$stage/stdout.log" --stderr "$stage/stderr.log" \
  --env "AKITTY_WORKSPACE_DIR=$runtime" --env "AKITTY_NATIVE_PROBE_DAEMON=$daemon" \
  --env "AKITTY_NATIVE_PROBE_SCREEN=${AKITTY_NATIVE_PROBE_SCREEN:-0}" \
  --env "AKITTY_NATIVE_PROBE_SCENES=${AKITTY_NATIVE_PROBE_SCENES:-}" \
  --env "AKITTY_NATIVE_PROBE_PROFILE=${AKITTY_NATIVE_PROBE_PROFILE:-}" \
  --env "AKITTY_NATIVE_PROBE_FORCE_SOFTWARE=${AKITTY_NATIVE_PROBE_FORCE_SOFTWARE:-}" \
  --env "AKITTY_NATIVE_PROBE_NODE=$native_node" --env "AKITTY_NATIVE_PROBE_SAMPLES=${2:-60}" --env "AKITTY_NATIVE_PROBE_OUTPUT=$output" "$app"
cat "$stage/stdout.log" "$stage/stderr.log" >&2
[[ -f $output ]] || { echo 'Probe returned without a measurement.' >&2; exit 1; }
if [[ -n $workspace ]]; then
  # Launch Services can return success even when the probe exits with an error.
  python3 - "$output" "${2:-60}" <<'PY'
import json, sys
with open(sys.argv[1]) as source:
    report = json.load(source)
scenes = report["results"]
if report["schema"] != 2 or [s["scene"] for s in scenes] != ["output", "input-under-output"] or any(
        s["missing_presentations"] or s["incomplete_frames"] or s["measured"] != int(sys.argv[2])
        or not s["latency_ms"] for s in scenes):
    raise SystemExit("Incomplete workspace timing report. Raw observations retained.")
PY
fi
