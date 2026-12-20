# Build Phonto Native from source

Phonto Native is distributed as source. The build produces a complete `Phonto.app` on your Mac. The historical 0.10.2 disk image predates the current source.

## Before you start

1. Use an Apple Silicon Mac with a logged-in desktop session. The deployment target is macOS 26. Operation on macOS 26 and Intel Macs remains unverified.
2. Have full Xcode with its macOS SDK and a native macOS Rust toolchain with Cargo on your `PATH`. [Cargo.toml](../Cargo.toml) specifies Rust 1.98 as the minimum. The [development guide](DEVELOPMENT.md#1-before-starting) shows how to check the selected tools. The reference environment for 0.23.3 was macOS 27.3, Xcode and SDK 27.3, Swift 6.4.4 and Rust/Cargo 1.100.1.
3. Open Terminal at the root of your local checkout, where `Cargo.toml`, `script/` and `macos/` sit together. For a new checkout, use the **Code** menu in [Frankw618/phonto-native](https://github.com/Frankw618/phonto-native). [Upstream documents](upstream/ORIGIN.md) describe a different application.
4. Run one build or full check at a time in each checkout. If Phonto is already installed, let imports finish, disable **Automatic Switching** in the installed app if enabled, wait for the helper to unregister, then quit normally. A second checkout shares the same login session and service registrations.

After you obtain the source and toolchains, the scripts use the included Rust and Swift dependencies offline. They do not install missing tools. Some optional video enhancements require a separate Apple model at runtime.

For a new clone, run the following commands once. If you already have the source, stay in that checkout.

```sh
git clone https://github.com/Frankw618/phonto-native.git
cd phonto-native
```

## Build and verify

```sh
./script/build_and_run.sh --release --build-only
```

`--release` enables local optimization. `--build-only` skips opening the manager. The command neither installs the app nor publishes anything. A fresh checkout without a signing preference uses **ad hoc signing**. No Apple Development certificate is needed for this build. It has no Developer ID signature or notarization.

Wait for the command to exit successfully and print `Built release app`. The script verifies signatures, bundled helpers, resources and file checksums. Keep both outputs together for installation.

- `dist/Phonto.app` is the application.
- `dist/Phonto.app.manifest.json` records the verified files and build details.

For optional source tests, run `./script/check.sh --tests-only` with rustfmt and Clippy installed. [Full checks](DEVELOPMENT.md#2-common-entry-points) also rebuild the app and test installation, rollback and temporary disk images. Real lock-screen playback requires direct observation.

## Install or update only if requested

Run `./script/install.sh` from the same checkout to install the verified build in `/Applications/Phonto.app`. For updates, repeat the idle and build steps first. Keep `dist/install-backups/` for the installation receipt and previous app. An existing Apple Development installation requires [personal signing](DEVELOPMENT.md#personal-signing-and-update-checks).

Open the installed app from Applications and follow the [user guide](USAGE.md). Opening the manager reads the wallpaper library. Import requires confirmation.

To undo a replacement, follow the same idle steps and run `./script/install.sh --rollback` from the checkout that performed it. The installer checks both apps against the receipt and can refuse an incompatible downgrade. A first installation has no previous app. [App rollback](DEVELOPMENT.md#5-app-installation-and-rollback) leaves wallpaper recovery to the app.

## If the build stops

| Message or symptom | What to check |
| --- | --- |
| Missing Xcode or SDK | The default is `/Applications/Xcode.app/Contents/Developer`. For another reviewed Xcode, set `PHONTO_DEVELOPER_DIR` to its `Contents/Developer` for this shell. Leave global `xcode-select` unchanged. |
| Cannot acquire the Phonto build lock | Let the current build finish before retrying. The lock releases automatically. Do not delete files to clear it. |
| Missing dependencies or scripts | Check the checkout, executable permissions, `Cargo.lock`, `.cargo/config.toml`, `vendor/` and `macos/PhontoApp/Vendor/`. Keep offline resolution enabled. |
| Process, service or location probe still active | Use the installed app to finish work and disable switching. If the session cannot be inspected or a probe remains, stop and review [service diagnostics](DEVELOPMENT.md#location-acceptance-diagnostics). Never kill a writer, reset services or delete state. |
| Signing or verification failure | Check the selected identity and the matching app and manifest. Stop on invalid credentials. Never bypass signing checks or regenerate a manifest for an altered app. |

## Ask an AI coding assistant

You can use this prompt with an assistant that has local Terminal access on your Mac.

> Read AGENTS.md and docs/BUILDING.md. Check the prerequisites. With my permission, build only the optimized local app using the documented script. Report the selected tool versions, signing mode, verification result and output paths. If blocked, give the first specific error with personal details removed. Do not install tools or the app, change services or settings, launch the manager, access my videos or wallpaper library, change source files, commit or publish.
