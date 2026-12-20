#!/usr/bin/env bash
# Build artifacts only: never creates a repository, pushes, or uploads.
set -Eeuo pipefail
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  echo 'Usage: ./script/package_release.sh (after check.sh --full, from a clean commit)'
  exit 0
fi
[[ $# == 0 ]] || { echo 'No arguments expected' >&2; exit 2; }
source "$(dirname "$0")/lib/common.sh"
cd "$PHONTO_ROOT"
[[ -z "$(git status --porcelain=v1 --untracked-files=all)" ]] || {
  echo 'Commit and review all source changes before packaging a public release' >&2; exit 1;
}
[[ "$(uname -m)" == arm64 ]] || { echo 'This release packaging entry supports Apple Silicon only' >&2; exit 1; }
phonto_require_idle
phonto_support_tool
app="$PHONTO_ROOT/dist/Phonto.app"
[[ "$(plutil -extract signing_mode raw "$app/Contents/Resources/BuildManifest.json")" == adhoc ]] || {
  echo 'Public packaging requires an explicitly ad hoc candidate. Never distribute a personal development signature.' >&2; exit 1;
}
"$PHONTO_TOOL" verify-bundle "$app" "$PHONTO_ROOT"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
recorded_commit="$(plutil -extract git.commit raw "$app/Contents/Resources/BuildManifest.json")"
[[ "$recorded_commit" == "$(git rev-parse HEAD)" ]] || { echo 'App was built from another commit' >&2; exit 1; }
pending="$(plutil -extract git.pending_changes json -o - "$app/Contents/Resources/BuildManifest.json")"
[[ "$pending" == '[]' ]] || { echo 'App was built with pending source changes' >&2; exit 1; }
[[ "$(plutil -extract configuration raw "$app/Contents/Resources/BuildManifest.json")" == release ]] || {
  echo 'Use an optimized release build' >&2; exit 1;
}
destination="$PHONTO_ROOT/dist/releases/$version"
[[ ! -e "$destination" ]] || { echo "Release artifacts already exist: $destination" >&2; exit 1; }
stage="$(mktemp -d "$PHONTO_ROOT/dist/.release-stage-XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/assets" "$stage/source"
archive_name="Phonto-Native-$version-macos-arm64.dmg"
# The consumer image contains only the app and an Applications shortcut.
# Strict hashes remain in a separate asset and are checked during creation.
"$PHONTO_TOOL" create-dmg "$app" "$app.manifest.json" "$stage/assets/$archive_name"
snapshot="$("$PHONTO_TOOL" archive "$PHONTO_ROOT" "$stage/source")"
source_name="Phonto-Native-$version-source.tar.gz"
cp "$snapshot/Phonto-$version-source.tar.gz" "$stage/assets/$source_name"
cp "$snapshot/SOURCE_MANIFEST.json" "$stage/assets/SOURCE_MANIFEST.json"
cp "$app.manifest.json" "$stage/assets/Phonto.app.manifest.json"
# Validate the exact pair being published, including the detached copy made
# after source archiving. A concurrent rebuild must not mix two app manifests.
"$PHONTO_TOOL" verify-dmg "$stage/assets/$archive_name" "$stage/assets/Phonto.app.manifest.json" "$PHONTO_ROOT"
[[ "$(plutil -extract build.signing_mode raw "$stage/assets/Phonto.app.manifest.json")" == adhoc ]] || {
  echo 'The verified image contains a nonpublic signing identity. Refusing publication assets.' >&2; exit 1;
}
# Explicit file list: history.bundle and operational logs must never be assets.
(
  cd "$stage/assets"
  shasum -a 256 "$archive_name" "$source_name" SOURCE_MANIFEST.json Phonto.app.manifest.json > SHA256SUMS
)
[[ -z "$(git status --porcelain=v1 --untracked-files=all)" ]] || { echo 'Source changed during packaging' >&2; exit 1; }
"$PHONTO_TOOL" verify-bundle "$app" "$PHONTO_ROOT"
mkdir -p "$(dirname "$destination")"
mv "$stage/assets" "$destination"
echo "$destination"
