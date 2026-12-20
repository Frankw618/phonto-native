# Changelog

Phonto Native currently distributes [source code only](BUILDING.md). The independent Git history starts at 0.10.2. Earlier entries record local development. Version numbers and build numbers identify milestones even when there is no corresponding Git tag or GitHub Release.

Validation results apply to the specific local build and environment tested. Build identities and measurements stay in local validation records, including `dist/validation-summary.json`. See [Architecture](ARCHITECTURE.md), [Protocol and Persistence](PROTOCOL-AND-PERSISTENCE.md), and [Development and Operations](DEVELOPMENT.md) for current behavior and checks.

## 0.23.3 — Editing and build safeguards (source only, build 73, 2026-12-19)

- Document local builds, installation and rollback. Use the source checkout for missing app resources.
- Prevent a model-status refresh from interrupting native trimming or the output comparison sheet.
- Show processing details for identically named presets restored across versions.
- Reject concurrent app builds in one checkout before either candidate can overwrite the other. Release the build lock when the app is ready to launch, even if logging or debugging continues.

## 0.23.2 — Personal installation signing (local candidate, build 72, 2026-12-19)

- Use ad hoc signing on a fresh checkout by default. Personal builds can pin one Apple Development identity across the manager, automation helper, uninstaller and backend. Check the selected certificate at installation and retain the existing bounded startup recovery.
- Test consecutive signed upgrades locally with a disposable agent, using build 71 (0.23.1) as the intermediate version. Keep personal signatures out of distribution packages.

## 0.23.0 — 4K output and import reliability (local candidate, 2026-12-19)

- End active name editing before queue confirmation. Preserve incomplete input and prevent duplicate submission.
- Add 60 fps interpolation. Limit super resolution to 4K and retain native 4K and larger dimensions. Offer fixed 30, 60 and 120 Mbps average targets plus 160 Mbps for 4K at 240 fps. Update storage estimates, comparisons and presets while preserving existing wallpaper identities.
- Isolate developer launches from the installed login item. Only the installed manager can access the background registrations.

## 0.22.1 — Library sidebar (local candidate, 2026-12-13)

- Keep the sidebar, filter and first row of wallpapers visible when a location warning appears or returns after cancelling a reorder. The warning wraps within the available space in both grid and compact list views.

## 0.22.0 — Output comparison, recovery and library tools (local candidate, 2026-12-13)

- Render a source-pinned sample with the import pipeline, compare two settings or the original, and scrub verified frame times. Save settings and apply them to compatible batches.
- Prepare a new version from a reselected original, review its output, then optionally replace the previous version with guarded positioning and linked rule transfer.
- Add individual cancellation before commit, queue pause and reordering, encoding time estimates and explicit recovery of unfinished jobs.
- Keep the latest deletion available for guarded undo. Recheck failed linked deletions before restoring rules and protect intervening edits.
- Add favorites, collections, a storage breakdown, switching history and location cache warnings.
- Overlap eligible synthetic encoder checks with interpolation setup, preserve local flash boundaries, smooth tile overlaps and bound high-resolution frame allocations. Verify declared HDR fields before publication. Keep HEVC budgets, model quality and identities unchanged.

## 0.21.0 — Library integrity, import performance and recovery (local candidate, 2026-12-13)

- Bind ordinary media publication and rollback to file identities. Preserve concurrent changes and reject ambiguous catalog rewrites.
- Check linked deletion eligibility before saving rules. Differentiate a live writer from an abandoned transaction. Refresh visible cards after automation finishes.
- Check available space before encoding and committing. Retry temporary writer contention without re-encoding. Restore only missing files and revalidate unchanged evidence.
- Probe HEVC layering for eligible 720p, 1080p and 1440p output, retain the original bitrate and precision, and trim unused buffers under memory pressure. Show average frame rates and total and peak storage estimates.
- Add individual retries and cooperative analysis cancellation. Keep compact layouts usable with multiple failures. Separate successful changes from refresh warnings and keep raw diagnostics private.
- Retain legacy readers and add journal v11 for media changes and v12 for sparse repair. Refuse downgrade while newer recovery evidence is present.

## 0.20.0 — Super resolution and encoding quality (local candidate, 2026-12-13)

