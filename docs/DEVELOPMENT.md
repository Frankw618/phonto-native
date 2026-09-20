# Development and Operations Guide

Use this guide to take over a working tree or offline source archive without relying on conversations, private videos, or temporary diagnostic directories. Product usage is in the [README](../README.md); code and disk behavior are in [Architecture](ARCHITECTURE.md) and [Protocol](PROTOCOL-AND-PERSISTENCE.md).

## 1. Before starting

Work from the repository root. Inspect `git status --short` and the diff and preserve other ongoing changes. Extracted source must also build without `.git`. GUI metadata is centralized in [`macos/PhontoApp/Info.plist`](../macos/PhontoApp/Info.plist): it is authoritative for version/build, with minimum macOS 26. Installed and source versions may differ; the upstream Cargo version alone is insufficient.

The maintained host runs macOS 27 RC and uses Xcode 27 with the macOS 27 SDK; deployment target 26 does not mean SDK 26. [`script/lib/common.sh`](../script/lib/common.sh) selects the toolchain without changing global xcode-select. The default is `/Applications/Xcode.app/Contents/Developer`; `PHONTO_DEVELOPER_DIR` may select another reviewed local installation, followed by SDK/media revalidation. The maintainer reported stable operation of the installed 0.10.2 build 33 on this host before the repository restart. This is user feedback, not a new verification of every lock-screen, sleep/wake, or restart scenario. Record candidate validation separately; earlier records describe their original environments.

Rust/Cargo, Xcode command-line components, and the SDK must already exist. Preserve Cargo.lock, .cargo/config.toml, and complete vendor. Builds use `--frozen --offline`, reject missing dependencies, never fall back online, and never install tools automatically. SwiftPM has no third-party dependencies and disables automatic resolution. System Swift builds installation support tools; no Python runtime is required.

Record actual versions for each maintenance session:

```sh
rustc --version
cargo --version
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --sdk macosx --show-sdk-version
```

Quit Phonto normally and wait for imports before building/installing. Scripts refuse replacement while PhontoManager or phonto runs and do not kill processes.

Two environment pitfalls:

- Invoke scripts from the repository's canonical case-sensitive spelling (`script/...` or its absolute path). Although the filesystem is case-insensitive, support tools compare path strings; a differently cased alias causes `Path escapes root` and may pollute Swift module caches (`_DarwinFoundation1 defined in both` or compiler signal 11). Remove `target/maintenance-tools` and `target/icon-module-cache`, then retry.
- Do not change tracked files, including documentation, during `check.sh --full`; otherwise `Source changed while compiling; rebuild before delivery` requires rerunning the check. Assess sandbox access to system encoders separately from compiler/media correctness. If the host works but the sandbox reports an encoding-session error, do not label the source corrupt or relax validation to bypass it.

## 2. Common entry points

This table is for developers and maintainers. Users launch `Phonto.app` and use its GUI; the bundled `Contents/Helpers/phonto` is Phonto Native's internal backend. Its compatibility operations remain available without becoming a standalone consumer CLI.

| Task | Command | Result and boundaries |
| --- | --- | --- |
| Development build and launch | `./script/build_and_run.sh` | Complete debug app; opens manager, whose startup only reads the library |
| Build only | `./script/build_and_run.sh --build-only` | Creates dist/Phonto.app without launch |
| Optimized local candidate | `./script/build_and_run.sh --release --build-only` | Optimized ad-hoc build, without notarization/publication |
| Full checks | `./script/check.sh` | Formatting, Clippy, Rust/Swift tests, release build, bundle and isolated-installer checks |
| Source/tests only | `./script/check.sh --tests-only` | No real wallpaper operations |
| Existing bundle only | `./script/check.sh --bundle-only` | Candidate/current-source hashes and isolated-installer checks |
| Install candidate | `./script/install.sh` | Installs dist/Phonto.app to /Applications/Phonto.app and retains old app |
| Roll back latest app installation | `./script/install.sh --rollback` | Requires current app/backup to match latest receipt |
| Archive complete source | `./script/archive_source.sh` | Source, dependencies, manifests, available Git history in dist/snapshots |
| Preview artifact cleanup | `./script/cleanup.sh` | Lists retained/deletion items and sizes without modifying project files |
| Clean artifacts | `./script/cleanup.sh --apply` | Fixed local-build retention policy; see section 9 |
| Test cleanup tool | `./script/cleanup.sh --test` | Temporary fixtures for retention, change rejection, path protection; no actual project cleanup |

