#!/usr/bin/env bash
# Only exercise an isolated checkout and a synthetic log stream.
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/phonto-build-lock.XXXXXX")"
trap 'rm -r -- "$fixture"' EXIT
mkdir -p "$fixture/script/lib"
cp "$PHONTO_ROOT/script/build_and_run.sh" "$fixture/script/"
cp "$PHONTO_ROOT"/script/lib/{common,signing,launchd-state}.sh "$fixture/script/lib/"
PHONTO_ROOT="$fixture"
entry="$fixture/script/build_and_run.sh"
exec 9< "$entry"
/usr/bin/lockf -s -t 0 9
if result="$(/bin/bash "$entry" --release --build-only 9<&- 2>&1)"; then
  echo 'A second build unexpectedly entered the same checkout.' >&2
  exit 1
fi
[[ "$result" == *"Cannot acquire the Phonto build lock"* && ! -e "$fixture/dist" ]] || {
  echo 'A competing build must stop before opening a log or touching the candidate.' >&2
  exit 1
}
exec 9<&-
# Simulate the handoff to --logs. The logger is still consuming output when
# a fresh descriptor must be able to lock the same file.
(
  exec 9< "$entry"
  /usr/bin/lockf -s -t 0 9
  phonto_log build
  exec 9<&-
  exec 8< "$entry"
  /usr/bin/lockf -s -t 2 8 || { echo 'Build lock outlived the build.' >&2; exit 1; }
  echo 'Build lock released while logging.'
) | cat
