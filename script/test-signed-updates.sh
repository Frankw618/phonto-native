#!/usr/bin/env bash
# Opt in explicitly. This never changes an installed app or its service.
set -Eeuo pipefail
umask 077
case "${1:-}" in
  --help|-h)
    echo 'Usage: ./script/test-signed-updates.sh --compile-only | --run'
    echo 'Only --run signs and registers a disposable user agent. Requires a pinned Apple Development identity.'
    exit 0 ;;
  --run|--compile-only) [[ $# == 1 ]] || exit 2 ;;
  *) echo 'Choose --compile-only or --run explicitly.' >&2; exit 2 ;;
esac
source "$(dirname "$0")/lib/common.sh"
fail() { echo "Signed update fixture: $*" >&2; exit 1; }
if [[ "$1" == --run ]]; then
  source "$PHONTO_ROOT/script/lib/signing.sh"
  PHONTO_SIGNING_MODE=development
  phonto_resolve_signing
  identity="$PHONTO_SIGNER"
  unset PHONTO_SIGNING_SHA1
  base="$HOME/Applications"
  [[ -d "$base" && -w "$base" && -O "$base" && "$(cd -P "$base" && pwd -P)" == "$base" ]] ||
    fail 'A physical, writable user Applications folder is required.'
else
  base="${TMPDIR:-/tmp}"
fi
root="$(mktemp -d "${base%/}/PhontoProbe-XXXXXXXXXXXX")"
bundle_id="local.frank.phonto.updatefixture.${root##*/}"
label="$bundle_id.agent"
domain="gui/$(id -u)"
app="$root/UpdateFixture.app"
helper="$app/Contents/Helpers/UpdateAgent.app"
active=false

job_absent() {
  local message code
  if message="$(/bin/launchctl print "$domain/$label" 2>&1)"; then return 1; else code=$?; fi
  phonto_launchd_job_is_absent 0 "$code" "$message" "$label" "$(id -u)"
}

manager() {
  local receipt="$root/$1-$build" count running
  # This short-lived application can exit before open -W attaches. Wait for
  # its own atomic receipt and process exit before touching the next version.
  [[ ! -e "$receipt" && ! -L "$receipt" ]] || return 1
  /usr/bin/open -n -g -j "$app" --args "$1" || return 1
  for count in {1..200}; do
    if [[ -f "$receipt" && ! -L "$receipt" ]]; then
      running="$(/bin/ps -axo comm=)" || return 1
      if ! grep -Fx "$app/Contents/MacOS/UpdateFixture" <<< "$running" >/dev/null; then
        [[ "$(cat "$receipt")" == "$2" ]] || { echo "$1: $(cat "$receipt")" >&2; return 1; }
        return 0
      fi
    fi
    sleep 0.05
  done
  echo "Missing $1 receipt or manager exit" >&2
  return 1
}

stop_agent() {
  local count pid=""
  # Finish the single receipt write and let the disposable agent exit normally.
  : > "$root/stop-$build" || return 1
  if [[ -f "$root/ready-$build" ]]; then
    pid="$(cat "$root/ready-$build")"
    [[ "$pid" =~ ^[1-9][0-9]+$ ]] || return 1
    for count in {1..100}; do
      if ! kill -0 "$pid" 2>/dev/null; then break; fi
      sleep 0.05
    done
    if kill -0 "$pid" 2>/dev/null; then return 1; fi
  fi
  manager unregister absent || return 1
  for count in {1..50}; do
    if job_absent; then active=false; return 0; fi
    sleep 0.1
  done
  return 1
}

finish() {
  local result=$?
  trap - EXIT
  if "$active" && ! stop_agent; then
    echo "Unregistration unconfirmed for $label. Preserve $app for cleanup." >&2
    exit 1
  fi
  rm -rf "$root"
  exit "$result"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

make_bundle() {
  local path="$1" executable="$2" identifier="$3" plist="$1/Contents/Info.plist"
  mkdir -p "$path/Contents/MacOS"
  cp "$root/probe-$build" "$path/Contents/MacOS/$executable"
  plutil -create xml1 "$plist"
  plutil -insert CFBundleIdentifier -string "$identifier" "$plist"
  plutil -insert CFBundleExecutable -string "$executable" "$plist"
  plutil -insert CFBundleName -string "$executable" "$plist"
  plutil -insert CFBundlePackageType -string APPL "$plist"
  plutil -insert CFBundleVersion -string "$build" "$plist"
  plutil -insert CFBundleShortVersionString -string "1.0.$build" "$plist"
  plutil -insert LSUIElement -bool true "$plist"
}

sign_bundle() {
  /usr/bin/codesign --force --timestamp=none --sign "$identity" "$1" >/dev/null 2>&1 ||
    fail "Unable to sign ${1##*/}."
  /usr/bin/codesign --verify --strict --deep "$1"
}

for build in 70 71 72; do
  /usr/bin/xcrun swiftc -swift-version 6 -parse-as-library -D "BUILD$build" -O \
    "$PHONTO_ROOT/script/fixtures/SignedUpdate.swift" -o "$root/probe-$build"
done
if [[ "$1" == --compile-only ]]; then echo 'Three update fixture programs compiled.'; exit 0; fi

/bin/launchctl print "$domain" >/dev/null
job_absent || fail 'Unable to prove the new label is unused.'
echo "Isolated service $label"
for build in 70 71 72; do
  stage="$root/next.app"
  nested="$stage/Contents/Helpers/UpdateAgent.app"
  make_bundle "$stage" UpdateFixture "$bundle_id"
  make_bundle "$nested" UpdateAgent "$label"
  mkdir -p "$stage/Contents/Library/LaunchAgents"
  plist="$stage/Contents/Library/LaunchAgents/$label.plist"
  cp "$PHONTO_ROOT/macos/PhontoApp/LaunchAgents/local.frank.phonto.manager.automation.plist" "$plist"
  plutil -replace Label -string "$label" "$plist"
  plutil -replace BundleProgram -string Contents/Helpers/UpdateAgent.app/Contents/MacOS/UpdateAgent "$plist"
  sign_bundle "$nested"
  sign_bundle "$stage"
  if [[ -e "$app" ]]; then
    for pair in "$app" "$helper"; do
      requirement="$(codesign -d -r- "$pair" 2>&1 | sed -n 's/^#\{0,1\} *designated => //p')"
      [[ -n "$requirement" ]] || fail 'Missing designated requirement.'
      codesign --verify --strict -R="$requirement" "$stage${pair#"$app"}" 2>/dev/null ||
        fail "Build $build failed the previous signing requirement."
    done
    mv "$app" "$root/previous-$build"
  fi
  mv "$stage" "$app"
  current_hash="$(codesign -dvvv "$helper" 2>&1 | sed -n 's/^CDHash=//p')"
  [[ -n "$current_hash" && "$current_hash" != "${previous_hash:-}" ]] || fail 'Expected a new agent CDHash.'
  previous_hash="$current_hash"
  active=true
  start=$SECONDS
  manager start enabled || fail "Build $build could not enable the test service."
  for count in {1..100}; do
    [[ ! -f "$root/ready-$build" ]] || break
    sleep 0.05
  done
  [[ -f "$root/ready-$build" ]] || fail "Build $build produced no agent receipt."
  pid="$(cat "$root/ready-$build")"
  [[ "$pid" =~ ^[1-9][0-9]+$ ]] || fail 'Malformed agent PID.'
  job="$(/bin/launchctl print "$domain/$label")"
  grep -Eq "^[[:space:]]*pid = $pid$" <<< "$job" || fail 'Agent PID mismatch.'
  grep -Eq '^[[:space:]]*runs = 1$' <<< "$job" || fail 'First launch was not clean.'
  grep -F "parent bundle identifier = $bundle_id" <<< "$job" >/dev/null || fail 'Wrong parent identity.'
  grep -F "parent bundle version = $build" <<< "$job" >/dev/null || fail 'Wrong parent build.'
  echo "Build $build: enabled, first launch verified, PID $pid, elapsed $((SECONDS - start))s"
  stop_agent || fail "Build $build agent did not drain or unregister."
  echo "Build $build: unregistered, launchd job absent"
done
echo 'Two consecutive Apple Development fixture upgrades passed (70 -> 71 -> 72).'