Script `--help` is the final parameter reference. Internal [`build_core.sh`](../script/build_core.sh) is called by the build workflow. The old `--cli` mode is rejected. Additional diagnostic modes include `--verify` (process remains alive after launch), `--logs` / `--telemetry`, and `--debug`. Process liveness is not visual/lock-screen acceptance; launch modes cannot be combined.

Rebuild and replace GUI and bundled core together after app changes to avoid protocol mismatch; do not insert a global phonto executable into an existing bundle. Local runtime logs in dist/logs are not committed. Source/app/check manifests establish artifact correspondence, not guaranteed byte-identical reproducible builds.

## 3. Bundle and signing checks

The bundle contains at least the following; public builds also include NOTICE, THIRD_PARTY_NOTICES.md, and licenses/:

```text
Phonto.app/Contents/
  Info.plist
  MacOS/PhontoManager
  Helpers/phonto
  Resources/Assets.car
  Resources/AppIcon.icns
  Resources/BuildManifest.json
```

Localized builds also package both English and Simplified Chinese resources and declare supported languages in the root bundle. Verify actual packaged resources, not only SwiftPM test-bundle availability.

BuildManifest.json records provenance only: app/build/protocol versions, configuration, actual toolchains, SDK, and source hash. It omits whole-app file hashes because codesign changes the executable; embedding a pre-signing hash in the bundle would create a circular dependency.

After signing, create per-file and whole-tree hashes in adjacent `dist/Phonto.app.manifest.json`. Strict candidate validation and installation read this detached manifest and its app together. Transfer both, and rebuild/sign after changes instead of regenerating the manifest to hide a modified payload.

For subsequent consumer releases, the UDZO DMG contains only `Phonto.app` and an `/Applications` shortcut. Source, `SOURCE_MANIFEST.json`, `Phonto.app.manifest.json`, and `SHA256SUMS` remain separate downloads; the app's internal resources and legal files remain unchanged. The rebuilt public repository publishes the 0.10.2 stable baseline without earlier release downloads. See the [Release Guide](RELEASING.md#internal-dmg-maintenance-interface) for internal `create-dmg APP MANIFEST OUTPUT`, `verify-dmg DMG MANIFEST [SOURCE_ROOT]`, and `test-dmg APP` contracts. The external app manifest is mandatory for DMG validation even though it is absent from the image. Missing or mismatched evidence aborts packaging without a ZIP fallback. Use macOS 27's existing `diskutil image create from` with `--format UDZO`, read-only attachment, and `hdiutil verify`; eject only the current operation's returned device and install no new tools.

Pin the source hash before compilation and recheck afterward; reject candidates if source changed. Bundle validation can also require current source to match provenance. An installed Applications app remains self-contained without an extra visible JSON beside it. Exact-copy verification, installation receipt, and backups preserve the relationship.

Support sources in [`script/support`](../script/support): Core.swift supplies file records/hashes, Bundle.swift creates/verifies manifests, Install.swift handles installation and isolated fault tests, Source.swift archives source. Shell entry points select toolchains, check running state, and log. Support tools do not write wallpaper catalogs.

Icon sources in [`Artwork/AppIcon.icon`](../macos/PhontoApp/Artwork/AppIcon.icon) contain editable SVGs and Icon Composer metadata. Compile system appearances with actool, merge generated CFBundleIcon* fields, then sign helper and bundle. Do not replace layered appearances with hand-painted highlights/masks or a single ICNS.

Swift linking must receive Clang `-isysroot` for the same SDK used to compile; scripts centralize:

```text
-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDKROOT"
```

The local Beta once incorrectly recorded deployment target 26 as the SDK marker. Xcode's path alone does not prove SDK 27: bundle validation checks actual versions, helper, resources, strict signing, and Mach-O SDK metadata.

`--release` selects optimization only. Scripts use `codesign --sign -` for local ad-hoc signing, without Apple teams/certificates, account credentials, Developer ID signing, notarization, or public publishing. Strict signature verification does not establish those distribution properties.

Use a verified directly launchable local build for personal installation without adding com.apple.quarantine or repeating Gatekeeper download-first-launch tests. Upload normal GitHub artifacts; separately mark unperformed download checks unverified. “Isolated installer” below means temporary-directory installation/rollback testing, not quarantine attributes or security dialogs.

