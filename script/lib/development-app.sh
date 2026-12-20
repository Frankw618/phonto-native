#!/usr/bin/env bash
# Assemble a launch-only manager from a verified build. Never open a second
# copy with the production registration identity through LaunchServices.
phonto_make_development_app() {
  local source="$1/Contents" app="$2" info="$2/Contents/Info.plist"
  mkdir "$app"
  mkdir -p "$app/Contents/Helpers"
  cp -R "$source/MacOS" "$source/Resources" "$app/Contents/"
  cp "$source/Helpers/phonto" "$app/Contents/Helpers/"
  cp "$source/Info.plist" "$info"
  plutil -replace CFBundleIdentifier -string local.frank.phonto.manager.development "$info"
  plutil -replace CFBundleName -string "Phonto Development" "$info"
  plutil -replace CFBundleDisplayName -string "Phonto Development" "$info"
  # The candidate's manifest and nested services belong exclusively to the
  # installable artifact. The development app is never an installer input.
  rm "$app/Contents/Resources/BuildManifest.json"
  codesign --force --sign - "$app"
  codesign --verify --deep --strict "$app"
  [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == local.frank.phonto.manager.development &&
     ! -e "$app/Contents/Library" && ! -e "$app/Contents/Helpers/PhontoAutomationAgent.app" &&
     -x "$app/Contents/Helpers/phonto" ]]
}
