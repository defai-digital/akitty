#!/bin/bash
# Exercise AppKit and the Linux helper together without a user SSH config or a published port.
set -euo pipefail
cd "$(dirname "$0")/.."
agents=0
rounds=0
hold=0
test_name=testAppIntentsAndSSHReviewWithLinuxPTY
if [[ $# == 1 && $1 == --agents ]]; then
    agents=1
elif [[ $# == 3 && $1 == --reconnects ]]; then
    if [[ ! $2 =~ ^[1-9][0-9]{0,2}$ || ! $3 =~ ^[1-9][0-9]{0,2}$ ]] ||
            (( $2 > 250 || $3 < 6 || $3 > 600 )); then
        echo 'Expected 1–250 SSH reconnects with holds of 6–600 seconds.' >&2
        exit 2
    fi
    rounds=$2
    hold=$3
    test_name=testRepeatedSSHLossRetainsOriginalShells
    exec 3>&1 1>&2
    socket=$(docker context inspect --format '{{(index .Endpoints "docker").Host}}')
    [[ $socket == unix:///* && -z ${DOCKER_HOST:-} ]] || {
        echo 'Use a local Docker context with a Unix socket and no DOCKER_HOST override.' >&2
        exit 1
    }
    revision=$(git rev-parse HEAD)
    if [[ -n $(git status --porcelain) ]]; then revision=$revision-modified; fi
elif [[ $# != 0 ]]; then
    echo 'Usage: scripts/test-workspace-ssh-mac.sh [--agents | --reconnects COUNT HOLD_SECONDS]' >&2
    exit 2
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=27.2
source scripts/rust-toolchain.sh
cargo build --workspace --locked
id=akitty-native-ssh-$(uuidgen | tr '[:upper:]' '[:lower:]')
root=$(mktemp -d /private/tmp/ak-ssh.XXXXXXXX)
container=
driver=
cleanup() {
    trap '' HUP INT TERM
    if [[ -n $driver ]]; then
        kill -TERM "$driver" 2>/dev/null || true
        wait "$driver" 2>/dev/null || true
    fi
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
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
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
    lifetime=$((900 + rounds * (hold + 90)))
    container=$(docker run -d --init --rm --network none --memory 1g --pids-limit 512 \
        "$id" --native-server "$public" --native-lifetime "$lifetime")
fi
if ! docker exec "$container" timeout 45 sh -c 'until test -e "$1"; do sleep 0.1; done' check "$ready"; then
    echo "The offline Linux SSH fixture did not start." >&2
    docker logs --tail 10 "$container" >&2 || true
    exit 1
fi
docker exec "$container" cat /run/akitty-known >"$root/known"
proxy="docker exec -i $container /usr/sbin/sshd -i -f /run/akitty-sshd.conf"
if (( rounds > 0 )); then
    [[ $container =~ ^[a-f0-9]{64}$ && $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$container") == none ]]
    digest=$(docker exec "$container" sha256sum /usr/local/bin/akitty-workspace | awk '{print $1}')
    cp scripts/workspace-ssh-fixture.py "$root/fixture.py"
    proxy="python3 -IB $root/fixture.py --proxy $container"
fi
cat >"$root/config" <<CONFIG
Host 127.0.0.1
    Port 2222
    IdentityFile $root/client
    IdentitiesOnly yes
    IdentityAgent none
    UserKnownHostsFile $root/known
    GlobalKnownHostsFile /dev/null
    ProxyCommand $proxy
CONFIG
/usr/bin/ssh -V
export AKITTY_TEST_SSH_CONFIG="$root/config" AKITTY_TEST_SSH_CLIENTS="$agents" LIBDISPATCH_COOPERATIVE_POOL_STRICT=1
options+=(--skip-build --filter "WorkspaceTests/$test_name\$")
if (( rounds > 0 )); then
    export AKITTY_TEST_SSH_ROUNDS="$rounds" AKITTY_TEST_SSH_HOLD="$hold"
    python3 -IB "$root/fixture.py" --drive "$container" "$rounds" "$hold" "${options[@]}" &
    driver=$!
    code=0
    wait "$driver" || code=$?
    driver=
    if [[ -e $root/result ]]; then cat "$root/result"; fi
    if (( code != 0 )); then exit "$code"; fi
else
    swift test "${options[@]}" 2>&1 | tee "$root/result"
fi
grep -q "$test_name.*passed" "$root/result" || {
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
if (( rounds > 0 )); then
    [[ $digest == "$(docker exec "$container" sha256sum /usr/local/bin/akitty-workspace | awk '{print $1}')" ]] ||
        { echo 'The Linux helper changed during the reconnect test.' >&2; exit 1; }
    python3 -IB scripts/check-ssh-reconnects.py "$root/reconnects.json" --stamp "$digest" "$rounds" "$hold" "$revision" >&3
fi
