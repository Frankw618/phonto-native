#!/usr/bin/env bash
set -Eeuo pipefail
mode="${1:---full}"
case "$mode" in
  --full|--tests-only|--bundle-only) [[ $# -le 1 ]] || exit 2 ;;
  --help|-h) echo 'Usage: ./script/check.sh [--full|--tests-only|--bundle-only]'; exit 0 ;;
  *) echo "Unknown check mode: $mode" >&2; exit 2 ;;
esac
source "$(dirname "$0")/lib/common.sh"
cd "$PHONTO_ROOT"
phonto_log check
phonto_require_rust
if [[ "$mode" != --bundle-only ]]; then
  xcrun swift -module-cache-path "$PHONTO_ROOT/target/localization-check-cache" "$PHONTO_ROOT/script/check_localization.swift"
  ./script/test-launchd-state.sh
  /bin/bash ./script/test-build-lock.sh
  /bin/bash ./script/test-signing.sh
  ./script/test-signed-updates.sh --compile-only
  /bin/bash ./script/test-support-tool-cache.sh
  ./script/cleanup.sh --test
  cargo fmt --check
  cargo clippy --frozen --offline --all-targets -- -D warnings
  cargo test --frozen --offline
  swift_tests=(xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests
               --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}")
  # Each of these tests must get scheduled on the main actor within its real
  # deadline. Keep all assertions and the original stop/thumbnail timeouts.
  timing_cases='automationOverviewAndFullEditorFitNativeSizes|launchRecoveryStopWaitsForTransientRulesLeaseThenUnregisters|cancellingCallerDuringDrainDoesNotCancelDrainOrRegisterANewOptIn|editorConfirmation'
  "${swift_tests[@]}" --skip "NativePlaybackTests|$timing_cases"
  "${swift_tests[@]}" --skip-build --no-parallel --filter "$timing_cases"
  # Native playback also owns shared AppKit and AVFoundation resources.
  "${swift_tests[@]}" --skip-build --filter NativePlaybackTests
fi
if [[ "$mode" == --full ]]; then ./script/build_and_run.sh --release --build-only; fi
if [[ "$mode" != --tests-only ]]; then
  phonto_support_tool
  "$PHONTO_TOOL" verify-bundle "$PHONTO_ROOT/dist/Phonto.app" "$PHONTO_ROOT"
  (
    source "$PHONTO_ROOT/script/lib/development-app.sh"
    fixture="$(mktemp -d "${TMPDIR:-/tmp}/phonto-development.XXXXXX")"
    trap 'rm -rf "$fixture"' EXIT
    phonto_make_development_app "$PHONTO_ROOT/dist/Phonto.app" "$fixture/Phonto Development.app"
    cmp "$fixture/Phonto Development.app/Contents/Helpers/phonto" "$PHONTO_ROOT/dist/Phonto.app/Contents/Helpers/phonto"
  )
  "$PHONTO_TOOL" test-installer "$PHONTO_ROOT/dist/Phonto.app"
  "$PHONTO_TOOL" test-dmg "$PHONTO_ROOT/dist/Phonto.app"
fi
echo "Passed $mode checks; actual lock-screen observations remain a manual check"
