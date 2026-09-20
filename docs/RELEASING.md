# Phonto Native Release Guide

Public repository: [Frankw618/phonto-native](https://github.com/Frankw618/phonto-native). Stable releases target Apple Silicon and use the normal GitHub Release channel, with the current stable version marked **Latest**. Signing and notarization status are independent of this release-channel choice. Build scripts use local ad-hoc signing, require no Apple developer account, and never upload automatically.

The public repository restarts from **0.10.2 (build 34)** with one independent initial commit and one release tag. Earlier public releases and tags are retired. Build 34 preserves the stable application behavior of build 33 while updating version provenance and publication documentation. Future documentation-only closeouts neither bump a version nor authorize publication or regeneration of an existing release.

## Pin and validate the source

1. Check git status, the current branch, and the version/build in Info.plist. Save uncommitted work before reorganizing and preserve changes from other tasks. The release tree must be clean and contain all implementation, synthetic fixtures, legal files, Cargo.lock, .cargo/config.toml, and the complete vendor snapshot.
2. Confirm the maintainer's current authorization, destination repository, and branch to push. Push only reviewed main and one release tag; never use --mirror, --all, or --tags. Do not introduce upstream or formerly private development commits, or add AI coauthor attribution.
3. Quit Phonto and all imports normally, then run `./script/check.sh --full`. All tests and bundle checks must pass; one isolated pass after an intermittent failure is not a full-suite pass. Do not change source during final checks.
4. Build both a clean clone and the release source archive in empty directories, confirming neither relies on the original workspace's dependency caches. Installed Rust and Xcode toolchains may be reused; missing dependencies must not be downloaded automatically.
5. Inspect actual windows, the license menu, and existing-data compatibility. Before a real import, dry-run an authorized synthetic copy and compare the catalog, selection, and original. Testers must observe lock-screen, unlock, sleep/wake, and restart behavior directly; mark unobserved scenarios as unverified.

## Package

For a subsequent authorized release, run `./script/package_release.sh` after the source and candidate gates above. It prepares exactly five assets under `dist/releases/<version>/` and never uploads:

| Asset | Purpose |
| --- | --- |
| `Phonto-Native-<version>-macos-arm64.dmg` | Default consumer download; compressed, read-only UDZO image |
| `Phonto-Native-<version>-source.tar.gz` | Full corresponding source with locked vendored dependencies |
| `SOURCE_MANIFEST.json` | Detached inventory and source provenance |
| `Phonto.app.manifest.json` | Detached manifest of the final signed application |
| `SHA256SUMS` | SHA-256 checksums of the four assets above |

Do not produce a consumer ZIP by default. Refuse an existing release output directory instead of overwriting it. A DMG creation, attachment, integrity, payload, or cleanup failure aborts packaging; never fall back to ZIP or present an unverified image as a completed release.

The image's distributed contents are only `Phonto.app` and an `Applications` symbolic link targeting `/Applications`. Users open the DMG, drag the app onto the shortcut, eject the image, then launch the app from Applications. Quit the existing app normally before replacing it; do not run two managers concurrently. Display-name changes do not migrate the default install directory, bundle identifier, helper name, catalog UUIDs, or transaction formats.

Keep technical sidecars, source archives, and checksum files outside the DMG. Existing app-internal `BuildManifest.json`, legal files, acknowledgments, localized resources, icons, and helpers stay in the signed app. Copy ordinary signed files and executable modes without adding host extended attributes, resource forks, AppleDouble entries, logs, or private paths. Do not modify or reseal the mounted application to make verification pass.

### Internal DMG maintenance interface

These are subcommands of the repository's internal support tool selected by the existing build scripts, not a consumer CLI or a new dependency. `APP` is the verified candidate bundle, `MANIFEST` its external `Phonto.app.manifest.json`, `OUTPUT` a new DMG path, and optional `SOURCE_ROOT` the exact corresponding source tree.

| Internal support command | Required behavior |
| --- | --- |
| `create-dmg APP MANIFEST OUTPUT` | Strictly validate the signed app against the supplied manifest, create the minimal UDZO image, and verify the resulting image before reporting success |
| `verify-dmg DMG MANIFEST [SOURCE_ROOT]` | Verify image integrity, attach read-only, check layout and signed app against the required external manifest; also match source provenance when `SOURCE_ROOT` is supplied |
| `test-dmg APP` | Exercise packaging and rejection cases with disposable fixtures; never install the app or access wallpaper data |

On the current macOS 27 build host, use the existing system `diskutil image create from` operation with `--format UDZO`, read-only `diskutil image attach`, and `hdiutil verify`. No third-party `create-dmg` program, Homebrew formula, or other new tool is required; `create-dmg` above names our internal support subcommand.

Capture the device identifier returned by each operation that attaches an image. Verification uses a private image copy and checks the existing-device set before attachment; it never selects a cleanup target from that set. Verify ownership and eject only the returned new device, including on verification failure. Never select a cleanup target by a shared volume name, a guessed `/dev/diskN`, or enumeration of unrelated mounted disks. If an operation's device cannot be established reliably, abort and report the unresolved attachment rather than ejecting another disk. Ejection and temporary-workspace removal failures prevent reporting success; retain the relevant paths and any earlier validation error. Creation publishes the final image only after required workspace cleanup succeeds.

### Strict validation and independent source

The external app manifest is required even though it is deliberately absent from the DMG. Reject a missing, unreadable, malformed, or mismatched manifest; do not take a permissive bundle-validation path, substitute the embedded build manifest, or generate a replacement manifest from an untrusted mounted app. Check per-file records, executable modes, aggregate payload hash, app version/build and bundle identity, embedded provenance correspondence, required resources, and the strict code signature against the supplied manifest. With `SOURCE_ROOT`, also check its source hash against the recorded provenance. Image integrity alone does not prove application integrity or corresponding source.

Inspect the read-only mounted root: exactly the intended app and `/Applications` shortcut as delivered content, with no detached metadata or extra payload. Verify the final image and external manifest together after creation and again after transfer. Do not mount writable or use a GUI launch as a substitute for payload validation; existing read-only localization probes remain separate bundle checks. Record device cleanup even when the mounted payload is rejected.

The source archive remains an independent asset with its own embedded and detached `SOURCE_MANIFEST.json`. Its allow-list includes both READMEs, scripts, fixtures, licenses, and vendor; `COPYFILE_DISABLE=1` plus explicit tar flags exclude extended attributes, ACLs, file flags, and AppleDouble metadata. Inspect the expected source root, reject `._*`/`__MACOSX` entries and extended-attribute PAX records, then independently build the exact archive in an empty directory as required above. Git history bundles, temporary state, private media, and logs never enter the release assets. Generate `SHA256SUMS` only after the final DMG, source tar, and both manifests pass their checks.

The bundle phases of `script/check.sh --full` and `--bundle-only` run `test-dmg` after validating the built application. It covers the minimal image layout, application copying, strict external-manifest rejection, changed payload or extra image content, and operation-owned device cleanup on success and failure. `--tests-only` does not require a built app or run these DMG fixtures. Record the final build/test and artifact results separately from these required checks.

For local installation, use a verified directly launchable local build without adding quarantine attributes or repeating Gatekeeper download-first-launch tests. Upload normal release artifacts to GitHub; no separate quarantined edition is needed. Keep [Apple's per-app approval instructions](https://support.apple.com/102445) in the README. Mark any download-first-launch check not performed as unverified; package integrity checks and local launch do not establish that result. Continue normal temporary-directory installation/rollback fixture tests.

## Publish

Create or update a Release only after the checks above. Before publication, inspect all history being pushed, author email addresses, personal information in prose, and each asset's file inventory. The release tag must identify the exact commit tested and built; Info.plist is authoritative for the version. Cargo's core version currently remains an internal compatibility identifier.

Keep release notes user-facing and about 100 English words or fewer: one sentence about the app, the DMG filename and drag-to-Applications installation, Apple Silicon/minimum macOS and the actually validated OS, and a brief unnotarized-app note linking installation help and the Chinese README. Put test counts, toolchain versions, implementation details, and validation boundaries in development records, not the release overview. Never upload the whole dist or snapshots directory.

Publish only the five explicit assets in the packaging directory. After authorized publication, clone/download again from GitHub and check the tag commit, all asset hashes, and app resources; run strict DMG validation with the downloaded external manifest and verify the downloaded source independently. After the authorized repository restart, preserve newly published release assets and tags unless the maintainer explicitly authorizes replacing them. Subsequent maintenance branches start from public main and record only independent-project commits; do not retain or remerge old development history. App rollback packages and Git history serve different purposes.

## Ongoing maintenance

GitHub holds committed and pushed source, Issues, Pull Requests, and Releases. macOS, Xcode, VideoToolbox, and actual lock-screen acceptance remain Mac tasks. Do not introduce automatic publishing, merging, updating, or system-tool installation.

After every update, synchronize docs and clean outdated artifacts according to [version-update closeout](DEVELOPMENT.md#9-version-update-closeout). First verify the correspondence among release tags, asset hashes, both READMEs, and source archives; then preview and run `script/cleanup.sh --apply`, retain rollback material, and report size changes. Local cleanup does not delete historical GitHub Releases. Documentation-only and cleanup-only changes do not rebuild or re-release published versions.