- Add Apple video super resolution before optional frame interpolation, including overlapping tiles above native model dimensions. Keep the original defaults and the UUIDs of prior recipes.
- Add independent Standard, High and Ultra encoding budgets and live estimates. Preserve orientation and non-square pixel geometry. Verify the generated sample count and raster before committing.
- Bind GUI jobs to their confirmed source and variant. Encode into private scratch storage outside the library writer lease.
- Recover explicitly from interrupted journal publication and partially removed protected generations. Keep the original reviewed catalog during resource maintenance. Reduce repeated media comparisons during uninstall.
- Enable confirmed cleanup of empty owned directories, apply the same target eligibility to preset actions, and recheck protected media and journal compatibility before app replacement.

## 0.19.5 — macOS 27.3 catalog compatibility (local candidate, 2026-11-04)

- Add an explicit, previewed catalog version 2-to-3 repair for the mismatch observed on macOS 27.3 beta, preserving every other catalog byte, managed resource and system selection.
- Keep the existing 1-to-2 repair and reject unreviewed version combinations, chained migrations and automatic adaptation.
- Share the migration and recovery implementation while keeping journal v9 specific to 1-to-2 and v10 specific to 2-to-3. Reject incompatible app downgrades while newer recovery evidence is retained.
- Show local/system versions and inspection details in the compatibility warning, and show the proposed version change before confirmation. Catalog commit, reload requests and observed playback remain separate outcomes.
- Preserve the existing player, import and automation behavior. Build, installation and actual playback results belong in the local validation record.

## 0.19.4 — Catalog compatibility and explicit recovery (local candidate, 2026-10-26)

- Detect catalog versions that macOS no longer accepts, including the local version 1 versus bundled version 2 mismatch observed after the macOS 27.2 update.
- Add an explicit, previewed version 1-to-2 migration that retains all catalog entries and unknown fields, wallpaper resources, ordering, and system selection. Retain a journal v9 backup for guarded recovery.
- Block imports and automatic activation when catalog compatibility is unavailable, including duplicate-skip and already-selected paths; preserve inspection and maintenance access.
- Show catalog problems separately from resource problems, and describe selection badges as saved system configuration rather than proof of playback.
- Recheck compatibility before automatic resource recovery after an activation failure. Clear a resolved compatibility error after fresh inspection while preserving queue pauses and unrelated errors.
- Preserve existing presets and location settings. Video processing, player behavior, and normal service lifecycle remain unchanged. Candidate validation and actual observations belong in the local validation record.

## 0.19.3 — Immediate location controls (local candidate, 2026-10-22)

- Apply automatic-location toggles and successful Locate/retry results immediately; reserve Save/Cancel for manual coordinates, whose Save selects a fixed location.
- Keep newly acquired positions ahead of older background caches, and prevent historical sampling failures from returning after save or reopen.
- Separate permission/setup recovery from temporary acquisition failure; preserve granted opt-in when no fresh sample is available.
- Keep manual entry available while idle, preserve concurrent settings and late-result cancellation, and leave wallpaper switching and agent-owned runtime records under their existing owners.

## 0.19.2 — Clearer maintenance failures and shared operation boundaries (local candidate, 2026-10-21)

- Report an expired cleanup preview as changed state requiring a fresh review, while preserving all resources.
- Report every post-install cleanup warning and retained path without undoing an already committed installation.
- Keep external-operation admission and completion in the library store, and validate backend commands/results through one common call boundary.
- Check automation compatibility across the app, installer and backend against shared fixture expectations; correct the legacy tidy help to describe preserved source timing.
- Preserve media processing quality, wallpaper contents and existing automation rules.

## 0.19.1 — Smaller source state and focused regression checks (local candidate, 2026-10-21)

- Store inspected video metadata once and read decoder dimensions/rate from it, removing redundant state and preparation copies while retaining source-identity checks.
- Consolidate overlapping migration, thumbnail and encoding tests, remove unnecessary large fixtures/signing, and synchronize concurrency checks with actual work instead of fixed sleeps.
- Preserve encoding quality, compatibility formats, existing wallpapers and automatic-switching behavior.

## 0.19.0 — Bounded encoding memory and less repeated work (local candidate, 2026-10-21)

