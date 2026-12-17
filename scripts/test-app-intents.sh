#!/bin/bash
# Qualify the actual intent types without targeting an installed copy of AkiTTY.
set -euo pipefail
mode=${1:---build-only}
previous=
if [[ $mode == --check-upgrade && $# == 2 ]]; then
    previous="$2/Contents/MacOS/akitty-workspace"
    if [[ $previous != /* ]]; then previous="$PWD/$previous"; fi
    if [[ ! -f $previous || ! -x $previous ]]; then
        echo "Expected an extracted AkiTTY v2.7.3 app bundle." >&2
        exit 2
    fi
    mode=--check-host
elif [[ $# -gt 1 || ( $mode != --build-only && $mode != --check-host && $mode != --run ) ]]; then
    echo 'Usage: scripts/test-app-intents.sh [--build-only | --check-host | --check-upgrade path/to/v2.7.3/Akitty.app | --run]' >&2
    exit 2
fi
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=27.2
source scripts/rust-toolchain.sh
cargo build --workspace --locked
export AKITTY_RUST_LIB_DIR="$PWD/target/debug"
swift build --package-path macos --configuration debug
bin=$(swift build --package-path macos --configuration debug --show-bin-path)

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
app="$root/IntentFixture.app"
id="com.defai.akitty.tests.host-$(uuidgen | tr '[:upper:]' '[:lower:]')"
src=macos/Tests/AppIntentsSystem
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources/Metadata.appintents"
cat >"$app/Contents/Info.plist" <<PLIST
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
<key>LSMinimumSystemVersion</key><string>27.2</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
swiftc -module-name Akitty -target arm64-apple-macos27.2 -swift-version 5 \
    -I "$bin" -I macos/Bridge -F "$bin" -L "$AKITTY_RUST_LIB_DIR" -lakitty_core \
    -framework Sparkle -framework AppKit -framework MetalKit -framework CoreText -framework Carbon -framework AppIntents \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    "$src/main.swift" "$src/IntentHostChecks.swift" macos/Sources/Akitty/AkittyShortcuts.swift "$bin/AkittyKit.o" "$bin/AgentIPC.o" \
    -o "$app/Contents/MacOS/IntentFixture"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
# Verify the normal package metadata. Only copy the typed action definitions
# to the test bundle, never register the app's voice phrases under another ID.
mkdir -p "$root/metadata/Resources"
cp macos/Info.plist "$root/metadata/Info.plist"
python3 scripts/build-siri-metadata.py --build-dir "$PWD/macos/.build" --configuration debug \
    --resources "$root/metadata/Resources" --binary "$app/Contents/MacOS/IntentFixture"
cp "$root/metadata/Resources/Metadata.appintents/extract.actionsdata" "$app/Contents/Resources/Metadata.appintents/"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
cp "$AKITTY_RUST_LIB_DIR/akitty-workspace" "$root/akitty-workspace"
server="$root/akitty-workspace"
if [[ -n $previous ]]; then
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
if [[ $mode == --check-host ]]; then
    cp macos/Sources/AkittyKit/Resources/shell-integration/akitty.zsh "$root/akitty.zsh"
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
    phases=(--check-host --check-relaunch --interrupt-host --check-recovery)
    if [[ -n $previous ]]; then phases=(--interrupt-host --check-recovery); fi
    for phase in "${phases[@]}"; do
        env -i HOME="$root" PATH=/usr/bin:/bin SHELL=/bin/sh AKITTY_TEST_FIXTURE_ID="$id" \
            "$app/Contents/MacOS/IntentFixture" "$phase"
        if [[ $phase == --interrupt-host ]]; then
            touch "$root/continue"
        fi
        if [[ -z $previous ]]; then printf x | cmp - "$root/intent-result"; fi
    done
else
    echo 'The system test requires UI Automation authorization on this Mac.'
    "${runner[@]}" -test-timeouts-enabled YES -default-test-execution-time-allowance 60 test-without-building
fi
