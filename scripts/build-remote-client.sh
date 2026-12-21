#!/usr/bin/env bash
set -euo pipefail

out=${1:-build/remote/remote.js}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$(dirname "$out")"
"$root/node_modules/.bin/esbuild" "$root/packages/akitty-web/lib/remote/main.ts" \
  --bundle \
  --minify \
  --format=iife \
  --platform=browser \
  --target=es2020 \
  --legal-comments=none \
  --outfile="$out"
