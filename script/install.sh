#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
candidate="$PHONTO_ROOT/dist/Phonto.app"
target="/Applications/Phonto.app"
backups="$PHONTO_ROOT/dist/install-backups"
state_root="$HOME/Library/Application Support/Phonto"
state_explicit=false
rollback=false
while (( $# )); do
  case "$1" in
    --source|--target|--backups|--state-root)
      [[ $# -ge 2 ]] || { echo "Missing value for $1" >&2; exit 2; }
      case "$1" in --source) candidate="$2" ;; --target) target="$2" ;; --backups) backups="$2" ;; --state-root) state_root="$2"; state_explicit=true ;; esac
      shift 2 ;;
    --rollback) rollback=true; shift ;;
    --help|-h) echo 'Usage: ./script/install.sh [--source APP] [--target APP --state-root DIR] [--backups DIR] [--rollback]'; exit 0 ;;
    *) echo "Unknown install option: $1" >&2; exit 2 ;;
  esac
done
if [[ "$target" != /Applications/Phonto.app ]] && ! "$state_explicit"; then
  echo 'A custom installation target requires an explicit --state-root; use an isolated state directory for fixtures.' >&2
  exit 2
fi
phonto_log install
phonto_require_idle
phonto_support_tool
if "$rollback"; then
  "$PHONTO_TOOL" rollback "$target" "$backups" "$state_root"
else
  config="$(plutil -extract configuration raw "$candidate/Contents/Resources/BuildManifest.json")"
  [[ "$config" == release ]] || { echo 'Installation requires a verified --release build' >&2; exit 1; }
  # A public packaging override cannot silently change a personal installation.
  # Rollback above remains bound to the previous verified receipt.
  if [[ "$target" == /Applications/Phonto.app ]]; then
    pin="$PHONTO_ROOT/.codex/apple-development.sha1"
    current="$(plutil -extract signing_mode raw "$target/Contents/Resources/BuildManifest.json" 2>/dev/null || true)"
    if [[ -e "$pin" || -L "$pin" || "$current" == development ||
          "${PHONTO_SIGNING_MODE-}" == development || -n "${PHONTO_SIGNING_SHA1-}" ]]; then
      source "$PHONTO_ROOT/script/lib/signing.sh"
      PHONTO_SIGNING_MODE=development
      phonto_resolve_signing
      "$PHONTO_TOOL" verify-personal-signing "$candidate"
    fi
  fi
  "$PHONTO_TOOL" install "$candidate" "$target" "$backups" "$state_root"
fi
