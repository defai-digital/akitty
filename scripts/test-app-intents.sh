#!/bin/bash
# Qualify the actual intent types without targeting an installed copy of AkiTTY.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:---build-only}
if [[ $# -gt 1 || ( $mode != --build-only && $mode != --check-host && $mode != --run ) ]]; then
    echo 'Usage: scripts/test-app-intents.sh [--build-only | --check-host | --run]' >&2
    exit 2
fi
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
    "$root/akitty-workspace" serve </dev/null &
daemon=$!
for ((n=0; n<250; n++)); do
    if [[ -S $root/runtime/session.sock ]]; then break; fi
    kill -0 "$daemon"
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
    # Use a fresh process to reopen only the fixture's event directory.
    for phase in --check-host --check-relaunch; do
        env -i HOME="$root" PATH=/usr/bin:/bin SHELL=/bin/sh AKITTY_TEST_FIXTURE_ID="$id" \
            "$app/Contents/MacOS/IntentFixture" "$phase"
        printf x | cmp - "$root/intent-result"
    done
else
    echo 'The system test requires UI Automation authorization on this Mac.'
    "${runner[@]}" -test-timeouts-enabled YES -default-test-execution-time-allowance 60 test-without-building
fi
