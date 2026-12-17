#!/bin/bash
# Exercise AppKit and the Linux helper together without a user SSH config or a published port.
set -euo pipefail
cd "$(dirname "$0")/.."
agents=0
if [[ $# == 1 && $1 == --agents ]]; then
    agents=1
elif [[ $# != 0 ]]; then
    echo 'Usage: scripts/test-workspace-ssh-mac.sh [--agents]' >&2
    exit 2
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=27.2
source scripts/rust-toolchain.sh
cargo build --workspace --locked
id=akitty-native-ssh-$(uuidgen | tr '[:upper:]' '[:lower:]')
root=$(mktemp -d /private/tmp/ak-ssh.XXXXXXXX)
container=
cleanup() {
    if [[ -n $container ]]; then
        if [[ $(docker container inspect --format '{{.State.Status}}' "$container" 2>/dev/null || true) == created ]]; then
            docker rm "$container" >/dev/null || true
        else
            docker stop -t 2 "$container" >/dev/null || true
        fi
        # docker stop can return before --rm releases the image reference.
        for ((n=0; n<50; n++)); do
            if ! docker container inspect "$container" >/dev/null 2>&1; then break; fi
            sleep 0.1
        done
    fi
    if docker image inspect "$id" >/dev/null 2>&1; then
        docker image rm "$id" >/dev/null || echo "Could not remove test image $id" >&2
    fi
    rm -rf "$root"
}
trap cleanup EXIT
options=(--package-path macos --scratch-path "$root/build" --disable-automatic-resolution -Xswiftc -DAKITTY_SSH_FIXTURE)
swift build "${options[@]}" --build-tests
# Use the same checkout as the Swift build, including edits to tracked files.
git ls-files -z -- Cargo.toml Cargo.lock rust-toolchain.toml crates \
    scripts/workspace-soak.py scripts/workspace-ssh-loopback.py scripts/workspace-ssh-loopback.Dockerfile |
    COPYFILE_DISABLE=1 tar --no-xattrs -cf - --null -T - |
    docker build -f scripts/workspace-ssh-loopback.Dockerfile -t "$id" -
# Keep each private key on its own machine. Only the public identities
# cross the Docker boundary, outside the connection being tested.
/usr/bin/ssh-keygen -q -t ed25519 -C akitty-test -N '' -f "$root/client"
public=$(awk '{ print $2 }' "$root/client.pub")
ready=/run/akitty-known
if [[ $agents == 1 ]]; then
    container=$(docker create --init --rm --network none --memory 3200m --pids-limit 512 \
        --entrypoint python3 "$id" -B /fixture/qualify-workspace-agents.py --native-server "$public")
    scripts/workspace-agent-input.sh | docker cp - "$container:/fixture/"
    docker start "$container" >/dev/null
    ready=/run/akitty-clients-ready
else
    container=$(docker run -d --init --rm --network none "$id" --native-server "$public")
fi
if ! docker exec "$container" timeout 45 sh -c 'until test -e "$1"; do sleep 0.1; done' check "$ready"; then
    echo "The offline Linux SSH fixture did not start." >&2
    docker logs --tail 10 "$container" >&2 || true
    exit 1
fi
docker exec "$container" cat /run/akitty-known >"$root/known"
cat >"$root/config" <<CONFIG
Host 127.0.0.1
    Port 2222
    IdentityFile $root/client
    IdentitiesOnly yes
    IdentityAgent none
    UserKnownHostsFile $root/known
    GlobalKnownHostsFile /dev/null
    ProxyCommand docker exec -i $container /usr/sbin/sshd -i -f /run/akitty-sshd.conf
CONFIG
/usr/bin/ssh -V
AKITTY_TEST_SSH_CONFIG="$root/config" AKITTY_TEST_SSH_CLIENTS="$agents" LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 \
    swift test "${options[@]}" --skip-build --filter 'WorkspaceTests/testAppIntentsAndSSHReviewWithLinuxPTY$' 2>&1 | tee "$root/result"
grep -q 'testAppIntentsAndSSHReviewWithLinuxPTY.*passed' "$root/result" || {
    echo "The SSH App Intents test did not run to completion." >&2; exit 1
}
if [[ $agents == 1 ]]; then
    docker exec "$container" timeout 15 sh -c '
        until test -s /run/akitty-clients.json; do sleep 0.1; done
        cat /run/akitty-clients.json
    ' || { echo "Linux did not verify all CLI outcomes." >&2; exit 1; }
else
    docker exec "$container" test ! -e /tmp/no-execution
fi
