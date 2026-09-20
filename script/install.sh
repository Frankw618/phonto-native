#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
candidate="$PHONTO_ROOT/dist/Phonto.app"
target="/Applications/Phonto.app"
backups="$PHONTO_ROOT/dist/install-backups"
rollback=false
while (( $# )); do
  case "$1" in
    --source|--target|--backups)
      [[ $# -ge 2 ]] || { echo "Missing value for $1" >&2; exit 2; }
      case "$1" in --source) candidate="$2" ;; --target) target="$2" ;; --backups) backups="$2" ;; esac
      shift 2 ;;
    --rollback) rollback=true; shift ;;
    --help|-h) echo 'Usage: ./script/install.sh [--source APP] [--target APP] [--backups DIR] [--rollback]'; exit 0 ;;
    *) echo "Unknown install option: $1" >&2; exit 2 ;;
  esac
done
phonto_log install
phonto_require_idle
phonto_support_tool
if "$rollback"; then
  "$PHONTO_TOOL" rollback "$target" "$backups"
else
  config="$(plutil -extract configuration raw "$candidate/Contents/Resources/BuildManifest.json")"
  [[ "$config" == release ]] || { echo 'Installation requires a verified --release build' >&2; exit 1; }
  "$PHONTO_TOOL" install "$candidate" "$target" "$backups"
fi
