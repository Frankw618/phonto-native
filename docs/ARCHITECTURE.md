# Architecture and Code Map

This document describes the current runtime boundaries of Phonto Native. See [Protocol and Persistence](PROTOCOL-AND-PERSISTENCE.md) for commands and on-disk formats, and [Development and Operations](DEVELOPMENT.md) for builds and handoff.

## 1. Product boundaries and data flow

`Phonto.app` is the user entry point. `Contents/MacOS/PhontoManager` owns the GUI and invokes `Contents/Helpers/phonto`, the internal backend for Phonto Native. The helper's command names and compatibility operations remain available for that interface and scoped maintenance; its help directs users to launch the app. Packaging and help-text changes do not alter version 1 JSON, catalog transactions, or media algorithms.

The manager has no wallpaper-rendering extension and places no video window behind the desktop. It registers independent entries in the observed macOS aerial-wallpaper catalog. After the user selects one in System Settings, Apple's player reads the output. Quitting the manager does not affect that playback path.

```mermaid
flowchart TD
    A[Read-only source] --> B[VideoPreparationService / Rust probe]
    B --> C[VideoDraft + ClipEdit]
    C --> D[AVKit window preview and native trimming]
    D --> C
    C --> E[User confirmation / serial ImportQueue]
    E --> F[BackendClient / bundled Rust subprocess]
    F --> G[Read-only decode / selection and speed / HEVC encode]
    G --> H[Staged MOV and PNG / compatibility checks]
    H --> I[Transactional commit of independent resources and catalog]
    I --> J[GUI library refresh]
    I --> K[Multiple Phonto entries in System Settings]
    K --> L[User selection / Apple aerial player]
```

Sources are read-only during probing, preview, and import. Committed `.mov` and `.png` files are independent managed files, not symbolic or hard links to originals. Moving a source does not break an imported entry's preview, renaming, deletion, or system playback. Reimport still requires the source; identifiers derive from paths and edit parameters rather than content deduplication.

Apple's aerial catalog is an observed system implementation, not a stable public third-party API. Use of SwiftUI, AVKit, AVFoundation, and VideoToolbox does not broaden the catalog-compatibility guarantee.

## 2. Locate the relevant source

| Responsibility | Main files or directories |
| --- | --- |
| Internal backend entry point and subcommand parsing | [`src/main.rs`](../src/main.rs) |
| GUI operations, stage progress, lists, and errors | [`api.rs`](../src/macos_live_lockscreen/api.rs), [`protocol.rs`](../src/macos_live_lockscreen/protocol.rs) |
| Source metadata, video tracks, and decoder creation | [`source.rs`](../src/macos_live_lockscreen/source.rs) |
| Optional card processing metadata, without source paths | [`processing.rs`](../src/macos_live_lockscreen/processing.rs), `PhontoCore/ProcessingMetadata.swift` |
| Managed-copy sizes, locations, and deletion estimates | [`api.rs`](../src/macos_live_lockscreen/api.rs), [`ManagedStorage.swift`](../macos/PhontoApp/Sources/PhontoCore/ManagedStorage.swift), [`StorageDetailsView.swift`](../macos/PhontoApp/Sources/PhontoManager/Views/StorageDetailsView.swift) |
| Edit normalization and variant identifiers | [`edit.rs`](../src/macos_live_lockscreen/edit.rs) |
| VideoToolbox encoding, timing, and FFI lifetime | [`transcode.rs`](../src/macos_live_lockscreen/transcode.rs) |
| Compressed video-sample diagnostics, MOV/HEVC temporal layers, PNG validation | [`media.rs`](../src/macos_live_lockscreen/media.rs) |
| Decoded luma signatures, frame intervals, duplicates, normalization/interpolation schedules shared by diagnostics and loop analysis | [`frames.rs`](../src/macos_live_lockscreen/frames.rs) |
| VideoToolbox frame-rate conversion sessions and destination buffers | [`interpolate.rs`](../src/macos_live_lockscreen/interpolate.rs) |
| Paths, ownership, catalog plans, thumbnails, refresh | [`install.rs`](../src/macos_live_lockscreen/install.rs) |
| Cooperative locking, snapshots, atomic commits, recovery | [`transaction.rs`](../src/macos_live_lockscreen/transaction.rs) |
| Read-only selection parsing, including nested binary plists and Desktop/Idle slot/scope references | [`selection.rs`](../src/macos_live_lockscreen/selection.rs) |
| Swift value models, command arguments, queue rules | `Models.swift`, `ImportQueue.swift` in [`PhontoCore`](../macos/PhontoApp/Sources/PhontoCore) |
| Subprocess and protocol boundary | `PhontoCore/BackendClient.swift`, `BackendContract.swift` |
| Replaceable read-only preparation entry point | `PhontoCore/VideoPreparationService.swift` |
| App state, serial writes, recovery confirmation, deferred quit | [`Stores/AppStore.swift`](../macos/PhontoApp/Sources/PhontoManager/Stores/AppStore.swift) |
| Playback and native-view bridging | `PreviewController.swift`, `NativeTrimPlayerView.swift`, `NativePlaybackControls.swift` in [`Services`](../macos/PhontoApp/Sources/PhontoManager/Services) |
| Native trimming snapshots and layout calculations | `PhontoCore/NativeTrimSession.swift`, `PreviewLayout.swift` |
| Interaction and layout | [`Views`](../macos/PhontoApp/Sources/PhontoManager/Views), [`App/PhontoApp.swift`](../macos/PhontoApp/Sources/PhontoManager/App/PhontoApp.swift) |
| Versions, bundle resources, icon sources | [`Info.plist`](../macos/PhontoApp/Info.plist), [`Artwork`](../macos/PhontoApp/Artwork) |
| Build, app installation, source archives, artifact cleanup | [`script`](../script), [`script/support`](../script/support); cleanup entry: [`cleanup.sh`](../script/cleanup.sh) |

