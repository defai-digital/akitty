#!/bin/bash
# Probe a lower deployment target using a disposable copy of the committed sources.
# This does not produce an installable application or test a different operating system.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 1 || ( $1 != 26.0 && $1 != 27.0 && $1 != 27.2 && $1 != 27.3 ) ]]; then
    echo 'Usage: scripts/check-macos-target.sh 26.0|27.0|27.2|27.3' >&2
    exit 2
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
revision=$(git rev-parse --verify HEAD)
printf 'Testing %s, target macOS %s on macOS %s\n' "$revision" "$1" "$(sw_vers -productVersion)"
xcodebuild -version
work=$(mktemp -d /private/tmp/akitty-target.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
git archive "$revision" | tar -x -C "$work/src"
cd "$work/src"
unset AKITTY_SIRI_PREVIEW
export MACOSX_DEPLOYMENT_TARGET="$1" CARGO_INCREMENTAL=0
export CARGO_TARGET_DIR="$PWD/target" AKITTY_RUST_LIB_DIR="$PWD/target/debug"
source scripts/rust-toolchain.sh
cp macos/Package.resolved "$work/pins"
python3 - "$1" <<'PY'
from pathlib import Path
import sys

for name, pattern in [("macos/Package.swift", '.macOS("27.3")'),
                      ("scripts/build-siri-metadata.py", 'deployment = "27.3"')]:
    path = Path(name)
    text = path.read_text()
    if text.count(pattern) != 1:
        sys.exit("Recheck the production target in " + name)
    path.write_text(text.replace(pattern, pattern.replace("27.3", sys.argv[1])))
PY
cargo build --workspace --locked
swift build --package-path macos --disable-automatic-resolution
bin=$(swift build --package-path macos --disable-automatic-resolution --show-bin-path)
for executable in "$bin/Akitty" "$bin/akitty-agent" "$CARGO_TARGET_DIR/debug/akitty-workspace"; do
    minimum=$(xcrun vtool -show-build "$executable" | awk '$1 == "minos" {print $2}')
    printf '%s minimum macOS %s\n' "${executable##*/}" "$minimum"
    [[ $minimum == "$1" ]] || { echo "Unexpected Mach-O deployment target" >&2; exit 1; }
done
mkdir -p "$work/Contents/Resources"
cp macos/Info.plist "$work/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$1" "$work/Contents/Info.plist"
python3 scripts/build-siri-metadata.py --build-dir "$PWD/macos/.build" --configuration debug \
    --resources "$work/Contents/Resources" --binary "$bin/Akitty"
shasum -a 256 "$work/Contents/Resources/Metadata.appintents/extract.actionsdata"
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --package-path macos --disable-automatic-resolution \
    --filter 'Siri|Intent|Workspace|RequestArchiveTests'
python3 - "$work/pins" <<'PY'
import json
from pathlib import Path
import sys

if json.loads(Path(sys.argv[1]).read_text())["pins"] != json.loads(Path("macos/Package.resolved").read_text())["pins"]:
    sys.exit("Dependency pins changed during target probe")
PY
echo "Target check passed on the host OS. Older systems still need on-device qualification."