- Stream encoded samples through a bounded staging-writer queue while retaining exact timing, error handling and final media verification.
- Reuse one pinned source inspection per import/check/loop operation, including interpolation and encoder retry; reject source changes between passes.
- Compute only the loop boundary slots needed for scoring, retaining the encoder's timing and motion guards and the existing candidate ranking.
- Keep unchanged managed thumbnails across refreshes, while detecting same-path replacement and recovery; stop unstarted batch probes after Quit.
- Index shared catalog references once per library read and reuse verified protected-copy evidence within one inspection; retain independent write-boundary checks.
- Move complete startup identity checks off the UI executor, use bounded Solar calculation caches, and avoid duplicate automation-state decoding.
- Reduce progress traffic, back off failed automatic library refreshes, and reuse verified developer support-tool builds. Preserve quality settings, existing wallpaper files and persistence formats.

## 0.18.0 — Source precision and quality-first encoding (local candidate, 2026-10-21)

- Preserve declared 10-bit source precision instead of first reducing it to 8-bit; known 8-bit sources keep their native decode path, and unknown depth is handled conservatively.
- Preserve wide-color input, declared output color information and available static HDR metadata. Main10 is not a promise of lossless or complete HDR reproduction.
- Increase the quality budget to 160 Mbps at 4K with a 40 Mbps floor; actual file size is content-dependent and recovery copies require additional storage.
- Retain extremely close original frames during upsampling with strict timing bounds, without crossing cuts, intentional holds or loop seams.
- Fix a remaining ordinary-transcode VFR tail case: use a bounded next-frame lookahead and the validated source end when decoded frame duration is missing.
- Keep unsupported or ineffective quality experiments out of production. Existing imported videos and identifiers remain unchanged; improvements apply when processing a new output.

## 0.17.0 — Reliable recovery and motion-preserving video processing (local candidate, 2026-10-21)

- Remove the standalone Tidy control. Ordinary imports preserve source frames/timing; interpolation uses conservative internal preparation, while old parameters and imported metadata remain compatible.
- Verify complete decoded pixels before merging repeated images, preserving original motion timing and still-frame holds, including variable-frame-rate tails and trimmed or sped-up clips.
- Keep original frames around abrupt scene changes and large local motion instead of inventing distorted transitions; retain the requested output frame rate and clip duration.
- Reuse the inspected source for frame analysis and remove a redundant compressed-sample scan. Quality checks, temporal-layer verification and recovery protection remain in place.
- Accept current automatic-switching state during complete uninstall and synchronize real missing-resource errors with automatic recovery.
- Recheck playback resources throughout selection; do not report successful activation of a target that disappeared during the transaction.
- Persist repair publication evidence before exposing a restored file, using journal v8 with safe legacy-v6 reading and compatible downgrade guards.
- Coordinate new rule writes, service registration and manual requests with uninstall across processes; block application replacement while uninstall is unfinished.
- Existing imported videos are not silently re-encoded. Duplicate imports remain zero-write; regenerate an older processed variant explicitly from its original after removing that variant through Phonto.

## 0.16.0 — Protected wallpaper copies and resource recovery (local candidate, 2026-10-21)

- Retain independent encoded wallpaper copies outside the system-managed playback directory for new imports.
- Add an explicit Protect & Restore workflow for existing wallpapers and missing playback resources, with storage estimates and conflict checks.
- Preserve wallpaper identifiers, names, order, selection, and automatic-switching references when repairing missing resources; no re-encoding is needed when a protected copy is available.
- Explain missing resources separately from ownership conflicts, and expose the protection state in storage details.
- Recover a missing automatic-switching target before selection when a verified copy is available; persist a visible pause on unavailable or uncertain recovery until explicit resume.
- Include protected copies in deletion/uninstall and storage estimates, and block incompatible downgrades that could leave stale recovery references.
- Keep opening and refreshing the library read-only. Protection and repair require an explicit operation; unrelated or changed files remain protected.

## 0.15.2 — Compact Solar daylight editor (local candidate, 2026-10-19)

- Remove the animated sky and landscape preview from Solar daylight editing.
- Keep a compact colored timeline, the selected time, and exact sunrise, solar noon and sunset markers.
- Retain the offline atmospheric reference for timeline colors, with unchanged solar trigger calculations and saved automation settings.

