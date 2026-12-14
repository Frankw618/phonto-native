#!/usr/bin/env bash
# Synthetic tool sources only; never modify the real support sources or SDK.
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/phonto-support-cache.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
PHONTO_ROOT="$fixture"
mkdir -p "$fixture/script/support"
printf 'print("first")\n' > "$fixture/script/support/main.swift"
phonto_support_tool
[[ "$("$PHONTO_TOOL")" == first ]]
identity="$(/usr/bin/stat -f '%i:%m:%c' "$PHONTO_TOOL")"
phonto_support_tool
[[ "$(/usr/bin/stat -f '%i:%m:%c' "$PHONTO_TOOL")" == "$identity" ]]
printf 'print("second")\n' > "$fixture/script/support/main.swift"
phonto_support_tool
[[ "$("$PHONTO_TOOL")" == second ]]
printf 'tampered' >> "$PHONTO_TOOL"
phonto_support_tool
[[ "$("$PHONTO_TOOL")" == second ]]
checksum="$(/usr/bin/shasum -a 256 "$PHONTO_TOOL")"
printf 'invalid swift source\n' > "$fixture/script/support/main.swift"
if (phonto_support_tool) > "$fixture/expected-build-error.log" 2>&1; then
  echo 'Invalid support source unexpectedly built' >&2; exit 1
fi
[[ "$(/usr/bin/shasum -a 256 "$PHONTO_TOOL")" == "$checksum" ]]
echo 'Support tool cache fixtures passed: reuse, source invalidation, payload mismatch, failed build preservation'
