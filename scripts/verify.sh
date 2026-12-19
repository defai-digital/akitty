#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin ]] || { echo 'macOS is required.' >&2; exit 1; }
source scripts/rust-toolchain.sh
export MACOSX_DEPLOYMENT_TARGET=27.2
python3 scripts/test_rust_toolchain.py
cargo build --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
cargo test --locked -p akitty-core --example esctest_grid
# Exercise all 32 workspaces after the other PTY suites have released their shells.
cargo test --locked -p akitty-core --test workspaces full_daemon_reattachment -- --ignored --nocapture
python3 scripts/test_workspace_soak.py
python3 scripts/test_esctest.py
python3 scripts/check-engine-source.py
AKITTY_VT_CLIPPY=1 bash scripts/build-vt-wasm.sh
node scripts/test-vt-wasm.ts
# Different compiler or linker distributions can produce different bytes. Test both when they do.
if ! cmp -s build/akitty-vt.wasm packages/akitty-web/akitty-vt.wasm; then
    node scripts/test-vt-wasm.ts packages/akitty-web/akitty-vt.wasm
fi
quality_run_dir=$(mktemp -d "$PWD/build/quality-smoke.XXXXXX")
bash scripts/benchmark.sh --samples 3 --rounds 2 --output "$quality_run_dir/benchmark.json"
node --test scripts/benchmark-vt.test.ts
npm ci --ignore-scripts
npm run build
npm test
cmp include/akitty.h macos/Bridge/akitty.h
clang -Wall -Wextra -Werror "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" -I include scripts/abi-smoke.c -L target/debug -lakitty_core -framework Security -framework Foundation -o build/abi-smoke
build/abi-smoke
clang -Wall -Wextra -Werror "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" -I include scripts/sdk-abi-smoke.c -L target/debug -lakitty_core -framework Security -framework Foundation -o build/sdk-abi-smoke
npm ci --ignore-scripts --prefix packages/akitty-sdk
AKITTY_SDK_ABI_SMOKE="$PWD/build/sdk-abi-smoke" npm --prefix packages/akitty-sdk test
npm ci --ignore-scripts --prefix packages/akitty-web
npm --prefix packages/akitty-web run type-check
npm --prefix packages/akitty-web test
npm --prefix packages/akitty-web run test:standalone
npm --prefix packages/akitty-web exec -- playwright install chromium firefox webkit
npm --prefix packages/akitty-web run test:browser
# AppKit can keep animation workers alive across tests when the display is
# locked. Give each window-heavy group its own process so delayed animations
# cannot starve session cleanup in the next group. The approval suite on
# its own can saturate the worker pool, so split it into complementary
# filters. Run ungrouped tests first.
window_groups=(
    'AkittyKitTests[.]Agent'
    'AkittyKitTests[.](Akitty|CalmChrome|SiriIntent)Tests/'
    'AkittyKitTests[.](Tab|Window)'
    'AkittyKitTests[.]WorkspaceApprovalTests/test[A-P]'
    'AkittyKitTests[.]WorkspaceApprovalTests/(?!test[A-P])'
    'AkittyKitTests[.]Workspace(?!ApprovalTests/)'
)
settings_ax_test='AgentAccessibilityAuditTests/testAgentsSettingsTabReadsEveryAgentAndNamesEveryControl$'
workspace_ax_test='WorkspaceAccessibilityTests/testSystemAccessibilityForWorkspaceSelectionStatusAndReview$|WorkspaceTests/testSystemAccessibilityReadsOnlyVisibleWorkspacePanes$'
saved_approval_test='AgentDecisionTests/testAlwaysAllowPersistsOnlyTheExactRequestAndCanBeCleared$'
grouped_tests=$(IFS='|'; echo "${window_groups[*]}")
isolated_tests="$settings_ax_test|$workspace_ax_test|$saved_approval_test"
swift test --package-path macos --skip "$grouped_tests|$isolated_tests"
for group in "${window_groups[@]}"; do
    swift test --skip-build --package-path macos --filter "$group" --skip "$isolated_tests"