## 0.15.1 — Clear-sky twilight preview (local candidate, 2026-10-19)

- Replace the hand-colored sky with an offline atmospheric reference that preserves the changing brightness and direction of twilight.
- Show a fixed horizon panorama and let the scene darken through evening without a persistent orange glow or luminous blue scenery.
- Share the reference colors with the daylight timeline, retain smooth interaction and Reduce Motion, and stop rendering changes when interaction ends.
- Preserve solar trigger calculations, saved rules and all wallpaper-management behavior. The preview remains a clear-sky reference, not live weather.

## 0.15.0 — Solar daylight timeline and native gallery (local candidate, 2026-10-18)

- Add a remembered compact list alongside the wallpaper grid, with the same preview, storage and management actions.
- Replace the wallpaper collection and dragging with reusable AppKit cells and exact native layout; retain the SwiftUI shell, forms and existing backend.
- Use one canonical insertion gap and synchronous native drop coordinates. Extend continuous edge scrolling through the library header while excluding the sidebar and positions beyond the permitted scroll corridor.
- Widen bottom-edge speed control to 120 points with a final 12-point constant-speed region, scaling for short viewports while preserving the accepted upper-edge behavior.
- Draw full-width list insertion lines through a native supplementary view and tolerate 48-point vertical window overshoots for scrolling, while accepting drops only inside the library.
- Remove the former SwiftUI geometry, scroll bridge and asynchronous drag compensation. Keep bounded off-main thumbnail decoding and native cell reuse.
- Validate full-window coordinates, stable layout under large offset reversals, reuse, thumbnail lifetime and stale/foreign drops with synthetic tests. Physical drag/trackpad acceptance is recorded separately.
- Keep Current visible but gray while paused; use green only for confirmed running. Share cached asynchronous thumbnails with automation and wallpaper pickers, and remove obsolete drag helpers and per-hover whole-order reconstruction.
- Replace experimental sunrise/sunset offset rules with a quarter-hour Solar daylight timeline and a continuous procedural sky preview. Prioritize timeline width before moving the preview beside it; compute solar altitude and daily crossings offline, including DST and polar absence. Rules v6 stores altitude plus rising/falling direction; retired personal offset test rules are not migrated.
- Align solar markers on one baseline, compact redundant captions, cache display labels and unchanged native updates, and refine twilight with opposite-sun light and Earth shadow while reusing static scene geometry.
- Redraw the sky as a layered coastal scene with thin clouds, open solar horizon and water reflections. Animate one time coordinate along the calculated solar path while retaining quarter-hour selection snapping.
- Place Delete directly beside Edit for presets, preserving confirmation, and remove preset duplication.
- Isolate shared sky styling and target eligibility, retain native item presentation during thumbnail-only refreshes, and calculate Next asynchronously with bounded request coalescing and exact invalidation.
- Keep explicit Save Order / Cancel and the existing backend transaction contract.

## 0.14.0 — Linked wallpaper deletion and simpler rules (local candidate, 2026-10-17)

- Review all preset references in the wallpaper deletion dialog; remove linked rules or choose replacements with the same shared searchable thumbnail selector used by preset editing. Keep empty presets and stop switching when the current preset becomes empty.
- Place Use Preset beside the name and mark Current in green. Remove per-rule enablement from UI, model, persistence and scheduling; rules v5 contains no `enabled` field. Older fields are ignored on read and disappear on the next explicit save.
- Coordinate deletion with a rules lease and purpose-aware manual request v2, preserving missed-event catch-up without forcing location refresh. Report committed rule changes separately from a failed/uncertain resource removal.
- Preserve incompatible rules/control state intact when rolling back to an older app.
- Remove unused queue/loop presentation helpers and retired location strings; keep test adapters in test targets rather than the shipped application.

## 0.13.0 — Preset activation and global location (local candidate, 2026-10-17)

