# Phonto Native

**English** | [简体中文](README.zh-CN.md)

A native macOS video wallpaper manager maintained by [Frankw618](https://github.com/Frankw618), derived from [museslabs/phonto](https://github.com/museslabs/phonto).

Phonto imports local videos into the **Phonto** category in System Settings → Wallpaper. Apple's native aerial player handles lock-screen playback and the still frame after unlocking. The manager can quit after importing.

## Features

- Native video preview, time-range trimming, and 0.25–2× speed adjustment.
- Frame analysis, duplicate-frame normalization, and 120/240 fps motion interpolation.
- Loop candidate analysis within the current selection; applying a candidate preserves speed.
- Sequential imports, duplicate detection, renaming, deletion, and ordering synchronized with System Settings.
- Managed video and thumbnail sizes, storage locations, Finder access, and transaction recovery.
- Storage cleanup with temporary-backup removal after successful operations, plus complete uninstall of verified Phonto-owned data.

## Requirements

| Item | Status |
| --- | --- |
| Architecture | Apple Silicon |
| Deployment target | macOS 26 |
| Validation environment | macOS 27 RC / Xcode 27 |
| Maintainer feedback | The existing 0.10.2 installation runs stably on the maintainer's Mac |
| Signing | Ad-hoc; not notarized |
| Unvalidated environments | macOS 26 and Intel |

The system wallpaper catalog is not a stable third-party import API. Compatibility requires verification after macOS updates. Lock-screen playback, the still frame after unlocking, sleep/wake, and restart behavior require direct observation; window previews and automated tests do not verify them. Native random rotation is not enabled.

## Installation

[Download 0.10.2](https://github.com/Frankw618/phonto-native/releases/tag/v0.10.2) · [Releases](https://github.com/Frankw618/phonto-native/releases) · [Issues](https://github.com/Frankw618/phonto-native/issues)

**Install from the DMG:**

1. Download the Apple Silicon DMG.
2. Open the disk image, drag `Phonto.app` onto its Applications shortcut, eject the image, and launch the app from Applications. For updates, quit the existing app normally before replacing it.
3. If macOS blocks the unnotarized app, verify its source and follow [Apple's instructions](https://support.apple.com/102445) to allow it in System Settings → Privacy & Security. System-wide security checks should remain enabled.

The DMG contains `Phonto.app` and the Applications shortcut. Complete source, checksums, and verification manifests are separate downloads; they are not needed for manual installation and should not be copied into Applications. The app includes its licenses and acknowledgments.

## Usage

Launch `Phonto.app` from Applications to use the GUI. The bundled helper is Phonto Native's internal backend; no terminal commands are needed for normal use.

The interface supports Simplified Chinese and U.S. English. At launch, Phonto uses Simplified Chinese only when the first preferred language on the computer is Simplified Chinese; all other primary languages, including Traditional Chinese, use U.S. English. Later languages in the preference list do not change this choice. Language changes take effect after restarting the app. There is no in-app language setting.

1. Add video files with **Add Videos**, Command-O, or drag and drop.
2. Set the name and selection as needed. **Trim Video** opens the native trimming controls; **Exact Times** accepts values in seconds. The player's speed menu controls both preview and imported output.
3. Optionally use **Analyze Frames**, **Tidy frames: remove duplicates and even out timing**, **Interpolation**, or **Find Loops**. A loop candidate changes the selection only after **Use This Selection** is selected.
4. Confirm the import. After completion, select the wallpaper in System Settings → Wallpaper → Phonto. The screen saver may require a separate selection.

Processing settings appear separately below library card titles. Editing parameters do not append title suffixes. Existing titles are preserved, and missing processing records are not inferred. Imported videos contain no audio. Volume and speed changes in a library preview affect only that preview.

## Storage and library management

- **Source videos are read-only.** Adding files and previewing them do not modify the system wallpaper library. Pending imports require readable source files. After import, playback, preview, renaming, and deletion use independent managed copies; the source can be moved or deleted.
- Each card shows the combined size of its managed video and thumbnail. **Storage Location** shows individual sizes and full managed paths, with Finder access. These details refresh with the library, exclude historical backups, and do not read the source video. Missing files and unknown sizes are identified explicitly.
- **Successful operations clean their temporary recovery backups.** Import staging copies and deleted/replaced media no longer accumulate after a completed transaction. Interrupted operations retain the material needed for recovery. Deletion has no Recently Deleted or undo period; the confirmation shows a logical size estimate, not a guarantee of physical disk space.
- Open **Phonto Native → Storage & Cleanup…** to inspect managed media, completed transaction backups, staging files left by an interrupted import, wallpaper files that the system catalog no longer lists, retained recovery material, and recognized legacy setup backups. Preview and confirm historical cleanup. Opening or refreshing the library never cleans data automatically. If cleanup fails after an operation commits, the operation remains successful and cleanup can be retried here.
- **Phonto Native → Uninstall Phonto Native…** removes this user's owned wallpaper entries, videos, thumbnails, backups, app data and preferences, and the running app installation. It preserves source videos and other wallpaper providers. If a Phonto wallpaper or screen saver is still selected, change it in System Settings and check again. Uninstall checks permissions, recovery state, and temporary space before changing the wallpaper library; it reports remaining items if completion fails.
- Uninstall removes Phonto from the **current** wallpaper catalog; it preserves later changes and current non-Phonto selections instead of restoring an old system snapshot. Reopen System Settings if it still displays a cached list. Small managed-resource ownership receipts survive ordinary backup cleanup so a later catalog rebuild does not hide owned media; complete uninstall removes those receipts too. Unidentified historical files, changed resources, and unresolved recovery records are preserved and reported, never guessed from filenames.
- If a wallpaper's managed files no longer match Phonto's ownership record, for example after a restore, migration, or file change, its card shows **Ownership needs confirmation** and deletion is refused until you choose **Confirm Ownership…**. Confirm only when you did not replace those files yourself; the check re-records file identities and never reads your original video.
- Cleanup rechecks each managed file before removal and retains mismatched files for inspection. Retrying historical cleanup does not silently confirm a later change to an existing ownership record.
- An in-use wallpaper can be renamed. Before deletion, select another item in the system's Wallpaper or Screen Saver settings as indicated by **In Use**, then refresh the library.
- Drag cards or select **Reorder**, then **Save Order** to synchronize the order with System Settings. Cancel discards the draft. New imports appear last; System Settings may need reopening to display the change.
- The same source path and editing parameters skip an existing valid version. A name change does not create a new version; selection, speed, or processing changes do. Existing output is not automatically re-encoded.
- The library refreshes after each successful import. Refresh failures preserve completed results and pause the queue. Stopping pending tasks does not interrupt the current write; quitting waits for it to finish safely. Reopening does not restart an old queue.
- Import failures show the cause, with technical details and a backup identifier where available. Recovery requires reviewing the app's inspection results and confirming the latest transaction; the entire system catalog should not be overwritten manually.

## Developer-only source builds

The following commands are for developers building the GUI from source. Normal installation and use follow the sections above. The build requires the project's Xcode 27 and Rust toolchains, `Cargo.lock`, and vendored dependencies. Builds use frozen, offline dependency resolution.

```sh
./script/build_and_run.sh
./script/build_and_run.sh --release --build-only
./script/check.sh --full
```

The default command builds a debug app and opens its management window. `--build-only` suppresses launch; `--release` selects an optimized configuration. Output is `dist/Phonto.app`. Keep `Phonto.app.manifest.json` alongside saved or transferred build packages for installation validation. Build and installation scripts do not stop running apps or importers; quit normally first.

Builds use local ad-hoc signing, with no Apple account, notarization, or upload. The installed app runs independently. Toolchain requirements, installation, rollback, and source archives are documented in the guide below; upstream playback commands and package-manager instructions do not apply to this GUI workflow.

## Documentation

Maintenance and development documentation is in English. The README is available in both English and Simplified Chinese.

| Topic | Document |
| --- | --- |
| Maintenance constraints and reading order | [Maintenance Guide](MAINTENANCE.md) |
| Modules, data flow, playback, and concurrency | [Architecture and Code Map](docs/ARCHITECTURE.md) |
| Internal backend / JSON, identifiers, storage, and transactions | [Protocol and Persistence](docs/PROTOCOL-AND-PERSISTENCE.md) |
| Toolchain, checks, installation, rollback, and archives | [Development and Operations Guide](docs/DEVELOPMENT.md) |
| Changes, processing behavior, and validation | [Changelog](docs/CHANGELOG.md) |
| Release packaging from a fixed commit | [Release Guide](docs/RELEASING.md) |
| Original upstream materials | [Upstream Provenance](docs/upstream/ORIGIN.md) |

## License

[GPL-3.0-or-later](LICENSE), with upstream copyright preserved. [NOTICE](NOTICE) records provenance, modifications, dates, and warranty statements. [Third-Party Notices](THIRD_PARTY_NOTICES.md) lists dependency licenses. The app menu also provides **Open Source Licenses and Acknowledgments**.

Independent maintenance does not imply endorsement by the upstream project or Apple.