`PhontoCore` does not read or write Apple's catalog. Views do not start their own write subprocesses. New catalog operations must use Rust planning, ownership, and transaction boundaries. `script/support` manages project artifacts and app installation files without accessing the real wallpaper library.

The subsequent release package is a UDZO DMG with only `Phonto.app` and an `/Applications` shortcut. DMG creation and verification belong to the internal `script/support` maintenance tool, using the system disk-image utilities and a required external app manifest. Source archives, detached manifests, and checksums remain independent release assets; app-internal provenance, legal files, and resources stay intact. This packaging boundary does not add a renderer, an app runtime dependency, or a wallpaper write path. The public release baseline is 0.10.2; see the [Release Guide](RELEASING.md).

`DraftEditor` retains the player and native-trimming lifecycle. Its `FrameProcessingSection` receives only processing bindings, analysis display values, and actions, while `LoopAnalysisSection` presents loop candidates. Processing bindings still pass through `AppStore.updateDraft`. Layout tests share synchronous window attachment through `LayoutTestSupport`; each test owns its settling, resizing, measurement, and player teardown.

Storage maintenance uses Rust `cleanup.rs` for completed transaction/recognized legacy backup inventories and retryable cleanup. `uninstall.rs` owns bulk wallpaper removal, version 4 recovery, the maintenance marker, and final state cleanup. The Swift `MaintenanceView` and `AppStore+Maintenance` present their reports and confirmation tokens. `UninstallSession` prepares a verified temporary `PhontoUninstaller`; `UninstallSupport` pins the current installation and limits runtime cleanup to exact bundle-ID locations. This helper handles application files only; Rust remains the sole writer of catalog and wallpaper state.

Resource transaction journals retain the exact identities written by their forward or restoration steps. Cleanup can complete that ownership publication but cannot reinterpret a leftover `latest` pointer as permission to adopt a later replacement. Orphan deletion persists snapshot-derived ownership before its first removal and checks each file against that receipt at its own removal step. These checks preserve changed resources and retry evidence within the documented per-file filesystem boundary.

`ownership.rs` keeps small, versioned managed-resource identities after transaction media are discarded. Proven transaction/rollback outcomes update those receipts; ordinary deletion and replacement reject existing identity mismatches, `list` marks them, and only the token-bound `adopt-lockscreen-ownership` command re-records identities the catalog still exclusively attributes to Phonto. `cleanup.rs` owns the shared orphan detection (matching receipts or byte-equal terminal snapshots) used by Storage & Cleanup and bulk uninstall, and recognizes the journal-less staging layout of a killed import. Bulk uninstall merges current catalog ownership, persistent receipts, and validated historical evidence. It never infers provenance from UUID-shaped filenames. The helper's durable handoff bit separates temporary preparation cleanup from authority to remove the application and its data. Identity comparison uses inode, length, mtime, and ctime; the device number is stored for diagnostics only because macOS assigns `st_dev` per boot.