- Use Preset aligns the wallpaper with the current schedule before continuing automatic switching. Use and Enable also turns on the service. Active-rule and relevant location saves align once; ordinary browsing, inactive edits and restarts do not manufacture new requests.
- Move shared location controls into the overview header beside the master switch/status, with one summary and inline errors/manual fallback. Narrow windows retain the same draft while stacking the controls. Preset and location saves are independent; remove per-rule Apply Now.
- Rules advance to **v4** and runtime to **v3** for explicit alignment intent and agent-owned outcomes. Legacy reads stay read-only. Busy work is re-evaluated, obsolete requests are superseded, and uncertain started writes are not blindly replayed. Pre-0.13.0 downgrades preserve incompatible automation state as a complete backup.
- Keep one helper independent of manager quit. Disable drains work and confirms process exit/lease release. Reduce repeated status hashing and unchanged waiting writes without weakening registration or pre-write validation. Bounded resource investigation found no reproducible Phonto-owned sustained retention; framework allocation reports are not a leak-free guarantee.
- Refresh automatic-location eligibility once after authorization handoff, including draft cancellation, instead of retaining an earlier failure's hourly delay. Hide historical automatic-location warnings in manual mode while retaining failures from explicit Locate/setup attempts.
- Remove unused location presentation code and duplicate build metadata; consolidate maintenance documentation. Cleanup now reports unrecognized artifacts for explicit review and binds retention decisions to their current contents.

Local installation and focused native acceptance were performed. Those checks did not cover extended use or all lock, sleep, login, restart and travel scenarios. At that point, 0.10.2 was the only public download.

## 0.12.3 — Maintenance and lifecycle fixes (2026-10-17)

Preserve transactions when diagnostic output fails, reject unsupported selection layouts, and coordinate quit with both library and service operations. Validate only the selected trigger's fields, protect manual coordinates during retries, and share one next-occurrence calculation per overview snapshot.

## 0.12.2 — Background startup and location setup (2026-10-17)

Add bounded recovery for a registered helper that has not started, with process/installation-bound readiness. Connect explicit helper-owned permission setup through a revision-pinned stop/authorize/cleanup/restore handoff; Cancel preserves saved settings. Foreground-exit background acquisition passed for this candidate.

Persistence formats remain unchanged. Downgrades below 0.12.2 retire configurations requesting automatic location or global switching even when the older app can parse their JSON, preserving the complete settings rather than silently enabling incomplete older behavior.

## 0.12.1 — Internal helper application (2026-10-17)

Package the automation executable as a nested application with its own location identity and purpose strings. Recognize nested and historical bare-helper layouts explicitly. Add request-bound foreground authorization and an isolated nonprompting background probe with producer-exit and installation checks. The location gate remained open until the later verified startup/permission work.

## 0.12.0 — Automation overview and system location (2026-10-17)

Show all presets in the main sidebar overview, with complete drafts and duplicate/delete actions. Add one-time Locate, automatic location policy, source/freshness presentation and manual fallback. Location was shared but edited inside the preset sheet; activation still established future-only scheduling at this version.

Rules advance to **v3**, runtime to **v2**, with read-only migration. Automatic coordinates remain runtime-owned; stable solar identities prevent repeated events after coordinate refinements. Add the manual-selection drain barrier and isolated location diagnostics. Older incompatible location/manual state is retired intact during downgrade. The initial helper acquisition failure was a recorded limitation, subsequently resolved in 0.12.2.

## 0.11.1 — Named automation presets (2026-10-17)

Move automatic switching into the sidebar and add named presets with one active preset. Creation/editing do not activate; duplication creates fresh IDs; deletion selects no replacement. Preset changes discard obsolete deferred work and establish future baselines.

Rules advance to **v2**. Version 1 reads create a Default preset in memory without writing; the next explicit save emits v2. Downgrade to 0.11.0 preserves the complete incompatible preset directory instead of flattening it.

## 0.11.0 — Automatic switching (2026-10-17)

Introduce appearance, daily-time and offset sunrise/sunset rules selecting imported wallpaper UUIDs, plus a separately registered automation helper. Missed events coalesce, ties follow rule order, and manual selection lasts until another event. Initial activation was future-only; 0.13.0 later adds explicit current-state alignment.

Add capability-negotiated activation under backend NDJSON **v1** and selection journal **v5**, preserving unrelated catalog/media and selection metadata. A started writer drains naturally; stop/uninstall waits for it. Pre-0.11.0 targets reject v5 activation journals, including terminal journals; recover or finish their cleanup with a compatible newer backend before downgrade. Local activation evidence did not establish all background, location or playback scenarios.

## 0.10.2 — Stable public baseline (2026-09-11 and 2026-09-19)

