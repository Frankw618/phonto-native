#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:---dry-run}" in
  --dry-run|--apply|--test) [[ $# -le 1 ]] || exit 2; mode="${1:---dry-run}" ;;
  --help|-h)
    echo 'Usage: ./script/cleanup.sh [--dry-run|--apply|--test]'
    echo 'Preview recognized obsolete artifacts; --apply removes them only when Phonto and build/test processes are idle.'
    echo 'Retains the candidate, current/previous releases, verified latest rollback, ten logs and bounded reusable caches.'
    echo 'Unclassified dist/target artifacts require review; recorded retention expires when their tree changes.'
    exit 0 ;;
  *) echo "Unknown cleanup option: $1" >&2; exit 2 ;;
esac
source "$(dirname "$0")/lib/common.sh"
# Keep previews and isolated tests from adding repository logs/build caches.
cleanup_temp="$(mktemp -d "${TMPDIR:-/tmp}/phonto-cleanup.XXXXXX")"
trap 'rm -rf "$cleanup_temp"' EXIT
/usr/bin/xcrun swiftc -O -module-cache-path "$cleanup_temp/module-cache" \
  "$PHONTO_ROOT"/script/support/*.swift -o "$cleanup_temp/phonto-maintenance"
if [[ "$mode" == --test ]]; then
  "$cleanup_temp/phonto-maintenance" test-cleanup
else
  "$cleanup_temp/phonto-maintenance" cleanup "$PHONTO_ROOT" "$mode"
fi
