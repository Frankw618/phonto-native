#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
output="$PHONTO_ROOT/dist/snapshots"
if [[ "${1:-}" == --help ]]; then echo 'Usage: ./script/archive_source.sh [--output DIRECTORY]'; exit 0; fi
if [[ $# == 2 && "$1" == --output ]]; then output="$2"
elif [[ $# != 0 ]]; then echo 'Expected --output DIRECTORY' >&2; exit 2; fi
phonto_log archive
phonto_support_tool
"$PHONTO_TOOL" archive "$PHONTO_ROOT" "$output"
