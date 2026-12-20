# Publishing Phonto Native

## Current policy: source only

[Frankw618/phonto-native](https://github.com/Frankw618/phonto-native) publishes source on `main`. Use the [build guide](BUILDING.md) for a local app. The historical 0.10.2 release describes an earlier revision. Its installer and validation results do not describe the current source.

For a source update, review the exact commits and files intended for publication. Preserve the independent history, upstream notices, complete build inputs and synthetic fixtures. Check author metadata, executable permissions, both READMEs and local links. Exclude private history, signing preferences, personal data, build output and logs. Verify the [clean checkout](DEVELOPMENT.md#verify-a-source-checkout) for the changes under review.

Only push the reviewed branch to the approved destination with current authorization. Verify that the remote commit matches the reviewed commit. **Stop there.** Do not run `script/package_release.sh`, push tags, create a GitHub Release or upload any assets. Changes to existing releases and tags require separate authorization.

## Future binary releases require separate authorization

The remaining procedure applies only if the maintainer explicitly authorizes a binary release for the current task. Stable Apple Silicon releases use the normal GitHub Release channel and mark the current stable release Latest. Disclose signing and notarization status separately. The packaging script accepts only a verified ad hoc candidate. Never distribute an Apple Development build or a personal certificate selector. The scripts never upload or install dependencies.

### Pin and validate the source

1. Obtain current authorization for the release, destination and branch. Preserve other work. Release only a clean fixed commit containing source, synthetic fixtures, legal files, locked and vendored dependencies and synchronized READMEs. Info.plist owns app version/build.
2. Disable automation and quit normally after work drains. In a clean checkout with no personal identity exported, run `PHONTO_SIGNING_MODE=adhoc ./script/check.sh --full`. All source, bundle, installer and DMG checks must pass on unchanged source. Do not replace a full pass with a favorable retry of one intermittent test.
3. Independently build both a clean clone and the corresponding source archive in empty directories. Installed Rust/Xcode may be reused; original workspace caches or automatic dependency downloads may not be required.
4. Inspect actual windows, legal resources and existing-data compatibility. Real imports need a scoped dry-run and before/after source/catalog/selection comparison. Record unobserved lock-screen, unlock, sleep/wake, restart and download-first-launch scenarios as unverified.

### Package

`./script/package_release.sh` creates a new `dist/releases/<version>/` directory with exactly five public assets and refuses to overwrite an existing release.

| Asset | Purpose |
| --- | --- |
| `Phonto-Native-<version>-macos-arm64.dmg` | Consumer download, compressed read-only UDZO |
| `Phonto-Native-<version>-source.tar.gz` | Full corresponding offline source |
| `SOURCE_MANIFEST.json` | Detached source inventory/provenance |
| `Phonto.app.manifest.json` | Detached final signed-app manifest |
| `SHA256SUMS` | Checksums of the four assets above |

The DMG contains only `Phonto.app` and an `Applications` symbolic link to `/Applications`. Technical sidecars remain outside. BuildManifest, legal and localized resources, icons and helpers stay inside the signed bundle. Preserve executable modes and exclude host attributes, resource forks, AppleDouble entries, private paths and logs. Never reseal a mounted app to make verification pass.

No consumer ZIP is produced by default. Image creation, attachment, validation, ejection or workspace-cleanup failure aborts packaging without a fallback artifact.

#### Internal DMG maintenance interface

The repository scripts use these internal support commands for disk images.

| Command | Contract |
| --- | --- |
| `create-dmg APP MANIFEST OUTPUT` | Verify the app against the external manifest, create a new minimal UDZO, verify it before success |
| `verify-dmg DMG MANIFEST [SOURCE_ROOT]` | Check image integrity, attach read-only, validate layout and app, optionally verify exact source correspondence |
| `test-dmg APP` | Run disposable packaging and rejection fixtures without installing the app or accessing wallpapers |

The current macOS build workflow uses existing `diskutil image create from --format UDZO`, read-only `diskutil image attach` and `hdiutil verify`. Do not install an external create-dmg tool.

For each attachment, capture the returned device identifier and prove that it belongs to the current operation. Verification uses a private copy and records the pre-existing device set only to reject accidental reuse. Eject only the returned new device, including on failure. Never guess by volume name, disk number or unrelated-device enumeration. Unknown ownership, ejection failure or temporary-workspace cleanup failure prevents success and retains useful error/path evidence. Creation publishes the image only after required cleanup succeeds.

### Strict validation and independent source

The supplied external app manifest is mandatory, even though it is absent from the DMG. Reject missing, unreadable, malformed or mismatched evidence. Neither the embedded BuildManifest nor a newly generated manifest from an untrusted image is a substitute. Check all file hashes/modes, aggregate payload, version/build/bundle identity, resources, embedded provenance and strict code signature. With SOURCE_ROOT, match its digest too. Image checksums alone are insufficient.

Inspect the mounted root for exactly the intended app and correct shortcut. Reject extras. Verify the final image with its external manifest after creation and after transfer. Do not mount writable or substitute a GUI launch for payload checks. Only `check.sh --full` and `--bundle-only` include DMG fixtures. Fixtures cover layout, copying, manifest rejection, altered payloads, extras and operation-owned cleanup.

The source archive has matching embedded/detached manifests and includes both READMEs, scripts, fixtures, licenses and vendors. Explicit tar/COPYFILE_DISABLE handling excludes attributes, ACLs, flags, AppleDouble and host metadata. Verify the expected root, safe paths and PAX metadata before independent extraction/build. Git history bundles, private media/configuration and runtime logs must never enter release assets. Generate SHA256SUMS only after the final image, source and both manifests pass.

For [local installation](DEVELOPMENT.md#3-bundle-and-signing-checks), use the verified local build without manufacturing quarantine tests. Normal GitHub artifacts need no separate quarantined edition. Local launch does not establish downloaded first launch.

### Publish the authorized binary release

Publish only the reviewed main branch, one exact release tag and the five explicit assets after current authorization. Never use `--mirror`, `--all`, or `--tags`, upload whole dist/snapshot directories, introduce original/private upstream history, or add AI coauthor attribution. Inspect author emails, personal prose and asset inventories before transfer. The tag must identify the tested/built commit.

Keep release notes user-facing and about 100 English words or fewer. Cover the app's purpose, DMG filename and installation, Apple Silicon, minimum and validated macOS versions, and the actual signing and notarization limitations. Link to installation help and the Chinese README. Test counts, toolchain details and validation limits belong in development records.

After publication, independently fetch the tag and explicit assets, compare commits/hashes/resources, validate the downloaded DMG with its external manifest, and verify the downloaded source. Preserve existing public tags/assets unless replacement is explicitly authorized. Continue from the independent public history. Never restore a private graph.

## Ongoing maintenance

Follow [version-update closeout](DEVELOPMENT.md#9-version-update-closeout) for source/artifact correspondence, full artifact inventory, retention and cleanup. Cleanup affects local artifacts only. Documentation-only and cleanup-only work does not bump, rebuild or re-release published versions. Git hosting does not replace Mac-specific media, system-integration or visual acceptance. No publishing, merging, updates or system-tool installation is automatic.
