#!/bin/bash
# Exercise AppKit and the Linux helper together without a user SSH config or a published port.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=27.2
source scripts/rust-toolchain.sh
cargo build --workspace --locked
id=akitty-native-ssh-$(uuidgen | tr '[:upper:]' '[:lower:]')
root=$(mktemp -d /private/tmp/ak-ssh.XXXXXXXX)
container=
cleanup() {
    if [[ -n $container ]]; then docker stop -t 2 "$container" >/dev/null || true; fi
    docker image rm "$id" >/dev/null 2>&1 || true
    if [[ -f $root/akitty-workspace ]]; then rm "$root/akitty-workspace"; fi
    rmdir "$root"
}
trap cleanup EXIT
git archive HEAD Cargo.toml Cargo.lock rust-toolchain.toml crates     scripts/workspace-soak.py scripts/workspace-ssh-loopback.py scripts/workspace-ssh-loopback.Dockerfile |
    docker build -f scripts/workspace-ssh-loopback.Dockerfile -t "$id" -
container=$(docker run -d --init --rm --network none "$id" --native-server)
for ((n=0; n<50; n++)); do
    if docker exec "$container" test -s /run/akitty-loopback; then break; fi
    sleep 0.1
done
docker exec "$container" test -s /run/akitty-loopback
cat >"$root/akitty-workspace" <<'SCRIPT'
#!/bin/bash
set -eu
[[ $# == 1 && $1 == relay ]]
exec docker exec -i "$AKITTY_TEST_SSH_CONTAINER" python3 /fixture/workspace-ssh-loopback.py --native-relay
SCRIPT
chmod 700 "$root/akitty-workspace"
AKITTY_TEST_SSH_CONTAINER="$container" AKITTY_TEST_SSH_RELAY="$root/akitty-workspace" LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --package-path macos --filter 'WorkspaceTests/testAppIntentsAndSSHReviewWithLinuxPTY$'
