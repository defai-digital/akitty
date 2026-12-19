#!/bin/bash
# Five local AppKit PTYs. Only the three text clients run in an offline container.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=detach
cycles=1
interval=0
if [[ ${1:-} == --interrupt ]]; then
    mode=interrupt
    shift
fi
if [[ $# == 3 && $1 == --cycles && $2 =~ ^[1-9][0-9]{0,2}$ && $3 =~ ^[1-9][0-9]{0,4}$ ]] &&
        (( $2 <= 100 && $3 <= 14400 && $2 * $3 <= 172800 )); then
    cycles=$2
    interval=$3
elif [[ $# != 0 ]]; then
    echo 'Usage: scripts/test-workspace-project.sh [--interrupt] [--cycles COUNT DETACHED_SECONDS]' >&2
    exit 2
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Apple Silicon macOS is required." >&2; exit 1; }
socket=$(docker context inspect --format '{{(index .Endpoints "docker").Host}}')
[[ $socket == unix:///* && -z ${DOCKER_HOST:-} ]] || {
    echo "Use a local Docker context with a Unix socket and no DOCKER_HOST override." >&2; exit 1
}
export MACOSX_DEPLOYMENT_TARGET=27.2
source scripts/rust-toolchain.sh
cargo build --workspace --locked
root=$(mktemp -d /private/tmp/ak-project.XXXXXXXX)
id=akitty-project-$(uuidgen | tr '[:upper:]' '[:lower:]')
container=
cleanup() {
    if [[ $? -ne 0 && -d $root/project ]]; then
        echo 'Last Mac checkpoints:' >&2
        (cd "$root/project" && for f in held-* run-* tested-* paused-* resume-* done-* failed-*; do
            if [[ -f $f ]]; then printf '  %s\n' "$f" >&2; fi
        done)
    fi
    if [[ -s $root/container ]]; then docker rm -f "$(cat "$root/container")" >/dev/null || true; fi
    if docker image inspect "$id" >/dev/null 2>&1; then
        docker image rm "$id" >/dev/null || echo "Could not remove test image $id" >&2
    fi
    rm -rf "$root"
}
trap cleanup EXIT
options=(--package-path macos --scratch-path "$root/build" --disable-automatic-resolution -Xswiftc -DAKITTY_PROJECT_FIXTURE)
swift build "${options[@]}" --build-tests
docker build --target clients -t "$id" - < scripts/workspace-ssh-loopback.Dockerfile
container=$(docker run -d --cidfile "$root/container" --name "$id" --init --network none \
    --memory 4g --pids-limit 512 --entrypoint sleep "$id" "$((600 + cycles * (interval + 130)))")
[[ $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$container") == none ]] || exit 1
curl --fail --silent --show-error --location --proto '=https' --max-time 180 \
    https://github.com/defai-digital/ax-code/releases/download/v7.31.10/ax-code-linux-arm64.tar.gz -o "$root/ax.tgz"
docker cp "$root/ax.tgz" "$container:/fixture/"
scripts/workspace-agent-input.sh | docker cp - "$container:/fixture/"
docker cp scripts/qualify-workspace-project.py "$container:/fixture/"
fixture=(python3 -IB /fixture/qualify-workspace-project.py)
if (( interval )); then fixture+=(--cycles "$cycles" "$interval"); fi
docker exec -w /fixture "$container" "${fixture[@]}" install
docker exec -du akittycheck "$container" "${fixture[@]}" serve
docker exec -u akittycheck "$container" timeout 10 sh -c 'cd && until test -s trial/url; do sleep 0.1; done'

# Run Docker in the private test home using only the selected local socket.
# No user configuration, host volumes or network access enter the container.
mkdir "$root/project"
cp scripts/check-remount.py scripts/qualify-workspace-recovery.py scripts/workspace-soak.py \
    docs/qualification/appkit-remount-1000.json "$root/project/"
{
    printf '#!/bin/bash\nset -eu\n'
    # Expand HOME only in the shell with its isolated test home.
    # shellcheck disable=SC2016
    printf 'exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" %q --host %q exec -u akittycheck %q ' \
        "$(command -v docker)" "$socket" "$container"
    printf '%q ' "${fixture[@]}"
    printf '"$@"\n'
} > "$root/project/client"
chmod 700 "$root/project/client"
turns=$((2 * cycles + 1))
# Run the recipe as one foreground job. Sourcing the loop in interactive
# macOS sh would give every short timer its own process group.
printf 'turns=%d\ninterval=%d\n' "$turns" "$interval" >"$root/project/run-role"
cat >>"$root/project/run-role" <<'ROLE'
role=$1
wait_for() {
    i=0
    while [ ! -f "$1" ]; do
        i=$((i + 1))
        [ "$i" -lt "${2:-500}" ] && [ ! -e failed ] || return 1
        sleep 0.1
    done
}
project_role() {
    case "$role" in
        1) ./client ax-code ;;
        2) ./client claude ;;
        3) ./client codex ;;
        4|5)
            turn=1
            while [ "$turn" -le "$turns" ]; do
                if [ "$role" = 4 ]; then
                    wait_for "held-$turn" && wait_for "run-$turn" || return 1
                    # An ordinary Mac shell test on the same project directory.
                    /usr/bin/python3 -IB check-remount.py appkit-remount-1000.json > "report-$turn" || return 1
                    echo "OK-tests-$turn"
                    : > "tested-$turn"
                else
                    ./client wait "$turn" || return 1
                    : > "held-$turn"
                    wait_for "run-$turn" && wait_for "tested-$turn" && ./client release "$turn" || return 1
                    echo "OK-gate-$turn"
                fi
                if [ "$interval" -gt 0 ] && [ "$((turn % 2))" -eq 0 ]; then
                    # The coordinator starts its timer only after the gate
                    # confirms three receipts. Back off until near that time.
                    if [ "$role" = 5 ]; then : > "paused-$turn"; fi
                    if [ "$interval" -gt 1 ]; then sleep "$((interval - 1))" || return 1; fi
                    wait_for "resume-$turn" 900 || return 1
                    if [ "$role" = 5 ]; then ./client resume "$turn" || return 1; fi
                fi
                turn=$((turn + 1))
            done ;;
    esac
}
project_role
ROLE
cat >"$root/project/start" <<'START'
# Interactive macOS sh can print a child setpgid warning even for one
# foreground job. Keep this private recipe in its shell's group, then
# restore the original monitor setting before the shell takes more input.
case $- in
    *m*) restore_monitor=1; set +m ;;
    *) restore_monitor=0 ;;
esac
printf '\nBEGIN-%s-%s\n' "$role" "$$"
role_result=0
/bin/sh ./run-role "$role" || role_result=$?
if [ "$restore_monitor" = 1 ]; then set -m; fi
if [ "$role_result" = 0 ]; then
    printf '\nEND-%s-%s\n' "$role" "$$"
    : > "done-$role"
else
    : > "failed-$role"
    : > failed
    return "$role_result"
fi
START
AKITTY_TEST_PROJECT="$root/project" AKITTY_TEST_PROJECT_MODE="$mode" LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 \
    AKITTY_TEST_PROJECT_CYCLES="$cycles" AKITTY_TEST_PROJECT_INTERVAL="$interval" \
    swift test "${options[@]}" --skip-build --filter 'WorkspaceTests/testThreeClientsAndTwoShellsAcrossLocalProjectDetach$' \
    2>&1 | tee "$root/result"
grep -q "^Test Case '-\[AkittyKitTests.WorkspaceTests testThreeClientsAndTwoShellsAcrossLocalProjectDetach\]' passed (" "$root/result"
if (( turns == 3 )); then turns=three; fi
grep -Fq "Verified five project shells across $mode, $turns turns and the original workspace identity." "$root/result"
docker exec -w /tmp -u akittycheck "$container" "${fixture[@]}" report
