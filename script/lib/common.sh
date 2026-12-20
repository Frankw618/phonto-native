#!/usr/bin/env bash
# Shared, explicit toolchain selection. Sourcing never installs or stops anything.
set -Eeuo pipefail
PHONTO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$PHONTO_ROOT/script/lib/launchd-state.sh"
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
  # Only the build owns fd 9. The logger can outlive it in --logs or --debug.
  exec > >(exec 9<&-; exec tee -a "$PHONTO_LOG_FILE") 2>&1
  printf 'Xcode: %s\nSDK: %s\nLog: %s\n' "$DEVELOPER_DIR" "$PHONTO_SDK_VERSION" "$PHONTO_LOG_FILE"
}

phonto_require_idle() {
  local status state domain user_id service_output service_label probe_temp
  phonto_require_idle_processes || return $?
  # The domain's disabled-services preferences can retain a label after the
  # actual job is unregistered. Check domain access, then inspect the exact job.
  user_id="$(/usr/bin/id -u)"
  domain="gui/$user_id"
  if ! /bin/launchctl print "$domain" >/dev/null 2>&1; then
    echo 'Cannot inspect user background services; refusing replacement' >&2
    exit 1
  fi
  for service_label in local.frank.phonto.manager.automation local.frank.phonto.manager.location-probe; do
    if service_output="$(/bin/launchctl print "$domain/$service_label" 2>&1)"; then
      echo 'A Phonto automation or location-probe service is still registered. Disable it before replacing a build.' >&2
      exit 1
    else
      status=$?
      if ! phonto_launchd_job_is_absent 0 "$status" "$service_output" "$service_label" "$user_id"; then
        echo 'Cannot establish whether a Phonto background job is absent; refusing replacement' >&2
        exit 1
      fi
    fi
  done
  # A probe waiting for approval may not yet have a launchd job. Its ticket is
  # retained until explicit cleanup, so absence of a loaded job is insufficient.
  if ! probe_temp="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)" || [[ "$probe_temp" != /* ]]; then
    echo 'Cannot inspect isolated location-probe state; refusing replacement' >&2
    exit 1
  fi
  for probe_temp in "$probe_temp" "${TMPDIR:-$probe_temp}"; do
    state="${probe_temp%/}/phonto-location-probe-$user_id"
    if [[ -e "$state" || -L "$state" ]]; then
      echo 'A location probe has retained state. Finish its explicit cleanup before replacing a build.' >&2
      exit 1
    fi
  done
  state="$HOME/Library/Application Support/Phonto/automation/service-state.json"
  if [[ -e "$state" || -L "$state" ]]; then
    [[ ! -L "$state" ]] || { echo 'Automation service state is a symbolic link; refusing replacement' >&2; exit 1; }
    if ! status="$(/usr/bin/plutil -extract registered raw "$state" 2>/dev/null)"; then
      echo 'Cannot inspect automation registration state; refusing replacement' >&2
      exit 1
    fi
    [[ "$status" == false ]] || { echo 'Disable Phonto automation before replacing a build' >&2; exit 1; }
  fi
}

phonto_require_rust() {
  command -v cargo >/dev/null || { echo 'Cargo is unavailable; no tools will be installed automatically' >&2; exit 1; }
  command -v rustc >/dev/null || { echo 'Rust is unavailable' >&2; exit 1; }
  [[ -f "$PHONTO_ROOT/Cargo.lock" && -f "$PHONTO_ROOT/.cargo/config.toml" && -d "$PHONTO_ROOT/vendor" ]] || {
    echo 'Missing locked, vendored dependency snapshot; refusing network fallback' >&2; exit 1;
  }
}

phonto_support_key() {
  local compiler
  compiler="$(/usr/bin/xcrun --find swiftc)" || return
  {
    /usr/bin/xcrun swiftc --version 2>&1 || return
    printf '%s\n' "$compiler" "$SDKROOT" "$PHONTO_SDK_VERSION" '-O -module-cache-path'
    /usr/bin/stat -Lf '%d:%i:%z:%m:%c' "$compiler" "$SDKROOT" || return
    /usr/bin/shasum -a 256 "$SDKROOT/SDKSettings.plist" "$PHONTO_ROOT"/script/support/*.swift || return
  } | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}

phonto_support_tool() {
  local out="$PHONTO_ROOT/target/maintenance-tools" key cached_key cached_binary actual
  mkdir -p "$out"
  PHONTO_TOOL="$out/phonto-maintenance"
  key="$(phonto_support_key)" || return
  if [[ -x "$PHONTO_TOOL" && ! -L "$PHONTO_TOOL" && -f "$out/build-key" && ! -L "$out/build-key" ]]; then
    read -r cached_key cached_binary < "$out/build-key" || true
    actual="$(/usr/bin/shasum -a 256 "$PHONTO_TOOL" | /usr/bin/awk '{print $1}')"
    if [[ "$cached_key" == "$key" && "$cached_binary" == "$actual" ]]; then return; fi
  fi
  # Publish only a complete tool built from unchanged inputs. A content-bound
  # sidecar also detects interrupted/concurrent publication and local tampering.
  (
    staged="$(mktemp "$out/.support.XXXXXX")" || exit 1
    trap 'rm -f "$staged" "$staged.key"' EXIT
    /usr/bin/xcrun swiftc -O -module-cache-path "$out/module-cache" \
      "$PHONTO_ROOT"/script/support/*.swift -o "$staged" || exit 1
    [[ "$(phonto_support_key)" == "$key" ]] || { echo 'Support sources or tools changed during compilation' >&2; exit 1; }
    payload_hash="$(/usr/bin/shasum -a 256 "$staged" | /usr/bin/awk '{print $1}')" || exit 1
    printf '%s %s\n' "$key" "$payload_hash" > "$staged.key" || exit 1
    mv -f "$staged" "$PHONTO_TOOL" || exit 1
    mv -f "$staged.key" "$out/build-key" || exit 1
  )
}
