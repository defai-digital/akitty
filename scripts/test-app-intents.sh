#!/bin/bash
# Qualify the actual intent types without targeting an installed copy of AkiTTY.
set -euo pipefail
mode=${1:---build-only}
previous=
archive_upgrade=0
soak=
interruptions=
remount=
starters=0
moves=0
stacks=0
config=debug
if [[ $mode == --check-release ]]; then
    config=release
    if [[ $# == 1 ]]; then
        mode=--check-host
    elif [[ ( $# == 2 && $2 == --check-archive-upgrade ) || ( $# == 3 && $2 == --check-upgrade )
            || ( $# == 4 && ( $2 == --soak-muse || $2 == --check-interruptions ) )
            || ( $# == 5 && ( $2 == --check-reattach || $2 == --check-starters || $2 == --check-moves || $2 == --check-stacks ) ) ]]; then
        shift
        mode=$1
    fi
fi
if [[ ( $mode == --check-reattach || $mode == --check-starters || $mode == --check-moves || $mode == --check-stacks ) && $# == 4 ]]; then
    if [[ ! $2 =~ ^[1-9][0-9]{0,3}$ || ! $3 =~ ^[1-8]$ || ! $4 =~ ^(0|[1-9][0-9]{0,2})$ ]] ||
            (( $2 > 2000 || $4 == 1 || $4 > 600 || $2 * $4 > 259200 )); then
        echo 'Expected 1–2000 rounds, 1–8 workspaces, and a hold of 0 or 2–600 seconds (at most 72 hours of holds).' >&2
        exit 2
    fi
    if [[ $mode == --check-starters ]]; then
        if (( $3 % 2 )); then
            echo 'Choose an even workspace count for pairs of three-shell and five-shell starters.' >&2
            exit 2
        fi
        starters=1
    elif [[ $mode == --check-moves ]]; then
        moves=1
    elif [[ $mode == --check-stacks ]]; then
        stacks=1
    fi
    remount=$2
    groups=$3
    hold=$4
    exec 3>&1 1>&2
    mode=--check-host
elif [[ $mode == --check-interruptions && $# == 3 ]]; then
    if [[ ! $2 =~ ^([1-9][0-9]?|100)$ || ! $3 =~ ^[1-8]$ ]]; then
        echo 'Expected 1–100 host interruptions and 1–8 workspaces.' >&2
        exit 2
    fi
    interruptions=$2
    groups=$3
    exec 3>&1 1>&2
    mode=--check-host
elif [[ $mode == --soak-muse && $# == 3 ]]; then
    if [[ ! $2 =~ ^[1-9][0-9]{0,4}0$ || $2 -gt 259200 || ! -f $3 || ! -x $3 ]]; then
        echo 'Expected 10–259200 seconds in multiples of 10 and a Muse Code executable.' >&2
        exit 2
    fi
    soak=$2
    muse=$3
    if [[ $muse != /* ]]; then muse="$PWD/$muse"; fi
    # Reserve the original stdout for one validated report.
    exec 3>&1 1>&2
    mode=--check-host
elif [[ $mode == --check-archive-upgrade && $# == 1 ]]; then
    archive_upgrade=1
    mode=--check-host
elif [[ $mode == --check-upgrade && $# == 2 ]]; then
    previous="$2/Contents/MacOS/akitty-workspace"
    if [[ $previous != /* ]]; then previous="$PWD/$previous"; fi
    if [[ ! -f $previous || ! -x $previous ]]; then
        echo "Expected an extracted AkiTTY v2.7.3 app bundle." >&2
        exit 2
    fi
    mode=--check-host
elif [[ $# -gt 1 || ( $mode != --build-only && $mode != --check-host && $mode != --run ) ]]; then
    echo 'Usage: scripts/test-app-intents.sh [--build-only | --check-host | --check-release | --run]
       scripts/test-app-intents.sh [--check-release] --check-upgrade path/to/v2.7.3/Akitty.app
       scripts/test-app-intents.sh [--check-release] --check-archive-upgrade
       scripts/test-app-intents.sh [--check-release] --check-interruptions COUNT WORKSPACES
       scripts/test-app-intents.sh [--check-release] --check-reattach COUNT WORKSPACES HOLD_SECONDS
       scripts/test-app-intents.sh [--check-release] --check-starters COUNT EVEN_WORKSPACES HOLD_SECONDS
       scripts/test-app-intents.sh [--check-release] --check-moves COUNT WORKSPACES HOLD_SECONDS
       scripts/test-app-intents.sh [--check-release] --check-stacks COUNT WORKSPACES HOLD_SECONDS
       scripts/test-app-intents.sh [--check-release] --soak-muse SECONDS /path/to/muse' >&2
    exit 2
fi
memory=${AKITTY_REMOUNT_MEMORY:-0}
if [[ $memory != 0 && ( $memory != 1 || -z $remount ) ]]; then
    echo 'Set AKITTY_REMOUNT_MEMORY=1 only for a repeated attachment test.' >&2
    exit 2
fi
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
unset AKITTY_SIRI_PREVIEW
export MACOSX_DEPLOYMENT_TARGET=${AKITTY_TEST_HOST_MACOS:-27.3}
source scripts/rust-toolchain.sh

# Use a short, private path for the daemon socket. Keep Xcode output under
# build so failures can be inspected without keeping the app or test state.
root=$(mktemp -d /private/tmp/ak-intents.XXXXXXXX)
daemon=
cleanup() {
    result=$?
    if [[ -n $daemon ]]; then
        kill "$daemon" 2>/dev/null || true
        wait "$daemon" 2>/dev/null || true
    fi
    rm -rf "$root"
    if [[ -n ${derived:-} ]]; then
        if [[ $result == 0 ]]; then rm -rf "$derived"
        else echo "Inspect Xcode output in $derived" >&2; fi
    fi
}
derived=
trap cleanup EXIT
mkdir -p build
scratch="$PWD/macos/.build"
if [[ $config == release ]]; then
    # A release fixture uses the packaged helper and shell hook. Keep the
    # testable Swift module out of the production SwiftPM build directory.
    candidate="$PWD/build/Akitty.app"
    revision=$(git rev-parse --verify HEAD)
    [[ -z $(git status --porcelain) ]] || { echo 'Check the release from its clean commit.' >&2; exit 1; }
    codesign --verify --deep --strict "$candidate"
    native="$PWD/target"
    if [[ $AKITTY_RUST_DISTRIBUTION == true ]]; then
        native="$native/$("$RUSTC" -vV | sed -n 's/^host: //p')"
    fi
    export AKITTY_RUST_LIB_DIR="$root/core"
    mkdir "$AKITTY_RUST_LIB_DIR"
    cp "$native/release/libakitty_core.a" "$AKITTY_RUST_LIB_DIR/"
    python3 -B - "$candidate" "$revision" "$AKITTY_RUST_LIB_DIR/libakitty_core.a" <<'PY'
from pathlib import Path
import plistlib, runpy, sys
sys.path.insert(0, "scripts")
release = runpy.run_path("scripts/prepare-release.py")
app = Path(sys.argv[1])
source = plistlib.loads(Path("macos/Info.plist").read_bytes())
actual = plistlib.loads((app / "Contents/Info.plist").read_bytes())
if any(actual.get(key) != source[key] for key in release["IDENTITY_KEYS"]):
    sys.exit("Release Info.plist differs from the source")
try:
    release["validate_build_stamp"](release["read_build_stamp"](app), commit=sys.argv[2],
                                    version=source["CFBundleShortVersionString"], build=source["CFBundleVersion"],
                                    core_library=Path(sys.argv[3]))
except release["ReleaseError"] as error:
    sys.exit(str(error))
PY
    python3 scripts/build-siri-metadata.py --check-bundle "$candidate"
    helper="$candidate/Contents/MacOS/akitty-workspace"
    resources="$candidate/Contents/Resources"
    for hook in .zshenv akitty.bash akitty.zsh bashrc; do
        cmp "$resources/shell-integration/$hook" "macos/Sources/AkittyKit/Resources/shell-integration/$hook"
    done
    scratch="$root/swift"
else
    cargo build --workspace --locked
    export AKITTY_RUST_LIB_DIR="$PWD/target/debug"
    helper="$AKITTY_RUST_LIB_DIR/akitty-workspace"
    resources="$PWD/macos/Sources/AkittyKit/Resources"
fi
app="$root/IntentFixture.app"
id="com.defai.akitty.tests.host-$(uuidgen | tr '[:upper:]' '[:lower:]')"
src=macos/Tests/AppIntentsSystem
actions=Metadata.appintents/extract.actionsdata

build_intent_fixture() {
    local bundle=$1 metadata=$2 build_config=$3 build_dir=$4 bin optimization=-Onone
    local swift_build=(swift build --package-path macos --configuration "$build_config" --disable-automatic-resolution)
    if [[ $build_config == release ]]; then
        optimization=-O
        swift_build+=(--scratch-path "$build_dir" -Xswiftc -enable-testing)
    fi
    "${swift_build[@]}"
    bin=$("${swift_build[@]}" --show-bin-path)
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Frameworks" "$bundle/Contents/Resources/Metadata.appintents"
    cat >"$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>IntentFixture</string>
<key>CFBundleName</key><string>IntentFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>LSMinimumSystemVersion</key><string>$MACOSX_DEPLOYMENT_TARGET</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
    swiftc "$optimization" -module-name Akitty -target "arm64-apple-macos$MACOSX_DEPLOYMENT_TARGET" -swift-version 5 \
        -I "$bin" -I macos/Bridge -F "$bin" -L "$AKITTY_RUST_LIB_DIR" -lakitty_core \
        -framework Sparkle -framework AppKit -framework MetalKit -framework CoreText -framework Carbon -framework AppIntents \
        -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
        "$src/main.swift" "$src/IntentHostChecks.swift" "$src/WorkspaceIntentSoak.swift" "$src/WorkspaceRecovery.swift" "$src/WorkspaceRemount.swift" \
        macos/Sources/Akitty/AkittyShortcuts.swift "$bin/AkittyKit.o" "$bin/AgentIPC.o" \
        -o "$bundle/Contents/MacOS/IntentFixture"
    ditto "$bin/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
    # Verify the normal package metadata. Only copy the typed action definitions
    # to the test bundle, never register the app's voice phrases under another ID.
    mkdir -p "$metadata/Resources"
    cp macos/Info.plist "$metadata/Info.plist"
    python3 scripts/build-siri-metadata.py --build-dir "$build_dir" --configuration "$build_config" \
        --resources "$metadata/Resources" --binary "$bundle/Contents/MacOS/IntentFixture"
    local definitions="$metadata/Resources/$actions"
    if [[ $build_config == release ]]; then
        # Compare the independent extraction first. Run the fixture with
        # exactly the bytes users receive, including the input type order.
        cp "$definitions" "$metadata/extracted.actionsdata"
        python3 -IB - "$resources/$actions" "$definitions" <<'PY'
import runpy, sys
try:
    runpy.run_path("scripts/build-siri-metadata.py")["compare_actions"](*sys.argv[1:])
except (OSError, ValueError) as error:
    sys.exit(str(error))
PY
        definitions="$resources/$actions"
        echo "Optimized fixture matches packaged Swift App Intents at $revision."
    fi
    cp "$definitions" "$bundle/Contents/Resources/Metadata.appintents/"
    codesign --force --sign - "$bundle"
    codesign --verify --deep --strict "$bundle"
    cmp "$bundle/Contents/Resources/$actions" "$definitions"
}
build_intent_fixture "$app" "$root/metadata" "$config" "$scratch"
cp "$helper" "$root/akitty-workspace"
server="$root/akitty-workspace"
if (( archive_upgrade )); then
    source scripts/qualify-workspace-upgrade.sh
    build_archive_fixture
    server="$root/prior/target/debug/akitty-workspace"
elif [[ -n $previous ]]; then
    # The test starts only a private copy of the published v2.7.3 helper.
    mkdir "$root/previous"
    server="$root/previous/akitty-workspace"
    cp "$previous" "$server"
    expected=83e97c9c9b72dac3aa4efce641115ad130b16c566b224b8d2987fe866450c5a1
    if [[ $(shasum -a 256 "$server" | awk '{print $1}') != "$expected" ]]; then
        echo "Use the helper from the official AkiTTY v2.7.3 archive." >&2
        exit 1
    fi
    codesign --verify --strict "$server"
fi
if [[ $mode != --check-host ]]; then
    derived=$(mktemp -d "$PWD/build/intent-tests.XXXXXXXX")
    cp -R "$src/IntentTests.xcodeproj" "$src/IntentTests.swift" "$root/"
    runner=(xcodebuild -project "$root/IntentTests.xcodeproj" -scheme IntentTests
            -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" -parallel-testing-enabled NO)
    "${runner[@]}" build-for-testing
fi
if [[ $mode == --build-only ]]; then
    echo 'Built the fixture and system test runner. No App Intents were invoked.'
    exit 0
fi
env -i HOME="$root" SHELL=/bin/sh PATH=/usr/bin:/bin AKITTY_WORKSPACE_DIR="$root/runtime" \
    "$server" serve </dev/null &
daemon=$!
for ((n=0; n<250; n++)); do
    if [[ -S $root/runtime/session.sock ]]; then break; fi
    if ! kill -0 "$daemon" 2>/dev/null; then
        echo 'Test daemon exited before opening its private socket.' >&2
        exit 1
    fi
    sleep 0.02
done
[[ -S $root/runtime/session.sock ]] || { echo 'Test daemon did not start.' >&2; exit 1; }
if [[ -n $remount ]]; then
    python3 -IB scripts/qualify-workspace-recovery.py "$root" "$id" "$daemon" "$remount" "$groups" "$config" "$hold" "$starters" "$moves" "$stacks" "$memory"
elif [[ -n $interruptions ]]; then
    python3 -IB scripts/qualify-workspace-recovery.py "$root" "$id" "$daemon" "$interruptions" "$groups" "$config"
elif [[ -n $soak ]]; then
    python3 -IB scripts/qualify-intent-workspace.py "$root" "$id" "$daemon" "$soak" "$muse" "$config"
elif [[ $mode == --check-host ]]; then
    cp "$resources/shell-integration/akitty.zsh" "$root/akitty.zsh"
    cat >"$root/fixture-shell" <<'SHELL'
#!/bin/sh
exec /usr/bin/env -i HOME="$HOME" ZDOTDIR="$HOME" SHELL=/bin/zsh PATH=/usr/bin:/bin TERM=xterm-256color \
    AKITTY_FOLDER_HISTORY=0 /bin/zsh -d -f -i
SHELL
    chmod 700 "$root/fixture-shell"
    # Source this from each private workspace shell to preserve its PID.
    # Only this driver can release the work between the two host processes.
    cat >"$root/detached-work" <<'SHELL'
printf '\nprior-pid=%d!\n' "$$"
count=0
while [ ! -f "$HOME/continue" ] && [ "$count" -lt 300 ]; do
    sleep 0.05
    count=$((count + 1))
done
if [ -f "$HOME/continue" ]; then
    printf '\ndetached-pid=%d!\n' "$$"
    printf x > "$HOME/done-$$"
fi
SHELL
    # First reopen the private history, then drop a live attachment without
    # running app cleanup and recover it from another process.
    phases=(--check-host --interrupt-reviews --check-relaunch --interrupt-host --check-recovery)
    if [[ -n $previous ]]; then phases=(--interrupt-host --check-recovery); fi
    if (( archive_upgrade )); then
        # All prior-version writes, including the live layout, must precede
        # the upgrade. Never switch back to the prior host after relaunch.
        phases=(--check-host --interrupt-reviews --interrupt-host --check-relaunch --check-recovery)
        archive_identity=$(archive_daemon_identity)
    fi
    for phase in "${phases[@]}"; do
        host=$app
        if (( archive_upgrade )); then
            select_archive_phase "$phase"
            echo "Running $phase with ${host##*/}."
        fi
        env -i HOME="$root" PATH=/usr/bin:/bin SHELL=/bin/sh AKITTY_TEST_FIXTURE_ID="$id" \
            AKITTY_TEST_FIXTURE_CONFIG="$config" \
            "$host/Contents/MacOS/IntentFixture" "$phase"
        if (( archive_upgrade )) && [[ $(archive_daemon_identity) != "$archive_identity" ]]; then
            echo "The old daemon or socket changed during $phase." >&2
            exit 1
        fi
        if [[ $phase == --interrupt-host ]]; then
            touch "$root/continue"
        fi
        if [[ -z $previous ]]; then printf x | cmp - "$root/intent-result"; fi
        if [[ -z $previous && $phase != --check-host ]]; then printf x | cmp - "$root/interrupted-result"; fi
        if [[ ( $phase == --interrupt-reviews && $archive_upgrade == 0 ) ||
              ( $phase == --interrupt-host && $archive_upgrade == 1 ) ]]; then
            # Model an incomplete replacement beside the last durable file.
            (umask 077; set -o noclobber; printf '{' >"$root/events/request-summaries.pending")
        elif [[ $phase == --check-relaunch ]]; then
            [[ ! -e $root/events/request-summaries.pending ]] || { echo 'Incomplete archive left behind.' >&2; exit 1; }
        fi
    done
    if (( archive_upgrade )); then
        echo 'Development upgrade retained the same daemon and socket, read-only summaries and three original shells.'
    fi
else
    echo 'The system test requires UI Automation authorization on this Mac.'
    "${runner[@]}" -test-timeouts-enabled YES -default-test-execution-time-allowance 60 test-without-building
fi
if [[ $config == release ]]; then
    [[ $(git rev-parse HEAD) == "$revision" && -z $(git status --porcelain) ]] || {
        echo 'The source changed during the release check.' >&2; exit 1;
    }
    codesign --verify --deep --strict "$candidate"
    cmp "$root/akitty-workspace" "$helper"
    cmp "$AKITTY_RUST_LIB_DIR/libakitty_core.a" "$native/release/libakitty_core.a"
    if [[ -z $soak && -z $interruptions && -z $remount ]]; then cmp "$root/akitty.zsh" "$resources/shell-integration/akitty.zsh"; fi
    cmp "$root/metadata/Resources/$actions" "$root/metadata/extracted.actionsdata"
    cmp "$app/Contents/Resources/$actions" "$resources/$actions"
fi
if [[ -n $soak ]]; then cat "$root/intent-soak.json" >&3; fi
if [[ -n $interruptions || -n $remount ]]; then cat "$root/recovery.json" >&3; fi
if [[ -n $remount ]]; then python3 -IB scripts/check-remount.py "$root/recovery.json"; fi
