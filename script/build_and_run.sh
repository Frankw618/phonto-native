#!/usr/bin/env bash
set -Eeuo pipefail
mode=run
configuration=debug
for argument in "$@"; do
  case "$argument" in
    --help|-h)
      echo 'Usage: ./script/build_and_run.sh [--release] [--build-only|--verify|--logs|--debug]'
      echo 'Default opens Phonto Development without production services. --release --build-only creates an optimized candidate.'
      echo 'Personal signing uses the pinned Apple Development identity. See docs/DEVELOPMENT.md for signing modes.'
      exit 0 ;;
    --release) configuration=release ;;
    --build-only|--verify|--logs|--telemetry|--debug)
      [[ "$mode" == run ]] || { echo 'Choose only one launch mode' >&2; exit 2; }
      mode="$argument" ;;
    --cli) echo 'Standalone CLI retired; see docs/DEVELOPMENT.md for internal diagnostics' >&2; exit 2 ;;
    *) echo "Unknown option: $argument" >&2; exit 2 ;;
  esac
done
source "$(dirname "$0")/lib/common.sh"
source "$PHONTO_ROOT/script/lib/signing.sh"
cd "$PHONTO_ROOT"
# Hold an advisory lock on this checkout's existing entry point. The paired
# moves of the app and its detached manifest must have only one publisher.
exec 9< "$PHONTO_ROOT/script/build_and_run.sh"
if ! /usr/bin/lockf -s -t 0 9; then
  echo 'Cannot acquire the Phonto build lock. Finish other builds in this checkout and retry.' >&2
  exit 1
fi
phonto_log build
phonto_require_idle
phonto_require_rust
phonto_resolve_signing
printf 'Signing mode: %s\n' "$PHONTO_SIGNING_MODE"
phonto_support_tool
source_manifest="$PHONTO_ROOT/dist/.Phonto-source-$$.json"
trap 'rm -f "$source_manifest"' EXIT
"$PHONTO_TOOL" source-manifest "$PHONTO_ROOT" "$source_manifest"
source_hash="$(plutil -extract source_sha256 raw "$source_manifest")"
"$PHONTO_ROOT/script/build_core.sh"
gui="$PHONTO_ROOT/macos/PhontoApp"
scratch="$PHONTO_ROOT/target/swift-gui"
# Public binaries must not disclose the maintainer's source directory. Tests
# keep their real #filePath values for locating source fixtures.
phonto_gui_flags=("${PHONTO_SWIFT_LINK[@]}"
  -Xswiftc -file-prefix-map -Xswiftc "$PHONTO_ROOT=/src/phonto-native"
  -Xswiftc -debug-prefix-map -Xswiftc "$PHONTO_ROOT=/src/phonto-native"
  -Xlinker -S)
xcrun swift build --package-path "$gui" --scratch-path "$scratch" --configuration "$configuration" --disable-automatic-resolution "${phonto_gui_flags[@]}"
swift_bin="$(xcrun swift build --package-path "$gui" --scratch-path "$scratch" --configuration "$configuration" --show-bin-path "${PHONTO_SWIFT_LINK[@]}")"
stage="$PHONTO_ROOT/dist/.Phonto-stage-$$.app"
previous="$PHONTO_ROOT/dist/.Phonto-previous-$$.app"
app="$PHONTO_ROOT/dist/Phonto.app"
icon_metadata="$PHONTO_ROOT/dist/.Phonto-icon-$$.plist"
trap 'rm -rf "$stage"; rm -f "$stage.manifest.json" "$icon_metadata" "$source_manifest"' EXIT
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Helpers" "$stage/Contents/Resources"
mkdir -p "$stage/Contents/Library/LaunchAgents"
cp "$gui/Info.plist" "$stage/Contents/Info.plist"
cp "$swift_bin/PhontoManager" "$stage/Contents/MacOS/PhontoManager"
cp -R "$swift_bin/PhontoApp_PhontoCore.bundle" "$stage/Contents/Resources/"
cp -R "$swift_bin/PhontoApp_PhontoManager.bundle" "$stage/Contents/Resources/"
for language in en-US zh-Hans; do
  mkdir -p "$stage/Contents/Resources/$language.lproj"
  cp "$gui/Sources/PhontoCore/Resources/$language.lproj/InfoPlist.strings" "$stage/Contents/Resources/$language.lproj/InfoPlist.strings"
done
cp "$PHONTO_ROOT/dist/phonto" "$stage/Contents/Helpers/phonto"
automation_app="$stage/Contents/Helpers/PhontoAutomationAgent.app"
mkdir -p "$automation_app/Contents/MacOS" "$automation_app/Contents/Resources"
cp "$swift_bin/PhontoAutomationAgent" "$automation_app/Contents/MacOS/PhontoAutomationAgent"
cp "$gui/Agent-Info.plist" "$automation_app/Contents/Info.plist"
# The parent Info.plist remains the sole version authority.
for version_key in CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
  version_value="$(plutil -extract "$version_key" raw "$stage/Contents/Info.plist")"
  plutil -replace "$version_key" -string "$version_value" "$automation_app/Contents/Info.plist"
done
cp -R "$swift_bin/PhontoApp_PhontoCore.bundle" "$automation_app/Contents/Resources/"
for language in en-US zh-Hans; do
  mkdir -p "$automation_app/Contents/Resources/$language.lproj"
  cp "$gui/AgentResources/$language.lproj/InfoPlist.strings" "$automation_app/Contents/Resources/$language.lproj/InfoPlist.strings"