Atomic byte writes and copies share the same temporary-file publication sequence in `transaction.rs`, including inherited permissions and both file and parent-directory synchronization. Cleanup constructs identity stamps consistently for preview and per-file removal checks; its separate orphan-preview step retains lazy selection reads and report-token ordering. Directory identity matching remains distinct because removing children changes directory metadata; neither file nor directory matching includes the device number.

## 3. State and concurrency ownership

| State | Owner | Constraint |
| --- | --- | --- |
| Library, editing files, notices, current backup | `AppStore`, MainActor | Read failures preserve the old list; they do not imply an empty library |
| Unsaved order and drag session | `AppStore` / dedicated Transferable | Stable IDs, session tokens, draft-only changes before save; reordering excludes other writes |
| Per-file name, selection, speed | `VideoDraft` / `ClipEdit` | Switching files preserves values; a full-length end retains full-length semantics |
| Waiting, running, completed, skipped, failed, canceled | `ImportQueue`, driven by `AppStore` | One catalog mutation at a time; renaming, deletion, and recovery use the same gate |
| Discardable progress and indispensable terminal outcome | `BackendClient` | Drain stdout/stderr concurrently; progress cannot block writes; finish after natural exit |
| Player, selected rate, preview size, trimming phase | `PreviewController` / native Coordinator | AVKit on the main thread; stale lifecycle/seek callbacks cannot affect new items |
| Catalog and recovery safety | Rust transaction layer | GUI preflight cannot replace commit-time validation |

After each successful import or skip, refresh the library before taking the next task. Refresh failure is a read failure: keep the committed task completed and pause later work. Once reads recover, resume only waiting tasks. A user-paused queue must not start because a refresh succeeded. Queues are session state and do not replay after reopening.

Launch the fixed `Contents/Helpers/phonto` executable with an argument array, without shell construction or PATH fallback. Read both output pipes concurrently and bound the retained diagnostic tail. Cancellation before launch can prevent launch. Task cancellation afterward stops progress consumption only: wait for natural process exit, drain pipes, and return the actual outcome. Corrupt protocol output also requires draining and waiting; do not terminate a committing process merely to report an error.

A quit request clears unstarted tasks and waits for the current operation. Recovery starts with `--dry-run`; confirmation refers to the latest backup inspected then, with another check before execution. Keep the queue paused afterward so the user can inspect the library before resuming.

Maintenance presentation excludes new library work. Uninstall waits for started read, preparation, analysis, and write operations and uses an explicit helper ready/commit handshake. The helper waits for the manager's actual process instance to exit before removing preferences, checks the inspected app identity again, and finalizes Rust state last. Failed cleanup is a separate outcome from a committed operation. Uninstall maintenance state prevents a reopened manager from starting new writes; before commit recovery remains possible, afterward only cleanup may continue.

## 4. Native playback and trimming

Ordinary preview uses `AVPlayerView.controlsStyle = .inline` and seven system speeds: 0.25, 0.5, 0.75, 1, 1.25, 1.5, and 2×. Controls follow system auto-hide behavior; do not replace them with extra play buttons or custom frosted overlays. Closing preview stops playback. The app does not take over system Now Playing.

`defaultRate` represents selected speed; `rate = 0` means paused, and temporary scanning/frame-stepping rates are not output parameters. Main-thread KVO of native-menu defaultRate immediately writes back to the edit binding, including when import follows a speed selection immediately. Dispatch background notifications to MainActor and verify lifecycle and value. Programmatic speed restoration uses the registered view's `selectSpeed`, suppressing user writeback; do not assume `selectedSpeed` follows arbitrary property assignments.

Speed-only changes do not seek or start a paused player. Ordinary preview does not drag the paused cursor back into the selection every 80 ms: users may inspect other source frames while paused; playback outside the selection returns to its start when resumed. Looping uses end notifications and guarded seeks. Real playback may end before the container's reported duration, so a metadata end-time comparison is insufficient. Seek completion checks lifecycle, item, latest seek, and current playback intent, and never resumes after user pause. AVPlayer may retain a positive rate while its clock stops at the end; restarting still requires these checks.

`PreviewTimeline` compares probe video-track and container durations, distinguishing overstated video duration from a legitimate audio tail. A discrepancy over 0.1 seconds produces a zero-based `AVMutableComposition` covering the actual video range, retaining intersecting audio and relative offsets. The trimming strip and loop then exclude nonexistent video tail. Preparation failure has its own error and ends native-trimming preparation; an uncorrected timeline is not ready. `PreviewController.timelineOffset` locates track zero in player coordinates: track start for an original URL item, zero after truncation. Trimming converts using this value.

