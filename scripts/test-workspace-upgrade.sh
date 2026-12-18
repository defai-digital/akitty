#!/bin/bash
# Keep the old daemon and its matching shell resources together. The
# current test client must negotiate capabilities with that exact build.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Apple Silicon macOS is required.' >&2; exit 1; }
previous=62e5da181d362ba43582e6447f139e97dedae13e
git cat-file -e "$previous^{commit}" || { echo 'Fetch the v2.7.3 commit first.' >&2; exit 1; }
source scripts/rust-toolchain.sh
export MACOSX_DEPLOYMENT_TARGET=27.2
cargo build --workspace --locked
mkdir -p build
snapshot=$(mktemp -d "$PWD/build/review-upgrade.XXXXXXXX")
trap 'rm -rf "$snapshot"' EXIT
git archive "$previous" | tar -xf - -C "$snapshot"
(
    cd "$snapshot"
    cargo build --locked --target-dir target -p akitty-core --bin akitty-workspace
)
printf 'Previous workspace sources: %s\n' "$previous"
shasum -a 256 "$snapshot/target/debug/akitty-workspace"
export AKITTY_TEST_273_BUILD="$snapshot" LIBDISPATCH_COOPERATIVE_POOL_STRICT=1
swift test --package-path macos --disable-automatic-resolution \
    --filter WorkspaceApprovalTests/testReviewServiceRestartRestoresOnlySummariesAndNeverReplaysWork \
    2>&1 | tee "$snapshot/test.log"
grep -qF 'Executed 1 test, with 0 failures' "$snapshot/test.log" || { echo 'Missing upgrade test result.' >&2; exit 1; }
