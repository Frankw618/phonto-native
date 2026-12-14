#!/usr/bin/env bash
# No launchctl invocation, service mutation, process inspection, or user state.
set -Eeuo pipefail
source "$(dirname "$0")/lib/launchd-state.sh"
label=local.frank.phonto.manager.automation
fixture_uid=12345
missing=$'Bad request.\nCould not find service "local.frank.phonto.manager.automation" in domain for user gui: 12345'
assert_absent() {
  if ! phonto_launchd_job_is_absent "$@"; then
    echo 'Expected a confirmed missing job' >&2; exit 1
  fi
}
assert_blocked() {
  if phonto_launchd_job_is_absent "$@"; then
    echo 'Uncertain or present job was classified as absent' >&2; exit 1
  fi
}
# A readable domain may retain `label => enabled` in its disabled preference
# table. That table is deliberately not passed into exact-job classification.
domain_preferences='disabled services = { "local.frank.phonto.manager.automation" => enabled }'
[[ "$domain_preferences" == *"$label"* ]]
assert_absent 0 113 "$missing" "$label" "$fixture_uid"
assert_blocked 0 0 "$domain_preferences" "$label" "$fixture_uid"
assert_blocked 1 113 "$missing" "$label" "$fixture_uid"
assert_blocked 0 1 'Operation not permitted' "$label" "$fixture_uid"
assert_blocked 0 113 'Operation not permitted' "$label" "$fixture_uid"
assert_blocked 0 113 "$missing" other.service "$fixture_uid"
assert_blocked 0 113 "$missing" "$label" 1234
assert_blocked 0 113 "$missing" "$label" 123456
assert_blocked 0 113 "$missing" "$label" invalid
assert_blocked 0 113 "$missing"$'\nOperation not permitted' "$label" "$fixture_uid"
assert_blocked 0 113 'Bad request.' "$label" "$fixture_uid"
assert_blocked 0 3 "$missing" "$label" "$fixture_uid"
probe_label=local.frank.phonto.manager.location-probe
probe_missing=$'Bad request.\nCould not find service "local.frank.phonto.manager.location-probe" in domain for user gui: 12345'
assert_absent 0 113 "$probe_missing" "$probe_label" "$fixture_uid"
assert_blocked 0 0 'state = running' "$probe_label" "$fixture_uid"
assert_blocked 0 113 "$missing" "$probe_label" "$fixture_uid"

# Exercise the production process gate using an injected status query, never
# starting an application or inspecting the host's real process list.
fixture_running_process=PhontoUninstaller
fixture_query_status=1
fixture_pgrep() {
  [[ "$1" == -x ]] || return 2
  if [[ "$2" == "$fixture_running_process" ]]; then return 0; fi
  return "$fixture_query_status"
}
if phonto_require_idle_processes fixture_pgrep; then
  echo 'Running independent uninstaller was accepted by replacement gate' >&2; exit 1
fi
fixture_running_process=unrelated-process
phonto_require_idle_processes fixture_pgrep
fixture_query_status=2
if phonto_require_idle_processes fixture_pgrep; then
  echo 'Unknown process-query failure was accepted by replacement gate' >&2; exit 1
fi
echo 'Launchd classification fixtures passed: retained preferences, exact missing job, active job, domain/permission errors, label/UID mismatch, and unknown output.'