Before native trimming, snapshot exact selection, speed, and playback intent; suspend custom looping and speed writeback so AVKit owns boundaries. On confirmation, read and validate the system range before updating the edit; cancel restores the snapshot. Add/subtract track offset only when converting AVKit asset coordinates, never cumulatively in user selections. Closing, switching, or a later request invalidates old completions. Start in ordinary preview; only a new user request may call `beginTrimming`.

Bridge reentrancy flags, observers, tokens, and boundary caches use `@ObservationIgnored`. Repeated `updateNSView` calls are idempotent: do not assign unchanged player, defaultRate, or control configuration. Otherwise synchronous KVO can read internal flags whose mutation triggers another SwiftUI redraw and creates an infinite update loop. Regression coverage must include a real player and Coordinator inside a SwiftUI host, plus zero redundant KVO during repeated registration; an isolated AVPlayer is insufficient.

## 5. Media time, encoding, and FFI

`source.rs` reads the first video track's range, original rational time, frame rate, and display transform. Swift preparation uses Rust metadata rather than independent duration guesses that could change identity or range. Distinguish encoded dimensions from display dimensions after `preferredTransform`.

Normalize edit boundaries to microseconds. Keep frame PTS and duration in rational `CMTime` arithmetic, applying subtract/add/multiply-by-ratio for speed; convert to Double only for progress. Frame normalization first decodes the selection into signatures and a `TidyPlan`; encoding looks up retention and output timing by source PTS. Both passes use the same range for alignment, with analysis occupying the first 30% of progress. Selection coordinates are relative to the video track; the first retained sample is output zero. Between-frame boundaries may produce a one-frame-scale difference in output. Cross-check frame counts, PTS, duration, and written samples; insufficient encodable samples, dropped-frame flags, or missing samples fail.

Encoding uses HEVC Main10 and two temporal layers. Target average bitrate follows encoded pixels and actual output rate: `max(15 Mbps, 60 Mbps × pixels / (3840×2160) × max(1, fps/240))`. Normal, normalized, and 120/240 fps interpolated 4K output retain a 60 Mbps budget; average bitrate is not a hard size ceiling. Preserve source dimensions, frame timing, and display transform instead of silently dropping frames for speed. Encode offline first. If output has no enhancement layer, as observed with some 1080p and small inputs on the local AVE encoder, `transcode_edited` retries once in real-time mode and logs a `retry` event to stderr. Both passes have identical frame/time integrity checks. Normal and normalized reads request 8-bit NV12; interpolation reads half-float RGBA. Main10 output does not guarantee HDR fidelity, and AVFoundation readability does not guarantee wallpaper-compatible VideoToolbox temporal layers.

VideoToolbox callbacks depend on a heap-owned sample sink, released only after session invalidation. Retain received `CMSampleBuffer` objects, deliver them through a locked container, and retain the first error. RAII cleanup covers early returns without dangling FFI pointers into freed Rust state. Muxing completion callbacks likewise retain valid objects and check the writer's final status.

Interpolation allocates at most eight destination buffers per batch, generates/submits them, then releases them. Consecutive batches sharing a reference pair use `SequentialReferencesUnchanged`. Retain reference frames through the next submission to prevent address reuse from accidentally reusing processor state. Compressed samples remain in memory until muxing, so long clips can increase peak memory; this is not constant-memory streaming. A prior no-sample-copy experiment showed no repeatable benefit, so retain copying. Measure performance with identical interleaved inputs rather than relaxing quality or timing rules. Diagnostics go to stderr, outside the JSON channel.

Encoding progress reserves consecutive ranges for the offline attempt and optional real-time retry; it never restarts a completed progress range. The final 100% event follows the accepted encode attempt's sample and mux checks. Tidying retains its initial analysis range. The API still performs the separate compatibility-verification stage afterward.

## 6. Loop-analysis integration boundary

Loop analysis enters through `VideoPreparing` / `VideoPreparationService`: read source and metadata, return candidate ranges, and update only the relevant draft's `ClipEdit.start/end` after user confirmation, preserving `speed`. Analysis cannot write the system catalog, import automatically, take over playback, or bypass transactions. The algorithm below is heuristic and still requires output observation. Do not add a plugin system.

