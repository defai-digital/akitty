#!/bin/bash
# Real CLI binaries run only inside the offline Linux ARM64 workspace fixture.
set -euo pipefail
cd "$(dirname "$0")/.."
image=${AKITTY_SSH_TEST_IMAGE:-akitty-workspace-check}
[[ $(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image") == linux/arm64 ]] || {
    echo "Build the ARM64 workspace test image described in CONTRIBUTING.md first." >&2
    exit 1
}
scripts/workspace-agent-input.sh |
    docker run -i --init --rm --network none --memory 3200m --pids-limit 512 \
        --entrypoint /bin/sh "$image" -ec '
            cd /fixture
            tar --no-same-owner -xf -
            exec python3 -B qualify-workspace-agents.py "$@"
        ' fixture "$@"
