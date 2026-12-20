#!/usr/bin/env bash
# Synthetic preference failures must be rejected before any signing operation.
set -Eeuo pipefail
source "$(dirname "$0")/lib/signing.sh"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/phonto-signing-tests.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
PHONTO_ROOT="$fixture"
mkdir "$fixture/.codex"
pin="$fixture/.codex/apple-development.sha1"
unset PHONTO_SIGNING_MODE PHONTO_SIGNING_SHA1
expect_failure() {
  if (phonto_resolve_signing) 2>/dev/null; then
    echo 'Unsafe certificate selection accepted' >&2; exit 1
  fi
}
(phonto_resolve_signing; [[ "$PHONTO_SIGNER" == - && "$PHONTO_SIGNING_MODE" == adhoc ]])
PHONTO_SIGNING_MODE=development expect_failure
PHONTO_SIGNING_MODE=unsupported expect_failure
PHONTO_SIGNING_MODE=adhoc PHONTO_SIGNING_SHA1=invalid expect_failure
printf 'Apple Development: ambiguous\n' > "$pin"
expect_failure
printf '%040d\n' 0 > "$pin"
expect_failure
PHONTO_SIGNING_SHA1="$(printf '%040d' 1)" expect_failure
(PHONTO_SIGNING_MODE=adhoc; phonto_resolve_signing; [[ "$PHONTO_SIGNER" == - ]])
mv "$pin" "$fixture/other"
ln -s "$fixture/other" "$pin"
expect_failure
echo 'Signing selection fixtures passed.'
