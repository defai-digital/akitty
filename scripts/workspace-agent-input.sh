#!/bin/bash
# Stream verified-client test inputs only to the disposable test container.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d "${TMPDIR:-/tmp}/ak-cli.XXXXXXXX")
trap 'rm -rf "$root"' EXIT
(
    cd "$root"
    npm pack --ignore-scripts --prefer-offline --silent --registry=https://registry.npmjs.org/ \
        @anthropic-ai/claude-code-linux-arm64@2.1.346 @openai/codex@0.177.4-linux-arm64 >&2
    mv anthropic-ai-claude-code-linux-arm64-2.1.346.tgz claude.tgz
    mv openai-codex-0.177.4-linux-arm64.tgz codex.tgz
)
# Send only the fixture and the two archives. No host volumes, inherited
# credentials, published ports or persistent package installation.
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C scripts qualify-workspace-agents.py \
    workspace-soak.py workspace-ssh-loopback.py -C "$root" claude.tgz codex.tgz
