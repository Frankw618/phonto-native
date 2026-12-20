#!/usr/bin/env bash
# Private checkout preference: a public certificate fingerprint, never a key.
# Do not select by display name, certificate order or an untrusted shell file.
phonto_resolve_signing() {
  local pin="$PHONTO_ROOT/.codex/apple-development.sha1" mode="${PHONTO_SIGNING_MODE-}"
  local identity="${PHONTO_SIGNING_SHA1-}" stored="" identities
  if [[ -z "$mode" ]]; then
    if [[ -e "$pin" || -L "$pin" || -n "$identity" ]]; then mode=development; else mode=adhoc; fi
  fi
  case "$mode" in
    adhoc)
      [[ -z "$identity" ]] || { echo 'A signing identity conflicts with explicit ad hoc signing.' >&2; return 1; }
      PHONTO_SIGNER=-
      ;;
    development)
      if [[ -e "$pin" || -L "$pin" ]]; then
        [[ ! -L "$PHONTO_ROOT/.codex" && ! -L "$pin" && -f "$pin" && -r "$pin" ]] ||
          { echo 'Invalid local signing preference.' >&2; return 1; }
        stored="$(/usr/bin/tr '[:lower:]' '[:upper:]' < "$pin")" || return 1
        [[ "$stored" =~ ^[0-9A-F]{40}$ ]] ||
          { echo 'The local certificate fingerprint is invalid.' >&2; return 1; }
      fi
      identity="$(printf '%s' "${identity:-$stored}" | /usr/bin/tr '[:lower:]' '[:upper:]')" || return 1
      [[ "$identity" =~ ^[0-9A-F]{40}$ && ( -z "$stored" || "$stored" == "$identity" ) ]] ||
        { echo 'Select the exact pinned Apple Development certificate fingerprint.' >&2; return 1; }
      identities="$(/usr/bin/security find-identity -v -p codesigning)" || return 1
      /usr/bin/awk -v fp="$identity" '$2 == fp && $3 == "\"Apple" && $4 == "Development:" { found = 1 } END { exit !found }' <<< "$identities" ||
        { echo 'Pinned Apple Development identity unavailable or expired. No fallback was used.' >&2; return 1; }
      PHONTO_SIGNER="$identity"
      export PHONTO_SIGNING_SHA1="$identity"
      ;;
    *) echo 'PHONTO_SIGNING_MODE must be development or adhoc.' >&2; return 1 ;;
  esac
  export PHONTO_SIGNING_MODE="$mode"
}

phonto_sign_component() {
  /usr/bin/codesign --force --timestamp=none --sign "$PHONTO_SIGNER" --identifier "$2" "$1"
}
