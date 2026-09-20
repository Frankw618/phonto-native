#!/usr/bin/env bash
# Shared, explicit toolchain selection. Sourcing never installs or stops anything.
set -Eeuo pipefail
PHONTO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export DEVELOPER_DIR="${PHONTO_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[[ "$(uname -s)" == Darwin ]] || { echo 'Phonto requires macOS' >&2; exit 1; }
[[ -d "$DEVELOPER_DIR" ]] || { echo "Missing reviewed Xcode installation: $DEVELOPER_DIR" >&2; exit 1; }
export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
[[ -d "$SDKROOT" ]] || { echo 'macOS SDK unavailable' >&2; exit 1; }
PHONTO_SDK_VERSION="$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
PHONTO_SWIFT_LINK=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDKROOT")
PHONTO_LOG_FILE=""

phonto_log() {
  mkdir -p "$PHONTO_ROOT/dist/logs"
  PHONTO_LOG_FILE="$PHONTO_ROOT/dist/logs/$1-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
  exec > >(tee -a "$PHONTO_LOG_FILE") 2>&1
  printf 'Xcode: %s\nSDK: %s\nLog: %s\n' "$DEVELOPER_DIR" "$PHONTO_SDK_VERSION" "$PHONTO_LOG_FILE"
}

phonto_require_idle() {
  local process status
  for process in PhontoManager phonto; do
    if /usr/bin/pgrep -x "$process" >/dev/null 2>&1; then
      echo "$process is running. Finish the operation and quit Phonto before replacing a build." >&2
      exit 1
    else
      status=$?
      [[ "$status" == 1 ]] || { echo "Cannot inspect $process processes; refusing replacement" >&2; exit 1; }
    fi
  done
}

phonto_require_rust() {
  command -v cargo >/dev/null || { echo 'Cargo is unavailable; no tools will be installed automatically' >&2; exit 1; }
  command -v rustc >/dev/null || { echo 'Rust is unavailable' >&2; exit 1; }
  [[ -f "$PHONTO_ROOT/Cargo.lock" && -f "$PHONTO_ROOT/.cargo/config.toml" && -d "$PHONTO_ROOT/vendor" ]] || {
    echo 'Missing locked, vendored dependency snapshot; refusing network fallback' >&2; exit 1;
  }
}

phonto_support_tool() {
  local out="$PHONTO_ROOT/target/maintenance-tools"
  mkdir -p "$out"
  /usr/bin/xcrun swiftc -O -module-cache-path "$out/module-cache" \
    "$PHONTO_ROOT"/script/support/*.swift -o "$out/phonto-maintenance"
  PHONTO_TOOL="$out/phonto-maintenance"
}