Fix false ownership drift after reboot by comparing stable file identity fields instead of the boot-dependent device number. Persisted `device` fields remain for compatibility; ownership ledger **v1**, cleanup record **v2**, uninstall **v4**, backend NDJSON and media behavior remain compatible. Changed inodes/content still require ownership review.

The 0.10.2 release used a UDZO DMG containing only the app and an Applications shortcut. Source, manifests and checksums were separate. Packaging required strict external-manifest validation and disclosed the ad hoc signature and lack of notarization.

The public repository was rebuilt from this stable source as one independent initial commit. Build 34 recorded the new repository and package provenance without changing build 33's app behavior. That repository initially published only 0.10.2 and retained the license and upstream acknowledgments.

## 0.10.1 — Ownership recovery and maintenance safety (2026-09-09)

Recognize proven orphan media and the specific staging layout left by an interrupted import. Preserve unknown files, selected resources and unfinished recovery; recheck ownership before each removal. Terminal journals retain the identities written by their own resource steps.

Expose ownership drift on cards and provide token-bound Confirm Ownership for entries still exclusively attributed to Phonto. Optional NDJSON v1 additions include `ownership_changed`, orphan reporting and the `adopt` command. Separate retry-encoding progress and simplify shared cleanup/preparation paths without changing loop algorithms.

## 0.10.0 — Storage cleanup and complete uninstall (2026-09-09)

Clean an operation's own durable temporary backups after success while retaining interrupted recovery material. Add preview/confirmation for historical cleanup and small persistent ownership receipts that survive ordinary backup cleanup.

Add complete uninstall with selection, ownership, permissions, space and recovery checks. A temporary helper drains existing work, validates its handoff, removes the inspected installation and finalizes owned data. Uninstall edits the current catalog rather than restoring an old system snapshot; originals, other providers and unknown files remain protected. Cleanup failure stays separate from a committed operation.

## 0.9.0 — Bilingual UI and English maintenance documentation (2026-09-09)

Use Simplified Chinese only when it is the first preferred language at launch; otherwise use U.S. English. Align app and native controls without a persisted language override. Keep repository maintenance documentation in English and the README in both languages; preserve original upstream/license text.

NDJSON v1 gains optional `detail_key` and named `detail_arguments`, retaining English fallback details for older/unknown consumers. Correct compact layouts and remove host extended metadata from distribution archives while preserving signed payloads and executable modes.

## Maintenance workflow update (after 0.8.1, 2026-09-08)

Add explicit version-closeout and artifact-retention workflows. Personal local installs use verified directly launchable builds without artificial quarantine tests. Documentation/tooling updates leave previously published bundles and source provenance unchanged.

## 0.8.1 — Managed storage details (2026-09-08)

Show managed video/thumbnail sizes, full storage locations and Finder access without reading original videos. Optional NDJSON v1 storage fields let older helpers display unknown sizes. Deletion estimates describe logical bytes rather than guaranteed filesystem reclamation.

## 0.8.0 — Independent open-source preview (2026-09-08)

Introduce Phonto Native branding and public source while preserving `Phonto.app`, bundle/internal identifiers, category UUID, state directories and NDJSON v1. Add in-app license acknowledgments and corresponding-source/legal resources. Serialize native frame-processor integration tests after reproducing cross-test interference; this is not a promise of bit-identical GPU output.

## 0.7.6 — Stabilization and processing annotations (2026-09-08)

Repair search/toolbar behavior and validate permitted recovery differences independently. Improve source HEVC diagnostics and duplicate-frame classification, bound interpolation batches, and preserve corrected-preview audio/time offsets.

Store versioned processing details separately from titles. Rename/reorder/recovery retain them; old titles and missing records are not automatically migrated, and duplicate skip remains zero-write. Applying a loop candidate retains the candidate list; changing the selection or output settings invalidates stale results.

## 0.7.5 — Continuous interpolated loop boundaries (2026-09-08)

Cover the fractional tail of the selected interval and interpolate its last slots toward the first frame. Loop analysis uses the same wraparound behavior. This removes the seam introduced by truncating the final source-frame interval; it does not change the heuristic nature of loop matching.

## 0.7.4 — Ordering and interpolation corrections (2026-09-08)