`AppStore` shares the task execution and completion barrier between frame and loop analysis. Each entry point retains its own initialization and publication policy: frame reanalysis keeps the previous diagnosis, while loop reanalysis clears candidates and only publishes results for the captured search settings. The shared runner ends analysis only after the preparation operation returns, including after cancellation.

## Library ordering

The Swift draft retains every ID; refresh removes vanished entries and appends new ones. Filtering pauses, and reorder state gates imports, menus, file drops, and the write queue. Internal drag uses a Transferable declared as a public.data subtype and a per-session token, received by a matching typed dropDestination. Visibility must allow default system enumeration; dragging outside the app is prohibited, and actual moves still verify the internal session/token. External text/files never enter reordering. Show insertion markers and clean up drag state on completion/cancellation.

On save success, clear the draft and reload the library. Read failure preserves the saved outcome and pauses the queue. Save-and-quit registers the operation and deferred quit first; failure cancels termination and preserves the draft, while success replies exactly once. Rust v3 snapshots metadata only, without media copies.

## Loop candidate preparation

`analysis.rs` shares signature decoding, using a coarse search at up to 30 Hz, a fixed 128-pair candidate heap, frame-by-frame refinement, and 0.25-second nonmaximum suppression at both endpoints. Return at most three candidates ordered by score, duration, and start. Retain small luma signatures and PTS, not all pixels or a pairwise distance matrix. Half-open endpoints use real PTS; exact window constraints are checked during refinement so a coarse grid cannot miss legal high-rate endpoints. Convert absolute track offsets only when constructing the reader range.

After source image/motion continuity checks, use existing TidyPlan/SmoothPlan to check actual output boundaries. The interpolated tail wraps toward the first retained frame, and seam evaluation uses the same wraparound, preventing rejection caused solely by the old truncated schedule. Rescore/filter for current processing settings; analysis itself changes neither encoding timing nor UUIDs. Interpolated signatures approximate screening and do not replace visual output assessment.

Applying a candidate preserves the search list and separately records the applied candidate, allowing further comparison; current seam quality uses its score. Manual selection or processing changes invalidate old results; renaming does not.

Swift `LoopSearchSettings` captures the edit state for each request. AppStore shares a request token and helper-completion barrier between frame and loop analysis. Setting changes, editor switches/closure, and cancellation invalidate stale progress/results. Do not start another decoding analysis before the previous helper exits naturally; read-only probing and new draft preparation may continue. Quitting waits for analysis and writes to finish naturally and replies to termination once.

A stable LibraryView owns native drag-session state so an offscreen source card cannot lose completion. If source `ended(move)` or `dataTransferCompleted` precedes the typed action, retain unconsumed authorization until actual delivery, cancellation, exit, or the next drag revokes it. Separate leading/trailing whitespace targets prevent a parent ScrollView from swallowing card drops.

## Processing annotations and diagnostics

Titles contain only source filenames or manual names. `phontoProcessing` belongs only to the target owned asset and commits with the catalog. `list.processing` supplies validated version 1 metadata to cards. Unknown versions or invalid auxiliary data remain hidden without hiding the entry, reading originals, or repairing the catalog. Renaming, reordering, and recovery preserve metadata; skip does not backfill it, and UUID rules remain unchanged.

Source HEVC diagnostics use AVAssetReader compressed samples from the first video track and CMBlockBuffer NAL headers; audio is excluded. Parsing accepts Main, Main10, and single-layer video and distinguishes read failures from non-HEVC input. Imported output still passes an independent strict Main10/VPS/actual-two-layer gate. Zero-sample edit events do not contribute to frame counts, rates, or duration.

## Language ownership

A startup bootstrap chooses from the first preferred language before any bundle-localization lookup or SwiftUI/AppKit construction. Only Simplified Chinese selects `zh-Hans`; every other primary language selects `en-US`. The bootstrap preserves other argument-domain values and changes `AppleLanguages` only in the process's volatile argument domain. Both app resources and native AppKit/AVKit controls therefore resolve consistently. Language is fixed for that launch; there is no persistent override or in-app settings screen. Regional preferences remain independent.

Localizable user-facing strings include views, menus, alerts, accessibility labels, processing summaries, and backend failure explanations. Stable backend detail keys and named arguments provide localized explanations while English fallback detail, message chains, stderr, and developer diagnostics remain available. Do not branch on translated text. The Rust write/transaction boundary is unchanged; see the protocol document for additive version 1 error fields.
