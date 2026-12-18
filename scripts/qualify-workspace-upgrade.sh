#!/bin/bash
# Sourced by test-app-intents.sh only for the opt-in multi-pane upgrade.
# The old development build already supports the archive and all five phases.
build_archive_fixture() {
    local commit=03f810e323a3782589b2b14f588954930b6e1705
    local tree=010e8709a61171dba90471e9539ab8ca039d5b32
    local prior="$root/prior"
    local AKITTY_RUST_LIB_DIR="$prior/target/debug"
    if [[ $(git --no-replace-objects rev-parse --verify "$commit^{tree}") != "$tree" ]]; then
        echo "A full checkout containing development commit $commit is required." >&2
        exit 1
    fi
    echo "Building the previous multi-pane fixture from $commit."
    mkdir "$prior"
    git --no-replace-objects archive --format=tar "$commit" | tar -xf - -C "$prior"
    (
        cd "$prior"
        export CARGO_TARGET_DIR="$prior/target"
        export AKITTY_RUST_LIB_DIR
        cargo build --workspace --locked
        # Keep the old and current modules, action metadata and executables
        # separate. Both hosts derive the same private home from their parent.
        build_intent_fixture "$root/PriorFixture.app" "$prior/metadata" debug "$prior/macos/.build"
    )
    if cmp -s "$root/PriorFixture.app/Contents/MacOS/IntentFixture" "$app/Contents/MacOS/IntentFixture"; then
        echo 'Expected distinct host binaries.' >&2
        exit 1
    fi
    prior_pair=$(archive_pair "$root/PriorFixture.app" "$prior/target/debug/akitty-workspace")
    current_pair=$(archive_pair "$app" "$helper")
    echo "Prior host and relay SHA-256 $prior_pair"
    echo "Current host and relay SHA-256 $current_pair"
}

archive_pair() {
    shasum -a 256 "$1/Contents/MacOS/IntentFixture" "$2" | awk '{print $1}' | paste -sd ' ' -
}

archive_daemon_identity() {
    local started node
    kill -0 "$daemon" || return 1
    [[ -S $root/runtime/session.sock ]] || return 1
    started=$(ps -p "$daemon" -o lstart=) || return 1
    node=$(stat -f '%d:%i' "$root/runtime/session.sock") || return 1
    [[ -n $started && -n $node ]] || return 1
    printf '%s %s %s\n' "$daemon" "$started" "$node"
}

select_archive_phase() {
    local relay hooks expected
    case "$1" in
        --check-host|--interrupt-reviews|--interrupt-host)
            host="$root/PriorFixture.app"
            relay="$server"
            expected=$prior_pair
            hooks="$root/prior/macos/Sources/AkittyKit/Resources"
            ;;
        --check-relaunch|--check-recovery)
            host="$app"
            relay="$helper"
            expected=$current_pair
            hooks="$resources"
            ;;
        *) echo 'Unexpected upgrade phase.' >&2; exit 1 ;;
    esac
    # Only the relay changes. The daemon runs directly from the pinned build.
    cp "$relay" "$root/next-helper"
    mv -f "$root/next-helper" "$root/akitty-workspace"
    if [[ $(archive_pair "$host" "$root/akitty-workspace") != "$expected" ]]; then
        echo "Unexpected host or relay for $1." >&2
        exit 1
    fi
    cp "$hooks/shell-integration/akitty.zsh" "$root/akitty.zsh"
}