Normalize legacy `preferredOrder` values even when requested order already matches the catalog array; an unchanged result now requires both conditions. Avoid starting the interpolator when the schedule only retains original frames, clamp synthesized phases inside their valid range, and add optional `synthesized_frames` reporting while preserving older helper behavior.

## 0.7.3 — Near-target frame rates (2026-09-08)

For rates within 2% of the selected target, retain original frames and adjust playback slightly instead of synthesizing nearly every frame. Exact downsampling keeps grid-aligned originals. Show sample-measured frame rate beside resolution.

## 0.7.2 — Fragmented-video trimming (2026-09-08)

Use a zero-based preview composition when container duration exceeds actual sample duration. Native trimming no longer exposes an empty second half or accepts boundaries beyond the video samples.

## 0.7.1 — System ordering and full-selection loop scoring (2026-09-08)

Match System Settings ordering by `preferredOrder` then asset ID. Extend loop search to the full selection, capped at three minutes, and score the whole selection's seam alongside internal candidates. Retain the established bitrate budget after quality comparisons.

## 0.7.0 — Loop candidate analysis (2026-09-08)

Add read-only loop analysis using source boundaries and current processing settings. Confirmation updates only the selected time range while preserving speed; analysis never imports directly. Correct sub-microsecond boundary rounding and share cancellation/quit completion barriers with frame analysis.

## 0.6.0 — Library ordering (2026-09-08)

Add drag ordering and Save/Cancel drafts synchronized with System Settings. Reorder only Phonto-owned slots, preserving other assets and media. Metadata-only recovery advances to journal **v3**; older helpers cannot recover it, and app rollback does not undo saved order.

## 0.5.2 — Encoding quality budget (2026-09-08)

Replace a fixed 15 Mbps target with a shared pixel/rate-scaled budget, including 60 Mbps for 4K output up to 240 fps. Preserve dimensions, orientation, timing and identifiers. Existing imported versions are not automatically re-encoded.

## 0.5.1 — Motion interpolation (2026-09-08)

Add VideoToolbox interpolation to 120/240 fps after frame tidying, with independent edited-version identity and native preview/import controls. Early output quality limitations led to the bitrate correction in 0.5.2; later loop-tail handling is recorded in 0.7.5.

## 0.5.0 — Duplicate-frame normalization (2026-09-08)

Add frame diagnosis and optional tidying that removes duplicate frames and retimes retained samples uniformly. Editing options form independent versions without changing existing full-length identifiers. Probe sample timing to recognize overstated fragmented-container duration.

## 0.4.2 — Encoder fallback (2026-09-08)

Retry encoding once in real-time mode when an offline output lacks the required enhancement layer. Both attempts retain frame/timing integrity checks and strict final compatibility validation; the fallback does not relax the output contract.

## 0.4.1 — Diagnostics and selection context (2026-09-08)

Add optional NDJSON v1 error details, frame diagnostics and separate Desktop/Idle selection contexts. Keep expanded failure details inside the window and direct deletion guidance to the relevant system selection. A native recovery-test intermittency was recorded rather than hidden by weaker assertions.

## 0.4.0 — Native maintenance boundary (2026-09-06)

Narrow maintained entry points to native macOS import and management, preserving upstream materials under `docs/upstream`. Centralize version metadata, offline checks, manifests, installation rollback and source archives. Introduce command-specific contract validation and a subprocess completion barrier independent of progress cancellation; preserve NDJSON v1 and existing UUID/recovery compatibility.

## 0.2–0.3 — Native editing and management (2026-09-06)

- **0.2.0:** native trimming and layered icons, with explicit confirmation/cancellation.
- **0.2.1–0.2.2:** bounded wallpaper cards and import-queue layouts.
- **0.3.0:** ordinary preview by default, explicit trimming, post-import refresh, and rename using independent managed copies.
- **0.3.1:** native AVKit timeline/speed controls and idempotent player updates. Keeping bridge state outside Observation fixes a redraw/KVO loop that caused hangs and memory growth.
- **0.3.2–0.3.3:** correct trim-preview sizing and simplify library/queue headers.

Encoding preserves source resolution, orientation and selected timing but remains lossy. Historical preview/import acceptance did not substitute for lock-screen, sleep/wake or restart observations.
