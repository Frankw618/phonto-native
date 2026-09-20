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
  ./script/cleanup.sh --test
  cargo fmt --check
  cargo clippy --frozen --offline --all-targets -- -D warnings
  cargo test --frozen --offline
  xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests \
    --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}"
fi
if [[ "$mode" == --full ]]; then ./script/build_and_run.sh --release --build-only; fi
if [[ "$mode" != --tests-only ]]; then
  phonto_support_tool
  "$PHONTO_TOOL" verify-bundle "$PHONTO_ROOT/dist/Phonto.app" "$PHONTO_ROOT"
  "$PHONTO_TOOL" test-installer "$PHONTO_ROOT/dist/Phonto.app"
  "$PHONTO_TOOL" test-dmg "$PHONTO_ROOT/dist/Phonto.app"
fi
echo "Passed $mode checks; actual lock-screen observations remain a manual check"