Source and unnotarized stable releases may be published with maintainer authorization; follow the [Release Guide](RELEASING.md). If Developer ID signing/notarization is later authorized, use Frank's authorized **Developer ID Application** identity and configure a separate workflow. Existing scripts do not provide it. Keep credentials/private keys in controlled local credential tools, never chat.

## 4. Test and acceptance layers

| Layer | Coverage | Does not establish |
| --- | --- | --- |
| Rust temporary fixtures | Non-Phonto preservation, path/selection protection, normalized IDs, zero-write skip, rename, transaction conflict/crash/recovery | Actual system adoption of entries |
| Shared JSON fixtures | Rust/Swift versions, fields, states, commands, errors | Real dual-pipe and process-exit behavior |
| Swift Core / AppStore | Parameter precision, per-item refresh, failure pause, terminal outcome after cancellation, preparation, recovery preflight/confirmation | Mouse interaction or system locking |
| AVKit / SwiftUI hosts | Seven speeds, immediate writeback, pause priority, selection/actual-end loops, trim snapshots, sizing/idempotence | Compatibility with every system/video |
| Isolated installer | First install, replacement, failure fallback, latest rollback, later-change rejection | Changes to actual Applications or wallpaper directories |
| Manual GUI/system checks | Actual windows, native controls, authorized temporary entries, lock/unlock/restart | Anything beyond scenarios actually observed |

Swift media fixtures live in [`Tests/PhontoManagerTests/Resources`](../macos/PhontoApp/Tests/PhontoManagerTests/Resources) and enter only test bundles. A four-second synthetic video and fragmented MP4 sharing compressed samples reproduce overstated duration and end-loop behavior without private videos or temporary environment variables. Its README records provenance, hashes, and manual regeneration. Ordinary tests use committed bytes without ffmpeg or fixture encoding. Manual regeneration uses Swift/Foundation and already installed ffmpeg; it is not a build dependency and installs nothing.

For narrower checks, retain the Swift SDK-link flags:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
cargo test --frozen --offline
cargo clippy --frozen --offline --all-targets -- -D warnings
/usr/bin/xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests \
  --disable-automatic-resolution \
  -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDKROOT"
