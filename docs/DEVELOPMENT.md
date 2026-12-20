# Development and Operations Guide

Start with the [build guide](BUILDING.md) for a local app and [user guide](USAGE.md) for everyday workflows. See [AGENTS.md](../AGENTS.md) for operating rules, [Architecture](ARCHITECTURE.md) for code ownership and [Protocol](PROTOCOL-AND-PERSISTENCE.md) for wire and storage contracts. This guide covers commands, acceptance, recovery and retention. Keep candidate results in the local `dist/validation-summary.json`. Historical test counts and temporary paths cannot establish current acceptance.

## 1. Before starting

Inspect the working tree and preserve other work. `macos/PhontoApp/Info.plist` defines the app version, build and minimum OS. The Cargo package version identifies the internal backend. Use the immutable archive corresponding to an installed app when investigating a prior build. Documentation and maintenance changes alone do not require rebuilding or republishing a release.

`script/lib/common.sh` selects the reviewed Xcode without changing global `xcode-select`, resolves SDKROOT with xcrun, and supplies `PHONTO_SWIFT_LINK`. Record the actual tool versions for each build using the same shell environment as the scripts.

```sh
/bin/bash <<'SH'
source script/lib/common.sh
rustc --version
cargo --version
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
xcrun swift --version
SH
```