done
swift test --skip-build --package-path macos --filter "$saved_approval_test"
# Exercise parallel approvals again with a constrained cooperative executor.
strict_tests=(
    'TerminalToolsTests/testDifferentPanesWaitTogetherAndSamePaneStaysBusy$'
    'AgentRequestTests/testNewPaneCompanionRequiresItsOwnApprovalAndReturnsOnlyTheNewTarget$'
    'AgentEventStoreTests/testRestartAcceptsRequestsWhileOldHandlerIsStillSuspended$'
    'WorkspaceApprovalTests/testReclaimAndServiceStopCancelPendingAndQueuedCommands$'
    'WorkspaceApprovalTests/testAttachIntentInterruptsAStalledListAndAttach$'
    'WorkspaceApprovalTests/testOverviewCancelAndCloseInterruptAStalledCatalogWithoutDetachingTheLiveWindow$'
    'WorkspaceApprovalTests/testDaemonReplacementRetiresEveryTabAndRequiresANewReviewForTheSameName$'
    'WorkspaceApprovalTests/testUnselectedReviewTabExpiresOrDetachesWithoutTakingFocusOrInput$'
    'WorkspaceApprovalTests/testHistoryCancelsOnlyTheSelectedWaitingWorkspaceRequest$'
    'WorkspaceApprovalTests/testCancellingTheHeadLeavesTheWindowAndNextWorkspaceRequestAlone$'
    'WorkspaceApprovalTests/testCancellingAQueuedPermissionReturnsNoHookAnswer$'
    'WorkspaceTests/testWorkspacePaneLabelAcceptsSaveDuringUnrelatedWriteAndDrainsOnQuit$'
    'WorkspaceTests/testWorkspacePaneLabelClearStillCommitsWhenAWriteStartsDuringConfirmation$'
)
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build --package-path macos \
    --filter "$(IFS='|'; echo "${strict_tests[*]}")"
bash scripts/test-native-trace.sh
native_bin=$(swift build --package-path macos --show-bin-path)
# Build and link both sides, including the intent metadata, without
# launching the fixture or requesting UI Automation on the build host.
bash scripts/test-app-intents.sh --build-only
# Catch API drift in the opt-in native probe without opening a benchmark window.
swiftc -typecheck -target "$(uname -m)-apple-macos${MACOSX_DEPLOYMENT_TARGET}" -swift-version 5 \
    -parse-as-library -I "$native_bin" -I macos/Bridge -F "$native_bin" \
    -D PROBE_WORKSPACE -D PROBE_GROUPED -D PROBE_PLACEMENT -D PROBE_HAS_UPDATES -D PROBE_BACKGROUND -D PROBE_DIRECT_HINTS \
    benchmarks/native-pipeline.swift benchmarks/native-input-trace.swift benchmarks/workspace-pipeline.swift \
    benchmarks/workspace-trace.swift benchmarks/workspace-resources.swift
clang -fsyntax-only -Wall -Wextra -Werror benchmarks/workspace-producer.c
clang -fsyntax-only -Wall -Wextra -Werror benchmarks/workspace-counter.c
python3 scripts/test_mcp.py --cli "$native_bin/akitty-agent"
python3 scripts/test_shell_integration.py
python3 scripts/test_agent_demo.py
python3 scripts/test_public.py
python3 scripts/test_r2_release.py
python3 scripts/test_prepare_release.py
python3 scripts/test_siri_metadata.py
python3 scripts/test_workspace_reports.py
python3 -B scripts/test_web_source.py
python3 scripts/test_workspace_benchmarks.py
python3 scripts/test_workspace_counter.py
python3 scripts/test_workspace_diagnostics.py
python3 scripts/test_workspace_agents.py
bash scripts/test_install.sh
python3 scripts/check_public.py
python3 scripts/check_public.py --messages HEAD
# These tests finish launching the application and change its activation policy.
swift test --skip-build --package-path macos --filter "$workspace_ax_test"
swift test --skip-build --package-path macos --filter "$settings_ax_test"