done
cp "$gui/LaunchAgents/local.frank.phonto.manager.automation.plist" "$stage/Contents/Library/LaunchAgents/"
cp "$gui/LaunchAgents/local.frank.phonto.manager.location-probe.plist" "$stage/Contents/Library/LaunchAgents/"
uninstaller="$stage/Contents/Helpers/PhontoUninstaller.app"
mkdir -p "$uninstaller/Contents/MacOS" "$uninstaller/Contents/Resources"
cp "$swift_bin/PhontoUninstaller" "$uninstaller/Contents/MacOS/PhontoUninstaller"
cp "$gui/Uninstaller-Info.plist" "$uninstaller/Contents/Info.plist"
cp -R "$swift_bin/PhontoApp_PhontoCore.bundle" "$uninstaller/Contents/Resources/"
for legal_file in LICENSE NOTICE THIRD_PARTY_NOTICES.md; do
  cp "$PHONTO_ROOT/$legal_file" "$stage/Contents/Resources/$legal_file"
done
cp -R "$PHONTO_ROOT/licenses" "$stage/Contents/Resources/licenses"
chmod 755 "$stage/Contents/MacOS/PhontoManager" "$stage/Contents/Helpers/phonto"
chmod 755 "$automation_app/Contents/MacOS/PhontoAutomationAgent"
chmod 755 "$uninstaller/Contents/MacOS/PhontoUninstaller"
minimum="$(plutil -extract LSMinimumSystemVersion raw "$gui/Info.plist")"
xcrun actool "$gui/Artwork/AppIcon.icon" --compile "$stage/Contents/Resources" \
  --platform macosx --target-device mac --minimum-deployment-target "$minimum" \
  --app-icon AppIcon --output-partial-info-plist "$icon_metadata" \
  --standalone-icon-behavior all --output-format human-readable-text --warnings --notices
xcrun swift -module-cache-path "$PHONTO_ROOT/target/icon-module-cache" \
  "$PHONTO_ROOT/script/merge_icon_metadata.swift" "$stage/Contents/Info.plist" "$icon_metadata"
cp "$stage/Contents/Resources/AppIcon.icns" "$stage/Contents/Resources/Assets.car" "$automation_app/Contents/Resources/"
# Sign nested code from the inside out. Signing a bundle signs its executable.
phonto_sign_component "$stage/Contents/Helpers/phonto" local.frank.phonto.backend
phonto_sign_component "$automation_app" local.frank.phonto.manager.automation
phonto_sign_component "$uninstaller" local.frank.phonto.uninstaller
"$PHONTO_TOOL" build-manifest "$PHONTO_ROOT" "$stage" "$configuration" "$source_hash"
phonto_sign_component "$stage" local.frank.phonto.manager
if [[ "$PHONTO_SIGNING_MODE" == development ]]; then
  "$PHONTO_TOOL" verify-personal-signing "$stage"
fi
"$PHONTO_TOOL" seal-manifest "$stage"
"$PHONTO_TOOL" verify-bundle "$stage" "$PHONTO_ROOT"
# Publish the app and its detached checksums together, restoring both previous
# artifacts if either move fails. A reader in the brief gap rejects mismatches.
if [[ -e "$app.manifest.json" ]]; then mv "$app.manifest.json" "$previous.manifest.json"; fi
if [[ -e "$app" ]] && ! mv "$app" "$previous"; then
  if [[ -e "$previous.manifest.json" ]]; then mv "$previous.manifest.json" "$app.manifest.json"; fi
  exit 1
fi
if ! mv "$stage" "$app"; then
  if [[ -e "$previous" ]]; then mv "$previous" "$app"; fi
  if [[ -e "$previous.manifest.json" ]]; then mv "$previous.manifest.json" "$app.manifest.json"; fi
  exit 1
fi
if ! mv "$stage.manifest.json" "$app.manifest.json"; then
  mv "$app" "$stage"
  if [[ -e "$previous" ]]; then mv "$previous" "$app"; fi
  if [[ -e "$previous.manifest.json" ]]; then mv "$previous.manifest.json" "$app.manifest.json"; fi
  exit 1
fi
if [[ -e "$previous" ]]; then rm -rf "$previous"; fi
rm -f "$previous.manifest.json"
printf 'Built %s app: %s\n' "$configuration" "$app"
[[ "$mode" != --build-only ]] || exit 0
source "$PHONTO_ROOT/script/lib/development-app.sh"
development="$scratch/development"
mkdir -p "$development"
preview="$development/Phonto Development.app"
if [[ -e "$preview" ]]; then
  [[ ! -L "$development" && ! -L "$preview" &&
     "$(plutil -extract CFBundleIdentifier raw "$preview/Contents/Info.plist")" == local.frank.phonto.manager.development ]] ||
    { echo "Unexpected development app at $preview" >&2; exit 1; }
  rm -rf "$preview"
fi
phonto_make_development_app "$app" "$preview"
exec 9<&-
open -n "$preview"
if [[ "$mode" == --verify ]]; then
  for _ in {1..20}; do
    if /bin/ps -axo comm= | grep -Fx "$preview/Contents/MacOS/PhontoManager" >/dev/null; then
      echo 'Development manager launched; visual and lock-screen checks remain separate'; exit 0
    fi
    sleep 0.25
  done
  echo 'Manager did not remain running' >&2; exit 1
fi
if [[ "$mode" == --logs || "$mode" == --telemetry ]]; then
  exec /usr/bin/log stream --info --style compact --predicate 'subsystem == "local.frank.phonto.manager"'
fi
if [[ "$mode" == --debug ]]; then exec /usr/bin/xcrun lldb -n PhontoManager -w; fi