Compare the results with the [reference environment](BUILDING.md#before-you-start). The deployment target and SDK version serve different purposes. Explain and obtain authorization for toolchain changes or new dependencies. Preserve `Cargo.lock`, `.cargo/config.toml`, the complete Rust vendor snapshot and the pinned `macos/PhontoApp/Vendor/Solar` package with its source record and license. Keep `Vendor/StellariumSkyReference` with its original mesh, offline generator, source and license records alongside the generated runtime lookup. Rust uses `--frozen --offline`. Swift disables automatic resolution. Missing dependencies must fail without a network fallback.

The scripts reuse the internal support executable only when its sources, selected compiler and SDK, flags and cached executable digest match. A failed recompilation never replaces the last complete tool. Cleanup previews retain their isolated, non-caching build path.

Before building or replacing an app, let operations finish, disable automatic switching if enabled, wait for writers and helper unregistration, then quit normally. Even `--build-only` checks processes, the current GUI login domain, service registrations and retained probe state. The scripts never kill transactions. If a check fails, preserve the state and resolve the reported cause. A different checkout shares the same login domain. Never override `HOME` for testing. Source tests and read-only artifact reviews can run independently with isolated fixtures.

Use the repository's canonical path spelling. Differently cased aliases can fail path guards or corrupt module-cache assumptions. If duplicate-module/compiler failures follow such an alias, remove only the identified generated caches and retry canonically. Do not change source during a final build; a changed source hash requires a new build. Sandbox encoder restrictions are distinct from media/code failures and do not justify weaker validation.

## 2. Common entry points

Users launch `Phonto.app`. The bundled `Contents/Helpers/phonto` is Phonto Native’s internal backend. Repository support tools are for maintenance only. Choose one command for the intended task. Publication of source requires no release packaging.

| Task | Command | Scope |
| --- | --- | --- |
| Debug build and launch | `./script/build_and_run.sh` | Opens Phonto Development with a separate identifier and no launch agents. Startup reads the library |
| Build without launch | `./script/build_and_run.sh --build-only` | Debug candidate |
| Optimized local candidate | `./script/build_and_run.sh --release --build-only` | Uses the selected local signing mode without publication |
| Full checks | `./script/check.sh --full` | Source tests, optimized build, bundle verification and temporary installer, rollback and DMG fixtures |
| Source checks | `./script/check.sh --tests-only` | No real wallpaper operations |
| Existing candidate checks | `./script/check.sh --bundle-only` | Exact source/bundle correspondence plus installer/DMG fixtures |
| Install / latest app rollback | `./script/install.sh` / `./script/install.sh --rollback` | Verified receipt and previous app |
| Source archive | `./script/archive_source.sh [--output DIRECTORY]` | Full offline corresponding source |
| Cleanup preview / apply | `./script/cleanup.sh` / `./script/cleanup.sh --apply` | Section 9; apply requires idle app/build/test processes |
| Cleanup fixtures | `./script/cleanup.sh --test` | Synthetic temporary repository only |

Use `--help` for the available options. The launch modes `--verify`, `--logs`/`--telemetry` and `--debug` are mutually exclusive. A successful launch establishes process readiness only. `--cli` is retired. Build the GUI and bundled core together. Never insert a global backend into a signed app. Preserve a known app and its detached manifest as a pair.

For targeted Swift tests, reuse the selected SDK flags and replace `TEST_NAME` with the test filter.

```sh
/bin/bash <<'SH'
source script/lib/common.sh
xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests \
  --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}" --filter TEST_NAME
SH
```

The canonical check runs the thumbnail rendering and transient rules-lease deadlines in a separate serial group, and the real `NativePlaybackTests` suite in its own process after the remaining Swift tests. Its cases are serialized because they use shared AppKit/AVFoundation resources and short wall-clock readiness deadlines. Keep their mounted-view, playback, cancellation and update-budget assertions intact; do not enlarge deadlines to absorb unrelated layout-test work. This process isolation does not serialize the application's own operations or replace concurrency fixtures.

### Verify a source checkout

For a public source update, check the files in the intended commit from a separate, clean checkout. A local source archive can include untracked files, so a successful archive build alone cannot establish that the commit is complete.

1. Inspect the tracked files, script executable bits, vendored dependencies, synthetic fixtures and legal resources. Use a fresh checkout without the original build caches or personal signing preferences. Confirm there is no exported signing override. Keep existing personal signing pins intact.
2. For application changes, run `./script/check.sh --full` in the logged-in desktop session with rustfmt and Clippy available. This already runs the optimized build from [Building](BUILDING.md). It creates and mounts temporary test images and exercises installation and rollback in isolated directories. It does not publish packages or replace an installed app. Source tests alone do not exercise that build. For documentation-only edits, check the changed links, examples and localization with `xcrun swift script/check_localization.swift` under the selected Xcode. Review external links and fenced commands separately.
3. After a full build, compare `dist/Phonto.app/Contents/Resources/BuildManifest.json` with the intended Git commit, app version, build and selected tools. Check for `configuration` of `release`, `signing_mode` of `adhoc`, an empty `git.pending_changes` array and matching source hashes in the embedded and detached manifests. Confirm the checkout remains clean, including untracked files. Keep logs local.
4. Report blocked and unobserved scenarios separately. A fixture pass cannot establish that the installed login service, location permissions, lock screen or a downloaded app work on a user's Mac. Follow the [source publication policy](RELEASING.md) only when authorized.

## 3. Bundle and signing checks

`Contents/Resources/BuildManifest.json` inside the app records versions, configuration, actual tools and SDK, and the source digest. The adjacent `Phonto.app.manifest.json` inventories the final signed files, modes and aggregate payload hash. It must travel with a candidate for verification and installation. Do not regenerate a manifest to bless a changed or untrusted payload.

Verify strict signatures, Mach-O SDK metadata, icons, legal/resources, both languages, backend, nested automation helper and uninstaller, and both LaunchAgent plists. The probe job is opt-in; bundling its plist does not register it. Helper `--self-check` reads contract versions without services or user state. Support code is in `script/support`; it does not write wallpaper catalogs.

The source hash is pinned before compilation and rechecked afterward. Installed copies are self-contained; they need no visible sidecar in Applications. Receipts and exact-copy checks retain their relationship to the detached manifest. Post-build source changes are recorded separately and must not relabel an earlier app.

Compile layered `Artwork/AppIcon.icon` with the selected actool, merge metadata, then sign. Keep the common SDK linker flags; they prevent deployment-target/SDK confusion. `--release` changes optimization only. Neither local signing mode provides Developer ID or notarization.

### Personal signing and update checks

A fresh checkout without a signing preference defaults to ad hoc signing. For personal use, select a valid Apple Development identity from `security find-identity -v -p codesigning`. Save its exact 40-character certificate fingerprint on one line in the ignored `.codex/apple-development.sha1` file, or supply it as `PHONTO_SIGNING_SHA1` for an isolated checkout. This value selects a certificate in the login keychain. Never export private keys or put personal signing configuration in source, logs or release assets. The signed executable itself contains its signing certificate.

With a pin present, the build signs the backend, automation agent, uninstaller and enclosing app with that identity. An invalid, expired or conflicting selection stops the build. A personal installation checks the selected certificate again before replacement. The installer refuses an ad hoc replacement of an existing Apple Development installation. Review a renewal explicitly, retain the signing team and identifiers, and test cross-version requirements before replacing the pin. An old verified receipt can still roll back to its exact earlier app. Only an explicit `PHONTO_SIGNING_MODE=adhoc` with no exported fingerprint selects a separate ad hoc build in a pinned checkout.

Use `./script/test-signed-updates.sh --compile-only` for ordinary checks. With explicit authorization, `./script/test-signed-updates.sh --run` tests three signed helper versions and two upgrades under a unique disposable label in the user's Applications directory. Each version must launch on the first attempt, write its own receipt, match the launchd PID and parent version, drain and unregister. No production helper, rules or wallpaper data participate. An unconfirmed removal retains the fixture for scoped cleanup. This check cannot establish that a legacy production registration has migrated.

For a personal migration, additionally verify two successive full signed app replacements in an isolated installation folder. Check the preceding designated requirements against each new component, the changing agent CDHash, the installation probes, receipt chain and rollback. Before and after each live test inspect the production service target separately. The first move from an ad hoc identity may need the existing bounded recovery. Keep that recovery in both signing modes. [Publication policy](RELEASING.md) covers packaging and strict DMG checks for separately authorized future binary releases.

For personal installation, use the verified local build directly. Do not add quarantine or repeat download-first-launch tests. Local launch and signature checks do not prove downloaded first launch; record that limit when untested.

## 4. Test and acceptance layers

| Layer | Establishes | Does not establish |
| --- | --- | --- |
| Rust temporary fixtures | Ownership, selection preservation, IDs, zero-write paths, conflicts and recovery | Actual system adoption/playback |
| Shared JSON fixtures | Rust/Swift wire fields and compatibility | Native subprocess behavior |
| Swift core/store tests | Parameters, queues, cancellation/drainage, state transitions | Real mouse or system behavior |
| Native AVKit/SwiftUI hosts | Mounted-player refresh, trim/playback behavior and layout | Every video or OS configuration |
| Installer/DMG fixtures | Replacement/rollback guards, exact payload and device cleanup | Real installation or downloaded launch |
| Automation fixtures | Draft revisions, scheduler/alignment, location policy, barriers and compatibility | Native permission, sleep/login or long-running operation |
| Authorized live acceptance | Only the specific observed scenarios | Untested scenarios |

Use committed synthetic media from `tests/fixtures/media` and `macos/PhontoApp/Tests/PhontoManagerTests/Resources`. Their generators and fixture notes record provenance. Normal tests require neither ffmpeg nor private videos. Regeneration uses already installed tools only. Verify encoded frames and timing in addition to file existence. The optional external-media benchmark remains ignored unless explicitly run. A one-off rerun after an intermittent failure cannot establish a full-suite pass. Preserve the failure and concurrency evidence.

Keep regression tests tied to distinct failure modes. Merge overlapping fixtures/assertions into parameterized cases without dropping migration, error or recovery branches. Use small representative inputs for ordinary semantic equivalence; reserve scale matrices and repeated timing trials for ignored diagnostics. Runtime-only tests should not construct/sign app bundles. Wait for the existing operation's completion or an explicit blocked-worker signal; use deadlines only as failure bounds, not elapsed-time proof that work ran. Debug-only observation seams must add no release state or behavior. Count test functions separately from parameterized cases and repeated runs.


For model status checks, exercise both an active trim in a different draft and an attached comparison sheet. A model request can finish after either opens. Keep editing available and allow a fresh check after dismissal.

For the Prepare Wallpapers regression, confirm with a focused Chinese name, with a Latin name and after moving focus. Exercise marked text and repeat submission. Assert that the field editor resigns before disabling, the checkpoint retains the name, and only one job is created. A mounted field editor is separate evidence from a live input method.

Before testing real wallpapers, dry-run the authorized operation, record selection, catalog and source hashes, perform only the agreed import, preview, rename, duplicate or deletion sequence, and compare afterward. The user must directly observe lock-screen motion, repeated locking, the still frame after unlocking, sleep/wake and restart. Record each observation separately from automated results.

## 5. App installation and rollback

Default candidate: `dist/Phonto.app`; installation: `/Applications/Phonto.app`; receipts: `dist/install-backups`; application state: `~/Library/Application Support/Phonto`. The installer verifies the candidate and old app, stages alongside the target, rejects concurrent changes, and commits the receipt only after a verified replacement. Rollback requires both current and previous hashes to match; a first install has no previous app. After the receipt commits, failure to remove a displaced app or finalize retired automation state is reported as a cleanup warning with the retained path. It must not be swallowed, erase another warning, or roll back the committed installation.

`--source custom.app` requires `custom.app.manifest.json`. A custom target also requires an explicit state root. Disposable fixture examples:

```sh
./script/install.sh --target /tmp/phonto-install-example/Phonto.app --backups /tmp/phonto-install-example/backups --state-root /tmp/phonto-install-example/state
./script/install.sh --target /tmp/phonto-install-example/Phonto.app --backups /tmp/phonto-install-example/backups --state-root /tmp/phonto-install-example/state --rollback
```

App rollback and wallpaper-transaction recovery are separate. Disable/unregister automation and clean only the owned probe before downgrading. The installer checks operation/agent/rules/runtime/manual leases. Incompatible automation state is retired intact to a hash-bound receipt backup; failed replacement restores it, compatible bytes remain unchanged, and retired settings are never automatically re-enabled. Preserve these backups even when their receipt becomes nonlatest. The exact destination-version matrix is in [automation persistence](PROTOCOL-AND-PERSISTENCE.md#automation-persistence). Never remove evidence to force an unsupported downgrade.

### Automation deployment and acceptance

The developer launcher creates a separate `local.frank.phonto.manager.development` app in the Swift build cache. It packages the manager and backend only. Use fixtures for automated work, since the interactive developer manager still has the normal wallpaper workflow. Do not launch a build, mounted image or rollback as the login service owner. Manage services, remove or replace wallpapers referenced by rules, and complete uninstall from `/Applications/Phonto.app`. Before a downgrade, drain the queue, since older managers cannot read 60 fps or Extreme jobs.

Before launch, while the test copy runs, and again after installation or cleanup, inspect the current user's exact Phonto parent and automation records in `sfltool dumpbtm`. Resolve relative helper and plist paths against the parent URL. Compare the enabled/allowed disposition and the resolved path with the intended state. Check `launchctl print gui/$(id -u)/local.frank.phonto.manager.automation` and the installation-bound session separately. A redirected registration during testing is a failure even if reopening the installation restores it. Preserve disabled or absent registrations. Never reset the shared database.

The installed SMAppService deployment is the first live gate. Verify the exact installed identity and actual helper startup; registration alone is insufficient. Use current authorization for installation, permission requests, wallpaper changes and diagnostic registrations.

Record each scenario separately in `dist/validation-summary.json`:

1. Overview, preset and inline location controls; no permission/request on opening. Location toggles and Locate/retry commit immediately without an editor or Save button. Only explicit manual coordinates use Save/Cancel; saving selects fixed mode and cancellation preserves saved bytes. Check revision conflicts, raw-input retention, failed setup, granted permission without a sample, and fresh saved samples against older failed checkpoints across reopen. Check both languages, narrow/wide windows and active requests across resize/navigation. For Solar daylight, check the compact colored timeline, selected-time updates, 15-minute native snapping, hourly/half-hour/dot ticks and exact sunrise/noon/sunset markers. Test resizing during editing, keyboard, VoiceOver and Save/Cancel. The editor has no animated sky/landscape preview. Synthetic layout tests cannot establish physical drag smoothness.
2. Linked-wallpaper deletion across active/inactive presets, mixed replacements/removals, empty current presets, Cancel, stale revisions, unavailable replacements, partial removal/refresh failures and retry. Hold deletion across timed/appearance events and verify catch-up without forced GPS; cancellation/quit must drain both leases.
3. Initial alignment at/before boundaries, previous-day continuation, solar altitude crossings, DST, polar-day absence, ties and appearance fallback. Missing location/targets must have explicit outcomes.
4. Busy reads, A→B→C supersession, duplicate notifications/restart, pending-write uncertainty and committed selection followed by refresh failure. No blind replay or replacement of a later manual choice.
5. One production helper; Cmd+Q preserves enabled operation; disable drains writers, unregisters and verifies process exit/lease release. Test PID reuse, delayed exit and uncertain inspection in fixtures.
6. Helper-owned permission setup, cancellation cleanup and service restoration. The handoff completion permits one eligible nonprompting refresh without copying coordinates or creating alignment. The manager then commits the explicit opt-in/fresh sample under its captured revision; only relevant explicit mode/position changes may request alignment. Repeated completion, manual/off/no-solar cases must not request again. Verify cancellation before/after acquisition, safe drainage, newer stop/configuration intent and a save conflict after successful authorization.
7. Legacy readers, unknown formats, downgrade retirement/restoration and uninstall refusal while active. Preserve original configuration and unrelated catalog/selection data.
8. Actual timed/appearance/solar events, sleep over missed events, login/restart, time-zone travel, manual override and real lock-screen playback. Mark anything not observed as unverified.

### Solar timeline color acceptance

Keep sky-reference checks separate from solar-event timing and real-weather claims. Verify the pinned source and derived lookup hashes, offline regeneration, malformed-resource rejection, held-out angular samples, and interpolation across the full −18°…90° source domain. Check the documented residual fade from −18° to −24° separately; it is not additional physical reference data.

Use the focused `SolarSkyReference`, `SolarSkyToneMapping` and timeline interaction/layout tests. Verify that the track takes its colors from the shared reference horizon sample and bounded display mapping. Check daylight and twilight colors, marker placement, selected-time updates, keyboard/VoiceOver operation and compact layout in both languages and appearances. Retain read-only opening, draft-only scrubbing and Save/Cancel behavior. No landscape renderer, image cache, decorative scene or preview-animation diagnostic is part of this editor.

Inspect the actual native timeline when assessing displayed colors. Offscreen `ImageRenderer` or mounted-view bitmap tests support their own stated contracts; they do not alone certify native display encoding. Any quantitative capture must preserve its declared profile, convert to explicit sRGB and use calibrated controls. The historical landscape probe and its native capture procedures are retired with that feature. Timeline colors describe modeled clear-sky daylight, not a calibrated observation of the current weather.

When testing alongside enabled automation, preserve saved-rule bytes and service registration; allow legitimate runtime/history updates. Synthetic fixtures must not instantiate live stores or change global appearance preferences. Production replacement still follows the normal drain/idle gate and its current authorization. Candidate-specific validation remains pending until its recorded checks complete; archived landscape results are not acceptance evidence for the compact editor.

### Automation memory diagnostics

Measure the same helper PID over time and distinguish resident memory from physical footprint. Compare no-content leak counts and object lifetimes; reachable unused objects can grow despite a clean leaks result. See [Apple's memory guidance](https://developer.apple.com/documentation/xcode/making-changes-to-reduce-memory-use).

The opt-in diagnostic uses a temporary store, injected time/location/appearance and a counter-only backend. It advances 600 solar days and 2,400 mixed rounds, checks bounded histories/coordinator release, and reports post-warmup memory:

```sh
/bin/bash <<'SH'
source script/lib/common.sh
PHONTO_AUTOMATION_STRESS=1 xcrun swift test --package-path macos/PhontoApp \
  --scratch-path target/swift-tests --disable-automatic-resolution \
  "${PHONTO_SWIFT_LINK[@]}" --filter automationCoordinatorResourceStress
SH
```

`PHONTO_AUTOMATION_STRESS_HOLD_SECONDS=60` optionally holds that test for `leaks --noContent --groupByType PID`. Inspect the reported synthetic PID; production inspection needs its own scope. Do not save allocation contents/memory graphs without a specific need and authorization. Normal checks skip this expensive diagnostic but include driver lifetime regressions. Preserve candidate-specific measurements, not a universal leak-free claim.

### Bounded startup recovery

Production and the isolated probe share identity-bound startup recovery: a bounded wait, one exact-label no-kill start, and at most one guarded rebind. Test healthy, stale, exhausted, approval, cancellation and changed-installation paths. A client command's success does not prove helper readiness. Unknown process/approval state blocks recovery; do not substitute private BTM parsing, global launchd resets, or a different deployment method. Every unregister still follows the writer-drain barrier.

### Location acceptance diagnostics

A foreground fix, a usable cached fix and a new background fix after the producing manager exits are different evidence. Record authorization, fix age/accuracy, exact identities, producer exits and cleanup without coordinates or place names.

The manager's developer-only interface is:

| Flag | Operation |
| --- | --- |
| `--location-probe-request` | Through LaunchServices, authorize the exact nested helper, wait for its exit, register the isolated probe, verify startup, then exit the manager |
| `--location-probe-report` | Read a bounded coordinate-free report without requesting location or accessing wallpapers |
| `--location-probe-cleanup` | Unregister and remove only owned known evidence; unknown state remains a blocker |

The separate non-KeepAlive probe consumes an installation/producer-bound single-use ticket, waits for both foreground producers to exit, and requests location without prompting. It has bounded wall/monotonic deadlines and never creates production runtime or a wallpaper backend. Retained probe state, including failed approval, must be explicitly cleaned before build/install/uninstall. Test normal hourly acquisition, event coalescing, request timeout, freshness/cache/fallback expiry and time-zone rejection against the policy in [Protocol](PROTOCOL-AND-PERSISTENCE.md#automation-persistence).

## 6. Wallpaper inspection, recovery, and troubleshooting

### Protected copies and missing resources

Use **Recovery Copies…** for the entire library or one wallpaper's More Actions menu. Review how many existing imports need protection, how many missing resources can be restored, and the logical bytes before confirming. Existing imports are never copied merely by opening the app. An enabled automatic-switching event is separately authorized to restore only its current target before activation; unavailable or uncertain recovery pauses across restart until explicit resume.

The internal backend supports `maintain-lockscreen-resources [ID ...] --dry-run --json`, followed by the exact same scope with `--plan-token TOKEN --json`. A partial result reports earlier committed items and requires a fresh preview for the remainder. Present changed files, unknown master records and shared references are blockers. Do not overwrite the whole system catalog, force ownership, or clear journals to bypass them. Restoring externally verified files from a system backup and creating protected masters are distinct operations; the backend's normal ownership-confirmation flow applies after an authorized external file restore.

Protected copies live under Phonto's `managed-media`, independent of the system's aerial deployment directory. They are application data, not transaction backups or a cleanup cache. Deletion/uninstall remove verified copies and retain evidence for retry after interrupted cleanup. A legacy app below 0.16.0 cannot safely manage this format, so installation/rollback rejects that downgrade while the format directory exists. Keep the recorded old app and source for recovery, but do not bypass the compatibility gate.

Validate protection, missing video/thumbnail restoration, source independence, immutable master verification, no-clobber races, interrupted operations, deletion, replace, cleanup and uninstall with temporary synthetic fixtures. Automation checks must also cover repair-before-activate, bounded retries, stop/config/manual-barrier changes during a write, persistent pauses, explicit resume and unchanged-selection player refresh. Never induce disk pressure or delete the real wallpaper library to simulate CacheDelete.

Start with the GUI's Details, Confirm Ownership, Storage & Cleanup and recovery inspection. For a scoped internal-backend investigation, inspect its current help first:

```sh
PHONTO_HELPER="/Applications/Phonto.app/Contents/Helpers/phonto"
"$PHONTO_HELPER" --help
"$PHONTO_HELPER" list-lockscreen-wallpapers --json
"$PHONTO_HELPER" probe-lockscreen-video "/absolute/path/video.mp4" --json
"$PHONTO_HELPER" install-live-lockscreen "/absolute/path/video.mp4" --start 1 --end 4 --speed 0.5 --if-exists skip --dry-run --json
"$PHONTO_HELPER" diagnose-lockscreen-video "/absolute/path/video.mp4"
"$PHONTO_HELPER" check-lockscreen-video "/absolute/path/video.mp4" --start 1 --end 4
```

Dry-run inspects only. `diagnose` decodes read-only; `check` performs and removes a temporary transcode/thumbnail without touching the library. Optional `--tidy-frames` and `--interpolate-fps 240` must use the same parameters under investigation. Interpolation is expensive; estimate with an authorized short synthetic segment.

Transaction backups are under `~/Library/Application Support/Phonto/backups`. Only the inspected latest transaction may be restored:

```sh
"$PHONTO_HELPER" restore-lockscreen-backup "txn-actual-id" --dry-run --json
"$PHONTO_HELPER" restore-lockscreen-backup "txn-actual-id" --json
"$PHONTO_HELPER" cleanup-lockscreen-backups --dry-run --json
```

The second command writes and requires current authorization. Cleanup uses the returned `--plan-token TOKEN`; re-preview after any change. Ownership adoption similarly previews `adopt-lockscreen-ownership ID --dry-run --json`, then uses its returned token. Neither operation overrides selection, uncertainty, or ownership conflicts. Never copy snapshots over the live catalog, remove journals by hand, or infer ownership from UUID-shaped names.

### Processing regression and comparison boundaries

Use synthetic fixtures for automated playback/media tests. `vfr-tail-6s.mp4`, regenerated by `tests/fixtures/media/generate-vfr-tail.swift`, has 96 frames at 24 Hz and a 49/24-second final sample. Check both total duration and retained PTS under trimming, speed changes and interpolation. Verify subtle luma/chroma changes are preserved, padding is ignored, source replacement between passes is rejected, and static/fast-motion/cut behavior uses the shared preparation plan. Removing the GUI Tidy control must also clear hidden processing state when interpolation is turned off; legacy wire/identity fields remain supported.

For explicitly authorized private quality comparisons, keep outputs and path inventories outside source archives. Match source frames and time ranges, report complete wall time as well as stage diagnostics, and distinguish cold processor initialization from warm runs. `complete.total_ms` describes one encode attempt; `tidy.preparation_ms` covers analysis preparation. Include a fallback attempt when present. Sharpness and SSIM support visual inspection and do not prove losslessness. Research context: [Flowframes deduplication guidance](https://github.com/n00mkrad/flowframes/blob/main/README.md), [RIFE timing discussion](https://github.com/hzwer/ECCV2022-RIFE/issues/207), and [FFmpeg mpdecimate](https://ffmpeg.org/ffmpeg-filters.html#mpdecimate). These support treating deduplication as content-dependent, not a universal quality improvement.

### Enhanced output acceptance

Use `check-lockscreen-video` in the bundled internal backend with synthetic inputs, `--quality high` or `--quality ultra` and optionally `--super-resolution quality-2x` and `--interpolate-fps 120`. Check the output plan against the encoded MOV sample count, display transform, timing and actual temporal layers. Exercise super resolution alone, interpolation alone, both orders of UI toggling, a no-synthesis plan, half-speed clips, and per-job settings across file switches. Check the output estimate and card annotation in both languages. Default clip IDs must remain byte-compatible. Mutable sources must fail at confirmation or before any skip or write. Check disabled options on unsupported dimensions and verify the Apple model status before starting a session. No automatic tests download a model.

For the large-frame path, compare overlapping positions and four-way crossings with a known synthetic pattern across frames. Verify the three supported upscale routes to UHD, including 1440p tiling. Confirm native UHD and larger sources cannot be upscaled. Record peak footprint independently of RSS and compressed queue bytes. Check non-square pixel aspect and a verified 90-degree display matrix. Temporal flags or file compatibility alone cannot confirm visual playback. Use isolated fixtures for recovery before publication, stale maintenance plans, partial generation removal, empty cleanup entries and repeated uninstall identity checks. Verify a live private staging lease blocks cleanup and installation, then release it and confirm reviewed cleanup can reclaim an interrupted encode. Check rollback publication cannot overwrite a reappearing file. Test candidate eligibility at the master switch and preset action. Check invalid version/operation pairs in both journal folders and protected media appearing between preparation and replacement.

### Comparison, queue and image acceptance

Use a synthetic fixture and a temporary source copy. Obtain the token through the isolated source inspection path. A plain comparison runs the same renderer, with no catalog access. Reject nonexistent, mismatched, zero and overlong requests. Verify exclusive handoff, replacement protection, actual presentation order, an immediate play after swapping both players, cleanup on dismissal and a cancellation concurrent with completion. The optional mounted test uses `PHONTO_COMPARISON_HELPER` for a verified helper and `PHONTO_SYNTHETIC_TOKEN` for the repository motion fixture. A source-only check must never list the personal wallpaper catalog.

Exercise interrupted jobs and manual resume with a temporary defaults suite, including moving waiting tasks around a running item, a changed source, a late cancellation, retry after failure, and pausing through refresh. Cover mixed preset support, safe replacement ordering, newer rules during undo and unknown deletion outcomes. Evaluate actual comparison playback separately from screenshots. Layer-backed video can be absent from offscreen captures.

For image quality, check preserved original slots, a localized on/off flash versus a translating object, smooth and detailed overlap bands, HDR declarations and the same temporal-layer and bitrate evidence used for ordinary output. Check high-raster peak footprint under identical recipes and preserve the same motion phases.

### Local performance and integrity checks

For 720p, 1080p and 1440p at 24, 30, 60, 120 and 240 fps on the local Apple HEVC hardware, check the private layer trial separately from actual output. Confirm the fallback only changes session order on the eligible path. Run the previous and current builds sequentially on the same fixtures. Compare decoded frames at source timestamps, full-stream similarity, emitted layers, frame counts, durations, pixel aspect, transform and color tags. Keep high detail, VFR, HDR, protected holds and mixed enhancement combinations in the matrix. Confirm dense alternating lines retain offline-first order and low-detail fixtures still exercise the trial. Compare several runs when optical flow varies. Record actual timings independently of the test harness build and avoid competing test suites during measurements. Do not infer pixel identity from a rounded metric.

Run the integrity and recovery fixtures for publication, displacement, later replacements, interrupted rollback, ambiguous keys, same-byte substitutions and sparse repair. Verify installer refusal with v11 and v12 evidence, including cleanup receipts without a journal. Keep real wallpaper data outside the test scope. Test the two analysis commands with their opt-in cancellation pipe and verify launched mutations continue draining. Confirm a retry cannot change the confirmed source or wake another paused job. Exercise the 860 × 580 combined-failure layout in both languages.

### Ownership, selection, and uncertain evidence

| State | Correct response |
| --- | --- |
| `ownership_changed`, `unsafe_entry` | Inspect Confirm Ownership; adoption requires the reviewed token and exact current identities |
| Saved selection / selection contexts | Change the selection in System Settings before deletion; adoption does not clear it |
| Unknown selection, missing provenance, shared references, unreadable catalog | Preserve data and diagnose the specific failure |
| `busy`, `catalog_changed`, `recovery_required` | Wait for owned work, reload changed state, or inspect recovery respectively |

### Orphans and killed-import staging

Use Storage & Cleanup to inspect orphaned resources and interrupted staging. Exact ownership/snapshot and killed-staging predicates are in [Protocol](PROTOCOL-AND-PERSISTENCE.md); an unfinished journal or recognizable filename is not authority to delete. Partial cleanup is retryable through a new preview and must not turn a committed import into a failed import.

Complete uninstall belongs to the GUI and its temporary helper, not a direct internal cleanup command. Fixtures use temporary installations/state, never HOME overrides or the real library. Recovery before commit differs from continuation after commit. Other providers, original videos, source, other users and shared macOS databases remain outside scope.

| Symptom | First checks |
| --- | --- |
| Empty/stale library | List/read failure and actual catalog; do not fabricate selection writes to refresh UI |
| Preview works, import fails | Localized Details, scoped `check`/`diagnose`, source/output comparison |
| Selected item not displayed | Desktop versus Screen Saver/Idle scopes and linked system settings |
| Selected item becomes a question mark after a macOS update | Catalog compatibility and the system's bundled catalog version; a saved selection does not prove that Apple accepted the user catalog |
| Preview memory or refresh loop | Main-thread sample, Observation/KVO setter feedback, mounted native-player regression |
| Missing native controls | Actual pointer/hover interaction; a cached screenshot is insufficient |
| Uncertain recovery/deletion | Exact transaction, identities, selection and references; retain evidence |

### Catalog compatibility acceptance

Inspect the library's compatibility warning and its version/reason details before importing or activating. **Repair Compatibility** previews the supported root version 1-to-2 or 2-to-3 change. Confirmation uses the inspected token. The internal equivalent is `upgrade-lockscreen-catalog --dry-run --json`, followed by `upgrade-lockscreen-catalog --plan-token TOKEN --json`. The latter writes and requires authorization. Do not replace the entire user catalog, merge newly bundled Apple entries, change source preferences, or force a future version to make a test pass. Opening, refreshing and previews remain read-only.

Use synthetic mixed-provider fixtures for the exact [version matrix](PROTOCOL-AND-PERSISTENCE.md#catalog-compatibility-and-upgrade), duplicate JSON keys, zero-write previews/unchanged results, token conflicts, interruption, snapshot tampering and recovery. Both migrations must preserve every byte outside the root token. Test v9/v10 generation mismatches, cleanup/uninstall inspection, retained v10 refusal by older destinations and unknown journal refusal. Import skip and activation unchanged must exercise the same compatibility gates. Verify distinct commit, reload and subsequent-list outcomes in both languages. No automated test reads the real wallpaper directory or plays private media.

For an authorized local update, recheck the macOS build, catalog and source evidence. Investigate changes before reusing an earlier repair assessment. Capture the current catalog, selection, resource identities and user setting values outside source archives. If automatic switching is enabled, disable it through its existing GUI. Wait for writers and helper unregistration, then quit normally and install with `script/install.sh`. Keep automation off while reviewing/executing migration and checking the retained recovery backup. Verify that only the root catalog version changed, original assets and other categories remain, selection is preserved, and System Settings adopts the Phonto catalog. Have the user observe repeated lock-screen playback and the desktop still frame after unlocking. Never automate locking. A reload request or successful list is not playback acceptance. If adoption still fails, retain diagnostics and use the guarded restore flow while its snapshot is still current. Do not improvise unrelated system changes.

Restore the previous automatic-switching enablement only after that verification. Compare presets, rules, active preset, location and location mode semantically; ordinary disable/enable changes revisions, alignment intent and runtime records. Re-enabling follows existing current-rule alignment; if the maintenance interval crossed a scheduled boundary, record the expected rule-driven change separately from the catalog migration. This repair does not require new sleep/wake or restart acceptance when those paths are unchanged; report them as not rerun. Actual observations and artifact identities belong in `dist/validation-summary.json`.

Intentional migration-backup retention is not a cleanup failure. Keep it through live acceptance; subsequent ordinary operations may make it no longer the latest restorable transaction. Explicit cleanup is separately previewed and must never be used merely to bypass an incompatible app downgrade.

Keep the previous app, manifest and matching source as rollback material. Before a new migration, normal app rollback remains available under the existing guards. Once v10 evidence exists, 0.19.4 cannot process it and the installer refuses that downgrade. Use the new app for guarded recovery; restoring catalog version 2 does not restore macOS 27.3 compatibility. Retained older migration backups remain evidence, not automatically the latest restorable transaction.

## 7. Source archives and offline handoff

`./script/archive_source.sh [--output DIRECTORY]` creates a local snapshot directory with a source tarball, embedded and detached `SOURCE_MANIFEST.json`, `CHECKSUMS.json` and `PENDING_CHANGES.txt`. The [source inventory](../script/support/Source.swift) covers both READMEs, source, scripts, `docs/`, licenses, synthetic fixtures and vendored dependencies. It omits Git history, build caches and runtime logs. Review untracked files in every included directory for private content before archiving. Check the file list when adding a new top-level file. A Git checkout and the snapshot can contain different files.

Verify checksums and manifests, reject unsafe paths or host metadata, then extract into a new empty directory. Run these steps from the verified snapshot directory containing the detached manifest and tarball. Use the recorded version and the same idle checks as a fresh build.

```sh
PHONTO_RESTORE_DIR="$(mktemp -d)"
PHONTO_RESTORE_VERSION="$(plutil -extract app_version raw SOURCE_MANIFEST.json)"
tar -xzf "Phonto-$PHONTO_RESTORE_VERSION-source.tar.gz" -C "$PHONTO_RESTORE_DIR"
cd "$PHONTO_RESTORE_DIR/Phonto-$PHONTO_RESTORE_VERSION"
./script/check.sh --tests-only
./script/build_and_run.sh --release --build-only
```

No original checkout caches or `.git` may be required. Rust/Xcode themselves are not bundled. Archiving does not commit, push or authorize publication. Preserve immutable source corresponding to retained installed/rollback/evidence artifacts; intermediate snapshots need an explicit retention decision, not permanent accumulation.

## 8. Upstream updates and maintainability

Upstream originals and GPL notices remain in `docs/upstream`. Review upstream differences separately, then selectively adopt reviewed changes; never merge private/original history into the independent public repository. Publishing, remotes, dependency changes and toolchain upgrades require their own authorization.

Use the READMEs for the overview and distribution status, [Building](BUILDING.md) for the first build, [Usage](USAGE.md) for user workflows, Architecture for code ownership, Protocol for data contracts, this guide for operations and acceptance, [Releasing](RELEASING.md) for publication policy and Changelog for version milestones. Retain unique decisions in the relevant guide and preserve earlier text in the corresponding immutable source archive. Keep temporary diagnostics and candidate-specific results out of permanent prose.

## 9. Version-update closeout

1. Inspect Info.plist, both READMEs and changelog; update wire/storage fixtures and owning docs for changed contracts. Keep build identity in Info/manifests and measured results in local validation records.
2. Verify the candidate, detached manifest, installed receipt and exact archived source. Later source-only maintenance is recorded separately, never relabeled as the installed build.
3. Inventory all `dist` and `target` children, app copies and source archives. Preview `./script/cleanup.sh`; every item is `REMOVE`, `KEEP`, or `REVIEW`. Zero automatic removals does not mean review is complete.
4. Inspect every `REVIEW` tree, including manual rollbacks, source snapshots and diagnostics. Retain only for a concrete recovery/reproduction purpose; compare versions, manifests, receipts and unique contents. Never infer deletability from a timestamp/name. Changed trees invalidate earlier review; a review fingerprint does not replace package signatures or archive checksums.
5. Record reviewed retention in ignored `dist/retention-review.json` with `format_version: 1` and a `retained` map from each reported artifact path below `dist/` or `target/` to its current `fingerprint` and a nonempty `reason`. Populate entries only after inspection, not by blindly accepting the preview. The tool reports new/changed trees again and includes unresolved items in `cleanup-report.json`.
6. Apply recognized removals with `./script/cleanup.sh --apply` only after app/build/test processes finish normally. Separately reviewed inert copies may be moved to native Trash without interrupting the installed helper after verifying no process or receipt depends on those exact paths. Record that operation and do not empty Trash implicitly.
7. Verify remaining files, receipt/rollback integrity, source changes and app-search duplicates. Report logical/project sizes separately from reclaimed disk space; moving to Trash remains recoverable and does not free its disk allocation.

Required retention: current candidate/manifest, current and previous public releases, latest installation receipt and its verified rollback, any hash-bound retired automation settings, and the latest ten logs. Extra baseline/diagnostic archives need a recorded purpose. Preserve original videos, live wallpaper data, transaction backups, vendor, Git/history backups and uncommitted work. Project cleanup is not application uninstall.

Default generated caches (`target/<host-triple>`, swift-gui, swift-tests, maintenance-tools, icon-module-cache and localization-check-cache) share a 2 GiB logical budget; maintenance tools are protected. Above budget, only allow-listed caches may be evicted. Staging `dist/phonto`, obsolete test caches and Finder metadata are rebuildable outputs. Unknown source/history must remain visible for review, never silently counted as cleaned.

## Explicit quality comparisons

Compare the same clip and frame times at 3840 × 2160 and 240 fps under all four quality settings. Check the requested and accepted session targets separately from measured output rates. Compare source-aligned frames, decode performance and user-observed lock-screen playback separately. Check that Extreme becomes unavailable after moving away from UHD or 240 fps.

Use `tests/fixtures/media/generate-detail.swift` only for authorized quality work; keep large generated outputs in temporary storage or dist/qa. The ignored `video_toolbox_transcode_matches_verifier` accepts PHONTO_TEST_VIDEO, PHONTO_TEST_START/END/SPEED, PHONTO_TEST_TIDY, PHONTO_TEST_INTERPOLATE_FPS, PHONTO_TEST_SUPER_RESOLUTION, PHONTO_TEST_QUALITY, PHONTO_TEST_BITRATE_BPS, PHONTO_TEST_CONSTANT_QUALITY, PHONTO_TEST_LOOKAHEAD, PHONTO_TEST_PIXEL_FORMAT (`rgba-half`, `nv12`, `p010`), PHONTO_TEST_PLAN_JSON and PHONTO_KEEP_TEST_OUTPUT. Format overrides must match the route being tested; the production frame processor still receives RGBA half-float references. Run `cargo test --release --frozen --offline video_toolbox_transcode_matches_verifier -- --ignored --nocapture --test-threads=1`; these variables do not change production defaults.

`script/measure-sharpness.swift VIDEO 0 0.5 2 3.5 [--frames-dir DIR]` reports requested/actual times, dimensions and luma Laplacian variance. Compare identical inputs/ranges/modes; equal normalized times may represent different source frames. These scores support visual review, not a losslessness claim.


### Precision and encoder-quality evidence

`generate-source-quality.py` and `generate-color-range.py` reproduce the small committed synthetic fixtures using an already installed ffmpeg; normal tests do not require it. Cover 10-bit low-bit luma/chroma changes, declared SDR/PQ tags and static metadata, video/full-range endpoint meaning, and exact ordinary VFR selection ends. The Main10 output ceiling does not preserve precision beyond ten bits and does not establish dynamic-HDR playback fidelity.

Query actual encoder properties and inspect encoded samples before adopting a quality option. The public LookAhead property uses its exported constant value, not the symbol name as a string. A property accepted/read back by a session may be ineffective or incompatible with the required temporal layers. Compare VCL payloads, timing, real source-aligned frames, visual details and complete output verification; larger files alone are not a quality gain. Current local evidence does not justify a new native-reference conversion cache, constant-quality default, or lookahead preset. Keep quality comparisons separate from speed claims and record cold/warm initialization.

Primary references: [Apple color preservation](https://developer.apple.com/documentation/avfoundation/tagging-media-with-video-color-information), [AverageBitRate](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_averagebitrate), [ConstantQualityFactor](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_constantqualityfactor), and [HandBrake's encoder configuration](https://github.com/HandBrake/HandBrake/blob/7c8cea45a2b78c0b589d92a8c914f6016519a2f3/libhb/platform/macosx/encvt.c#L1589).

## Ordering acceptance

`reorder-lockscreen-wallpapers ID... --dry-run --json` checks a complete order. Fixtures cover interleaved provider slots, unknown metadata, unchanged/dry-run paths, interruption and tampering. A real save needs authorization and separate System Settings observation. App rollback does not restore ordering; older cores may not read its journal version.

## Loop-analysis acceptance

`analyze-lockscreen-loop VIDEO --start S --end E --speed R --min-seconds 2 --max-seconds 180 --json` reads only. Cover periodic/nonperiodic/static/duplicate/VFR inputs, boundaries, rankings and plain/normalized/60/120/240 output seams with the committed loop fixture. Check wrapped interpolation tails and compare seams to neighboring steps; high-rate model jitter can distort velocity-based scores. A leading blank movie is not a true nonzero-track-start test.

GUI acceptance covers preserved speed, candidate invalidation after output edits, old callbacks after cancel/reopen/switch, natural quit drainage and real mounted-player stability. The user must observe the final loops on the actual lock screen.

### Library layout and edge-scroll acceptance

Run `locationWarningKeepsSidebarAndLibraryVisibleAfterReorderCancellation` in each supported language. The test mounts the split view with the actual native grid or compact list at 1280 × 850 and 860 × 580. It checks each sidebar row and the library viewport before a cached-location warning appears, while it is visible, during reordering and after cancellation. Accessibility can still report offscreen rows. Verify the row positions and click targets in the installed window as well. Keep the warning free to wrap at the available width. Forcing its full vertical size during the split view's zero-width measurement can push both panes above the toolbar.

Run native layout, item reuse, private-pasteboard and full-window integration tests before manual interaction. Check both grid and compact list, every column, equivalent neighboring card halves, gaps, row wrapping and incomplete final rows. A current-slot drop must not suggest a changed position. Tests mount the actual SwiftUI split pane and native collection to catch sidebar-inset errors; a drag or hover must make no backend calls. Native insertion-indicator tests obtain the registered supplementary view from the production data source and rasterize real list/grid gap attributes; visible pixels must span the intended horizontal or vertical line, not merely have the right view frame.

Edge-policy tests cover the unchanged upper curve, the bottom's normal 120-point band and final 12-point plateau, and short-view adaptations without overlap. A mounted native low-speed test applies sixty sub-point steps to the actual clip view, checking accumulated distance and immediate stopping rather than assuming AppKit preserves fractional progress. Manually check that the expanded bottom band offers useful slow control and that small pointer movements within the final plateau do not change speed.

`NativeWallpaperPerformanceTests` exercises 50/200/500-item collections with large programmatic offset reversals. It checks exact stable document geometry, unchanged-update identity and bounded visible/reused items. Optional JSON reports synchronous scroll/layout timings, not displayed FPS. `LibraryThumbnailTests` and `NativeWallpaperItemTests` use generated images for off-main decoding, generation, cancellation and reuse assertions. Tests do not read private media or synthesize trackpad momentum events.

```sh
/bin/bash -c 'source script/lib/common.sh; PHONTO_NATIVE_DIAGNOSTICS_DIRECTORY="$PWD/target/native-gallery-diagnostics" xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}" --filter "NativeWallpaper|LibraryPresentation|LibraryOrder|NativeReorder|LibraryThumbnail"'
```

For manual acceptance, rapidly scroll and reverse in both layouts, then drag the last item to the first in one uninterrupted drag and repeat in reverse. Hold at the content edges and above the library header/titlebar; move into the center, sidebar and outside the window; release and cancel with Escape. In the library column, a pointer up to 48 points beyond the window top/bottom continues scrolling; 49 points beyond and any horizontal departure stop. Neither header nor window overflow accepts a drop. Check outside release preserves the draft and reentry accepts the newly indicated target. Placement must match the native insertion indicator after scrolling, even after the source cell has been recycled. Start another drag immediately, switch layouts, and verify the draft and visible anchor are retained. Cancel the draft to avoid saving a real order. Physical mouse/trackpad acceptance remains a user-observed gate.

### macOS drag registration and acceptance

The exported `local.frank.phonto.library-reorder` public.data subtype must match the native pasteboard type. Restart after declaration changes. If a same-version reinstall requires registration refresh, target only the verified app with `/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Phonto.app`; never reset all LaunchServices. A private-pasteboard roundtrip is not physical mouse-drag or saved system-order acceptance.

## Stabilization regression entry points

Rust fixtures are separated by recovery, media, cadence and processing responsibility; use test-name filters. `generate-diagnostics.sh` requires already installed ffmpeg only for explicit fixture regeneration. Committed audio-tail/fragmented files retain their provenance in the test-resource README. Check toolbar/search/processing annotations and hit targets at minimum, wider and maximized windows; repeated loop choices must preserve the list without title suffixes.

## Language validation

Use the first preferred language at launch: Simplified Chinese selects zh-Hans, otherwise en-US. Bootstrap native framework and app localization before use; keep regional preferences unchanged. Repository prose/help/diagnostics are English except the Chinese README and preserved source/fixture material.

Test fresh processes for zh-Hans/zh-CN/zh-SG, en-US/en-GB, Japanese followed by Chinese, Traditional Chinese followed by Simplified, and absent/unknown preferences. Verify packaged strings, native menus/panels/AVKit, placeholders/plurals, errors and fallback without persisting language choices. `script/check_localization.swift` checks both string tables, references, backend keys and local doc links; bundle localization probes run before UI or library access.

Use `PHONTO_TEST_LANGUAGE=en-US` or `zh-Hans` with focused layout tests in separate processes. `PHONTO_UI_SNAPSHOT_DIRECTORY` saves synthetic captures. Cached captures can omit native/layer-backed controls; real screenshots/accessibility and interaction are required for actual app acceptance. Translations must fit supported windows without smaller fonts or hidden actions.

## Performance regression boundaries

Keep optimization evidence separate from functional acceptance. The synthetic catalog reference comparison is an ignored Rust test; compare both algorithms on the same catalog, and report its scope rather than calling it full-library latency. Sparse loop schedules must match full schedules at every selected output slot, including near-target cadence, VFR, speed, guards and original-frame snaps. Source scan counters must remain one per production import/check/loop operation, without weakening identity checks. The inspected source owns one metadata record; decoded readers use that record rather than separately storing dimensions or frame rate. The real encoder integration verifies successful temporal layers, but hardware may succeed on its first pass in either mode; a successful fixture must not be described as deterministic proof that the fallback ran.

For streaming encoding, record queue peaks separately from whole-process footprint; the queue includes its consumer-held sample but excludes framework buffers and lightweight timing ledgers. A single oversized sample may exceed the byte limit only while otherwise empty. Verify native writer failure, producer backpressure, early-return drainage, timing/count parity and on-disk temporal layers. Writer work overlaps encoding; compare total wall time and final writer wait, not the sum of overlapping stage timers. Run quality-matched timing trials without competing builds or tests, and preserve the benchmark's actual scope.