```

Required encoding regressions use repository synthetic media and run normally. Expensive performance comparisons remain explicit and are not counted as default passes. Known intermittent result: interrupted_steps_can_be_recovered_after_process_restart failed once at recovery in a parallel full run on 2026-09-08; retries and subsequent runs passed. If it recurs, record concurrency and logs rather than ignoring it. Inspect test lists/source requirements; a normal-suite pass is not an optional-benchmark or lock-screen pass. Record encoded frame counts/timing, not file existence alone. See the [Changelog](CHANGELOG.md) for historical results and manual boundaries.

Rust `tests/fixtures/media/motion-4s.mp4` is 640×360, 24 fps, four seconds, generated with public AVFoundation. `generate-duplicates.swift` makes duplicates-4s.mp4 with one duplicate in every three frames: 32 of 96, effective 16 fps. fragmented-duration.mp4 copies the Swift fixture: approximately eight declared seconds but four sample seconds, checking sample-based probe duration/rate. Default encoding tests cover selection 1–3 seconds at 0.5/1/2×, retaining 48 frames and producing 4/2/1 seconds with one timescale-tick tolerance. Offline output may have only a base layer; the real-time retry now supplies a synthetic positive two-layer case while negative tests retain rejection of incompatible output. Compatibility does not establish real locking. The older external-media test remains ignored by default.

Before real wallpaper acceptance, dry-run explicitly authorized temporary copies, record catalog/selection/source hashes, perform only the bounded import/preview/rename/duplicate/delete sequence, and compare afterward. Any moved test source must be disposable. Frank observes locking, repeated locking, unlock still frames, sleep/wake, and restart; unobserved behavior stays untested.

## 5. App installation and rollback

Validate candidates with their detached manifests, then copy and verify the old-app backup. Stage the candidate beside the target, verify source/target stability, switch, and update the receipt only after validation. On ordinary failure, remove only the newly activated candidate if it still matches its hashes. If a moved target was concurrently updated, reject candidate activation and restore that moved version unchanged. If another update now occupies its old location, preserve state/backups without overwrite. Rollback pins source/target hashes from the receipt and never adopts later external changes as a new acceptable baseline.

Defaults: source dist/Phonto.app, target /Applications/Phonto.app, backups dist/install-backups, with management markers and latest receipt. `--source` selects a candidate with its adjacent manifest, e.g. custom.app requires custom.app.manifest.json. `--target` / `--backups` change app locations only, not wallpaper-transaction backups. For disposable isolated experiments:

```sh
./script/install.sh --target /tmp/phonto-install-example/Phonto.app --backups /tmp/phonto-install-example/backups
./script/install.sh --target /tmp/phonto-install-example/Phonto.app --backups /tmp/phonto-install-example/backups --rollback
```

These are examples, not unrelated-app or non-Phonto-backup targets. Rollback requires a previous app; a first install has none. Reject rollback when current app/backup differs from the latest receipt. App rollback and system-catalog recovery are separate; downgrading cannot teach an older core newer transaction formats.

## 6. Wallpaper inspection, recovery, and troubleshooting

Start with the GUI's library, Details, **Confirm Ownership…**, **Storage & Cleanup…**, and recovery inspection. The examples below are the developer-facing internal backend interface, not normal product usage. When a scoped investigation requires them, use the identified bundled core rather than PATH:

```sh
PHONTO_HELPER="/Applications/Phonto.app/Contents/Helpers/phonto"
"$PHONTO_HELPER" --help
"$PHONTO_HELPER" list-lockscreen-wallpapers --json
"$PHONTO_HELPER" probe-lockscreen-video "/absolute/path/video.mp4" --json
"$PHONTO_HELPER" install-live-lockscreen "/absolute/path/video.mp4" --start 1 --end 4 --speed 0.5 --if-exists skip --dry-run --json
"$PHONTO_HELPER" diagnose-lockscreen-video "/absolute/path/video.mp4"
"$PHONTO_HELPER" check-lockscreen-video "/absolute/path/video.mp4" --start 1 --end 4
"$PHONTO_HELPER" check-lockscreen-video "/absolute/path/video.mp4" --tidy-frames
"$PHONTO_HELPER" check-lockscreen-video "/absolute/path/video.mp4" --start 0 --end 4 --interpolate-fps 240
```

Dry-run only inspects; remove it only for currently authorized changes with explicit parameters. Diagnose read-only decodes originals or outputs and reports interval histograms, duplicate ratio, effective rate, and HEVC layers. Check performs a full temporary transcode, compatibility check, and thumbnail, then deletes output; failures expose the same detail as real import without touching the library.

Estimate interpolation cost with short selections: on the recorded M4 Max, 4K generated frames took about 32 ms each, approximately 7–8 processing seconds per 240 fps output second, plus over ten seconds for initial processor model compilation. stderr interpolate/complete diagnostics report frame counts/stage timing. ID-based rename/delete and state fields are in the protocol guide; sample UUIDs are not your assets.

Wallpaper transaction backups live in `~/Library/Application Support/Phonto/backups`; recover only latest. GUI provides inspection/confirmation; maintenance commands are:

```sh
"$PHONTO_HELPER" restore-lockscreen-backup "txn-actual-id" --dry-run --json
"$PHONTO_HELPER" restore-lockscreen-backup "txn-actual-id" --json
```

Only the second writes, after the first check and current authorization. Restoring a first import removes it and requires deselection. v2 rename recovery changes names without copying media; v1-only maintenance binaries cannot restore it. Never copy before.json directly over the system catalog to bypass later-change detection.

The native **Storage & Cleanup** window provides explicit historical cleanup. The equivalent maintenance preview is:

```sh
"$PHONTO_HELPER" cleanup-lockscreen-backups --dry-run --json
```

Confirm the inspected set by passing its returned token to `cleanup-lockscreen-backups --plan-token TOKEN --json`. Tokens are state-specific; rerun the preview if the library or backup inventory changes. Automatic transaction cleanup never sweeps historical data on launch, list, skip, or dry-run.

### Ownership, selection, and uncertain evidence

Distinguish these conditions before choosing an action; they can coexist:

| Condition | Evidence | GUI-first response |
| --- | --- | --- |
| Ownership drift | **Ownership needs confirmation**, `ownership_changed`, or `unsafe_entry` with `backend.detail.ownership_identity_changed` | Review **Confirm Ownership…**, including recorded/current sizes. Confirm only if the files are still Phonto's and were not replaced by you. This updates managed-file identities without reading originals or rewriting media. A reboot or OS update alone no longer produces this condition (0.10.2); if every entry shows it after an update, check the installed build first. |
| In use | **In Use**, `in_use`, or selection contexts referencing Desktop, Screen Saver/Idle, a Space, or a display | Select another item in the indicated System Settings slot, then refresh. Ownership confirmation does not clear a selection or authorize deletion of an in-use resource. |
| Uncertain evidence | Unknown selection, unsafe paths/types, shared references, unrecognized records, missing provenance, or a failed catalog read | Retain files and inspect Details. Fix the specific read/access problem and inspect again; an error is not evidence of an empty library or permission to adopt/delete unknown files. |

The GUI's adoption flow first calls `adopt-lockscreen-ownership ID --dry-run --json`, displays the returned evidence, and only after confirmation calls `adopt-lockscreen-ownership ID --plan-token TOKEN --json` with that preview's token. The backend rechecks the catalog entry, recorded receipt, and current managed-file identities under the operation lock in a ready state. A changed preview must be inspected again; never reuse a token to approve a later replacement. Adoption applies only to an entry still exclusively attributed to Phonto. It does not repair arbitrary orphaned files, bypass shared-reference/selection checks, or finish a pending recovery.

### Orphans and killed-import staging

Use **Storage & Cleanup…** to preview files no longer listed in the catalog and staging left by an interrupted import. Orphan media is removable only with a matching ownership receipt or byte-equal validated terminal snapshot, with any terminal identity evidence preserved. Cleanup checks catalog/shared references, selection, pending recovery, presence, and each file's identity again before removal. It persists snapshot-derived receipts before discarding the media or its last proof. Selected, changed, unproven, or unreadable-selection cases remain retained with a reason; an unfinished journal never proves an orphan disposable.

A journal-less `backups/txn-*` directory is disposable only when it matches the killed-import staging layout: recognized `before.json`/`after.json`, staged `new-video.mov`/`new-thumbnail.png`, allowed `.DS_Store` and system `thumbnail-*` temporary contents, no old-media copies or unknown files, and no `latest` pointer to it. The recognized layout is a boundary checked by the backend, not permission to delete any directory with a similar name. Replacement remnants containing old media remain recovery material.

If reimport reports `backend.detail.orphan_media_present`, inspect and confirm removal of the proven remnants in Storage & Cleanup before retrying. `backend.detail.unowned_target_exists` instead means ownership is unproven; retain it for investigation. Partial cleanup is retryable through a fresh preview and does not turn a committed import into a failed import. Never manually edit the catalog, ownership ledger, journals, or selection store, delete managed files by UUID-shaped name, or copy an old catalog over current state.

Complete uninstall is coordinated from **Uninstall Phonto Native**. It launches and verifies the temporary uninstall helper before removing wallpaper data, waits for all started subprocesses, then removes preferences and the inspected running app installation. The core's `uninstall-lockscreen-wallpapers` and `finalize-uninstall-state` are phases of this workflow, not a replacement for the complete app flow. Precommit interruption uses explicit `--recover`; postcommit interruption only continues cleanup. Keep recovery and application rollback separate.

Test complete uninstall with temporary installations and synthetic `Paths` fixtures, never by overriding HOME or deleting the actual user library. Current-user unwritable installations and read-only volumes are blocked at preflight. Do not add privileged services or administrator shell commands to bypass these checks. Original videos, other applications/providers, other users, source trees, downloads, and shared macOS databases are outside app uninstall scope.

| Symptom | First checks |
| --- | --- |
| Empty library or missing Phonto category | List error and actual catalog; read failure is not emptiness; inspect other wallpaper tools' category writes |
| busy | Is a Phonto task still completing naturally? |
| catalog_changed | Other tool/system catalog writes; reload, never whole-catalog overwrite |
| recovery_required | latest and journal phase; read-only recovery preflight |
| Ownership needs confirmation | Review the token-bound GUI ownership preview; distinguish identity drift from uncertain provenance. Every entry flagged right after a reboot or OS update points at a build older than 0.10.2, not at drift |
| Deletion blocked | Read the specific ownership, selection, path, shared-reference, or recovery reason; confirmation of one condition does not clear the others |
| Retained orphan or killed-import staging | Storage & Cleanup report and matching terminal/receipt evidence; unknown or old-media remnants remain retained |
| Preview succeeds but import fails | Localized queue/banner explanation and English diagnostics; reproduce with check, inspect frames with diagnose, retain validation |
| In Use on a wallpaper not displayed | Desktop versus screen-saver label; replace retained Idle selection in System Settings → Screen Saver, then refresh |
| Missing control strip | Native auto-hide and actual pointer activity; an automation screenshot alone is insufficient |
| Preview unresponsive or memory growing | Main-thread sample; Observation → KVO → repeated setter; retain real-host regression |
| Imported library stale in System Settings | Player-refresh diagnostics; reopen System Settings without writing selection to fake success |

## 7. Source archives and offline handoff

`./script/archive_source.sh` creates a timestamp/source-hash directory in dist/snapshots; `--output DIR` changes destination. Contents:

- `Phonto-version-source.tar.gz`: allow-listed source, docs, scripts, icons, synthetic fixtures, lockfiles, complete vendor, and an embedded SOURCE_MANIFEST.json.
- SOURCE_MANIFEST.json: per-file records, aggregate source hash, version, available Git information.
- PENDING_CHANGES.txt: audit of uncommitted changes at archive time, not an implicit commit.
- CHECKSUMS.json: archive checksum and source hash.
- history.bundle, when Git exists: reachable independent-project history for local recovery only. It neither replaces the source archive containing uncommitted files nor belongs in public release assets.

Exclude caches, dist, logs, system backups, private originals, and credentials. Synthetic media in test directories are explicitly allowed. Compare hashes before/after copying and fail on changes; archive only after files freeze. Source builds without .git and requires no restored upstream/private history.

Verify CHECKSUMS, then extract into a separate empty directory without overwriting active work. Use the version recorded by the archive:

```sh
PHONTO_RESTORE_DIR="$(mktemp -d)"
PHONTO_RESTORE_VERSION="0.10.2" # Replace with the actual archive-manifest version.
tar -xzf "/absolute/path/Phonto-$PHONTO_RESTORE_VERSION-source.tar.gz" -C "$PHONTO_RESTORE_DIR"
cd "$PHONTO_RESTORE_DIR/Phonto-$PHONTO_RESTORE_VERSION"
./script/check.sh --tests-only
./script/build_and_run.sh --release --build-only
```

Offline means no project-dependency downloads; usable Xcode/SDK and Rust are still required and not bundled. Tool installation/migration needs authorization. Archiving neither commits, pushes, creates remotes, nor grants publication permission.

## 8. Upstream updates and maintainability

Preserve original docs and demonstration in [`docs/upstream`](upstream/ORIGIN.md), baseline 18d583b, available upstream. Public/local Git history starts at Phonto Native's initial version, without inherited upstream/private commits.

Evaluate upstream source in a separate temporary directory and compare relevant media, FFI, dependency, license, and catalog changes. Selectively implement useful changes instead of merging the old graph. Public pushes, tags, releases, remote creation, and new dependencies follow current-task authorization.

For future system-format changes, repair the Rust boundary first. Loop analysis already uses read-only preparation; future analysis likewise returns candidates for confirmation, then updates selection while retaining speed. Do not preemptively add plugins, another media player, or a write path around transactions.

For 0.7.6, Frank explicitly authorized enabling existing objc2-core-media CMBlockBuffer for compressed-video-sample diagnostics, without new crates, versions, or downloads.

Vendored feature flags are dependency changes too: explain/obtain authorization before enabling, then update Cargo.lock offline (`cargo build --offline`, followed by frozen verification). Interpolation currently enables objc2-video-toolbox VTFrameProcessor, VTFrameProcessorConfiguration, VTFrameProcessorParameters, VTFrameProcessorFrame, VTFrameProcessor_FrameRateConversion, objc2, objc2-foundation, plus objc2-core-video CVPixelBufferPool. Vendored VTFrameProcessor_LowLatencyFrameInterpolation remains disabled; it targets lower-quality, low-latency game interpolation.

## 9. Version-update closeout

Complete these after each version update; cleanup never replaces code, artifact, or actual-UI acceptance.

1. Check Info.plist, changelog, default English README.md, and README.zh-CN.md. Synchronize Rust/Swift, shared fixtures, and docs for parameter/protocol/storage changes. Keep usage in README and acceptance history in the changelog.
2. Match final app, detached manifest, and source; for releases, check tag, asset hashes, full corresponding source, and both READMEs in the source manifest. Post-build docs edits change source hashes too; do not label an old app as built from the new tree.
3. After active tasks finish normally, preview `./script/cleanup.sh`, inspect deletions, then run `./script/cleanup.sh --apply`. Investigate unknown directories, uncommitted source, and other tasks' files; never infer deletability from names.
4. Record project size before/after and retained releases/rollback packages. Unperformed window, lock-screen, and download-first-launch checks remain unverified. Documentation/cleanup-only work uses focused checks without full media regression or re-release.

Cleanup replaces dist/cleanup-report.json with deletions, retained items, and logical sizes. When separate build evidence is needed, summarize it in dist/validation-summary.json, replacing it for the new version. These reports stay out of Git/release assets.

Retain current dist/Phonto.app and detached manifest, current and one previous release, latest installation receipt and verified rollback package, and the latest ten logs. A higher-version unreleased temporary directory is not the current release and does not replace the previous release. Retain higher versions pending investigation rather than deleting them as old.

Use recorded task-created temporary directories for independent clones, extracted-source builds, and download verification. Keep compact results and remove those directories afterward, without wildcard cleanup of unrelated temporary files.

Default caches are target/<host-triple>, target/swift-gui, target/swift-tests, target/maintenance-tools, and target/icon-module-cache, within a combined 2 GiB logical-file budget. Above budget, clean only allow-listed caches while retaining active maintenance tools. Remove old target/debug, target/release, and duplicate experiment caches only within explicit scope; normal builds recreate them. Distinguish logical totals from actual project allocation and net reclaimed space, including hard-link effects.

Review expired QA media, stage candidates, duplicate backups, and source snapshots before removing explicitly listed cleanup paths. Old snapshots are not guaranteed byte-rebuildable; confirm whether unique content remains needed or is obsolete instead of a blanket “rebuildable” claim. Archives support stage recovery without permanent per-run accumulation.

`dist/install-backups` contains app rollback data, separate from wallpaper transactions in `~/Library/Application Support/Phonto/backups`. Project cleanup never touches real wallpapers, originals, system transaction backups, vendor, or Git history. Temporary paths in historical changelog entries identify past evidence, not permanent retention guarantees.

## Explicit quality comparisons

`tests/fixtures/media/generate-detail.swift` uses public AVFoundation to generate four-second 4K/24 fps fine-texture motion. Compile/run only for explicit quality assessment; output to temporary storage or dist/qa rather than adding large generated videos to default fixtures.

Ignored test video_toolbox_transcode_matches_verifier accepts PHONTO_TEST_VIDEO, PHONTO_TEST_START/END/SPEED, PHONTO_TEST_TIDY=1, PHONTO_TEST_INTERPOLATE_FPS=120|240, PHONTO_TEST_BITRATE_BPS, and PHONTO_KEEP_TEST_OUTPUT=1. Bitrate override exists only in test builds and on that test thread; production helper ignores these variables. Run explicitly with `cargo test --release --frozen --offline video_toolbox_transcode_matches_verifier -- --ignored --nocapture --test-threads=1`; outputs still pass compatibility checks and stay in temporary directories.

`script/measure-sharpness.swift VIDEO 0 0.5 2 3.5 [--frames-dir DIR]` reports requested/actual frame times, dimensions, and luma Laplacian variance, optionally saving unscaled PNG frames. Compare old/new bitrates with identical input, range, and encoding mode. Equal times after normalization may represent different original frames. Sharpness is supporting evidence, not proof of quality or losslessness.

## Ordering acceptance

`reorder-lockscreen-wallpapers ID... --dry-run --json` validates a complete order; actual execution requires current real-catalog authorization. Fixtures cover interleaved Apple/Phonto slots, unknown category/subcategory fields, unchanged/dry-run zero writes, append/replace, v3 interruption/checkpoint races, snapshot tampering, and byte-exact restoration. GUI draft dragging/cancellation needs no real catalog write. After a real save, separately compare System Settings order. App rollback does not restore ordering; old 0.5.x cannot read v3 backups.

## Loop-analysis acceptance

`analyze-lockscreen-loop VIDEO --start S --end E --speed R --min-seconds 2 --max-seconds 180 --json` reads source only and accepts existing normalization/interpolation options. Default regression uses loop-6s.mp4: 640×360, 24 fps, 144 frames, 48-frame closed cycle, generated by generate-loop.swift. Cover periodic/nonperiodic/static/duplicate/VFR input, search windows, microsecond boundaries, ranking/counts, and actual plain/normalized/120/240 output seams. Interpolated tails wrap to selection start. For 120/240 outputs, compare rendered wraparound-step size with neighboring steps; generated-frame model jitter is amplified by velocity-based scores at high rates. Nonzero track start is covered by reader-range construction, not misrepresented by a movie with leading blank content.

GUI checks cover preserved speed on application, candidate invalidation after output-setting changes, cancel/reopen/switch rejection of old callbacks, and Cmd-Q waiting for natural analysis/cancellation completion. Native hosts cover 1030×810 and 960×730 editors; Frank observes final lock-screen loops.

### macOS drag registration and acceptance

Declare `local.frank.phonto.library-reorder` in Info.plist UTExportedTypeDeclarations as a public.data subtype, matching source UTType. Restart after declaration changes. For a same-version local reinstall, when needed refresh only that bundle with the existing `/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Phonto.app`; do not reset all LaunchServices.

Boundary logs use subsystem local.frank.phonto.manager / LibraryReorder and record type recognition, session-end operation, and typed-drop acceptance only, without IDs, tokens, names, or paths. A one-process CoreTransferable roundtrip is not mouse-drag acceptance. Frank manually validated build 18, with move/typed acceptance in logs; saved system-category ordering remains a separate observation.

## Stabilization regression entry points

Original Rust tests were split into recovery_tests.rs, media_tests.rs, and cadence_tests.rs; shared fixtures/protocol tests remain in tests.rs. New defect coverage lives in recovery_snapshot_tests.rs, media_diagnostics_tests.rs, cadence_stability_tests.rs, and processing_tests.rs. Short name filters still work.

`tests/fixtures/media/generate-diagnostics.sh` uses already installed ffmpeg only for explicit fixture maintenance, generating small Main/Main10, AAC/no-AAC, and fragmented examples. Default tests consume committed bytes without requiring ffmpeg. Swift audio-tail.mp4 covers about 1.08 seconds/26 video frames with roughly two seconds of audio; provenance/regeneration are in the test-resource README.

The native toolbar has three groups: add/reorder/refresh share ToolbarItemGroup; search and the System Settings action have separate ToolbarItems, divided by fixed ToolbarSpacer. Check group backgrounds, search, processing annotations, and hit areas at 860×580, 1120×760, and maximized. The plain Search field has 12-point horizontal insets within its native toolbar background; inspect the placeholder, active input, and inactive-window states. Successive loop-candidate applications must preserve the list and avoid title suffixes. Continue actual-player-host checks for trimming/ordinary preview.

## Language validation

Keep repository-owned docs, comments, CLI help, and technical diagnostics in English while preserving both top-level READMEs, upstream originals, licenses, and Unicode test data. The UI supports only Simplified Chinese and U.S. English and follows the first preferred language at launch: Simplified Chinese selects Chinese; other primary languages select English, even if Simplified Chinese appears later. There is no app settings screen or persistent language override. Do not change regional settings to select UI language.

Test fresh processes for zh-Hans/zh-CN/zh-SG, en-US/en-GB, Japanese followed by Simplified Chinese, Traditional Chinese followed by Simplified Chinese, and missing/unknown preferences. Check packaged resources, native menus/file panels/AVKit controls, translated error arguments, keyless/unknown-key fallback, and unchanged persistent preferences. Inspect both languages at actual window sizes, including long errors, storage paths, queues, editor, and license window. External System Settings/Finder and login-session services remain outside the app's language control.

`PhontoCore/Resources/{en-US,zh-Hans}.lproj` contains matching `.strings` and `.stringsdict` tables. Use `L10n.text`, `L10n.format`, or `L10n.plural` with stable keys; keep complete sentences and matching argument types. User names and paths are data, never localization keys. `AppLanguage.bootstrap` must precede every bundle-localization lookup; a SwiftUI locale override alone does not select AppKit/AVKit resources. The app scene also applies the selected locale to SwiftUI formatting without writing the computer's regional preferences.

`script/check_localization.swift`, included in `script/check.sh`, validates resource syntax, keys, placeholders, plurals, Rust detail keys, documentation links, and the maintenance-guide archive entry. `verify-bundle` launches the assembled executable's read-only `--localization-probe` in fresh processes with `-AppleLanguages` arguments. This probe checks application/native-framework languages, permission strings, and unchanged persistent preferences before creating any UI or reading the wallpaper library.

For focused hosted-layout review, use a fresh Swift test process with `PHONTO_TEST_LANGUAGE=en-US` or `zh-Hans` and a layout-test filter. `PHONTO_UI_SNAPSHOT_DIRECTORY` optionally saves synthetic library, queue, and editor captures. Do not use these overrides with unrelated tests in the same process. Cached view captures can omit native/layer-backed controls and video; use actual application screenshots and accessibility inspection for native-control acceptance. English wording should stay concise, and translated labels must fit the existing minimum window sizes without smaller fonts or hidden actions.
