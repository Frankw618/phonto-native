#!/usr/bin/env bash
# Pure classification only. The caller first verifies the GUI domain is readable.

# The optional query function is an isolated-fixture seam; production callers
# always use the exact system pgrep command and never accept a CLI override.
phonto_require_idle_processes() {
  local query="${1:-/usr/bin/pgrep}" process status
  for process in PhontoManager PhontoAutomationAgent PhontoUninstaller phonto; do
    if "$query" -x "$process" >/dev/null 2>&1; then
      echo "$process is running. Finish the operation and quit Phonto before replacing a build." >&2
      return 1
    else
      status=$?
      [[ "$status" == 1 ]] || { echo "Cannot inspect $process processes; refusing replacement" >&2; return 1; }
    fi
  done
}

phonto_launchd_job_is_absent() {
  local domain_status="$1" lookup_status="$2" output="$3" label="$4" user_id="$5"
  local line expected found=false
  [[ "$domain_status" == 0 && "$lookup_status" == 113 && "$user_id" =~ ^[0-9]+$ ]] || return 1
  expected="Could not find service \"$label\" in domain for user gui: $user_id"
  while IFS= read -r line; do
    case "$line" in
      "$expected") found=true ;;
      ''|'Bad request.') ;;
      *) return 1 ;;
    esac
  done <<< "$output"
  "$found"
}
