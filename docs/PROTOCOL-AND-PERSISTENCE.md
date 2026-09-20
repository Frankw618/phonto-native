# Protocol and Persistence

This is the developer reference for Phonto Native's internal backend. Users launch `Phonto.app` for the GUI. Authoritative sources are [`src/main.rs`](../src/main.rs), Rust [`protocol.rs`](../src/macos_live_lockscreen/protocol.rs), Swift [`BackendContract.swift`](../macos/PhontoApp/Sources/PhontoCore/BackendContract.swift), and [shared protocol fixtures](../tests/fixtures/protocol). Internal command compatibility, JSON version, transaction version, and app version are separate concepts.

## 1. Commands and read-only boundaries

The GUI calls only bundled `Contents/Helpers/phonto`. These commands support the GUI, maintenance, and compatibility; they do not define a standalone consumer CLI product. Below, `VIDEO` is a local path, `ID` a complete uppercase wallpaper UUID, and `BACKUP` an actual returned `txn-...` identifier. `--json` is global; the GUI places it last in the argument array without constructing shell commands.

| Internal backend subcommand and arguments | JSON `command` / successful `status` | Write behavior |
| --- | --- | --- |
| `list-lockscreen-wallpapers` | `list`, no status | Read catalog, file state, selection, latest transaction |
| `probe-lockscreen-video VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 120\|240]` | `probe`, no status | Read source and entry existence |
| `install-live-lockscreen VIDEO [--name NAME] [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 120\|240] [--if-exists skip\|replace]` | `install` / `imported`, `updated`, `skipped` | Create, replace, or skip a valid duplicate; internal backend defaults to replace for compatibility, GUI uses skip |
| Import above with `--dry-run` | `install` / `planned`, or `skipped` for a valid skip | No lock, backup, directory creation, encoding, or refresh |
| `remove-lockscreen-wallpaper ID [--dry-run]` | `remove` / `removed`, `planned` | Delete an owned entry by ID; no original required |
| `rename-lockscreen-wallpaper ID --name NAME [--dry-run]` | `rename` / `renamed`, `unchanged`, `planned` | Change only two name fields; same name returns unchanged |
| `reorder-lockscreen-wallpapers ID... [--dry-run]` | `reorder` / `reordered`, `unchanged`, `planned` | Complete owned-ID order; catalog order/representative resources only, no media copies |
| `restore-lockscreen-backup BACKUP [--dry-run]` | `restore` / `restored`, `planned` | Inspect or restore the latest retained transaction |
| `adopt-lockscreen-ownership ID --dry-run` / `--plan-token TOKEN` | `adopt` / `planned`, `adopted` | Re-record the current identities of an owned entry's managed files after they drifted from their receipt; preview, then confirm |
| `cleanup-lockscreen-backups --dry-run` / `--plan-token TOKEN` | `cleanup` / `planned`, `cleaned`, `partial` | Inspect or clean completed backups, proven orphaned media, and recognized killed-import staging |
| `uninstall-lockscreen-wallpapers [--recover] --dry-run` / `--plan-token TOKEN` | `uninstall` / `planned`, `uninstalled`, `restored`, `partial` | Bulk wallpaper uninstall or precommit recovery |
| `finalize-uninstall-state --dry-run` / `--plan-token TOKEN` | `finalize_uninstall` / `planned`, `finalized`, `partial` | Final state removal by the temporary uninstaller |
| `diagnose-lockscreen-video VIDEO` | `diagnose`, no status | Read-only decode of source or output; intervals, duplicates, effective rate, HEVC layers |
| `analyze-lockscreen-loop VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 120\|240] [--min-seconds 2 --max-seconds 180]` | `loop_analysis`, no status | Read source and return candidates; neither success nor failure accesses the wallpaper library |
| `check-lockscreen-video VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 120\|240]` | `check` / `compatible` | Full transcode, compatibility check, and thumbnail in a temporary directory, then delete it; no wallpaper-library access |
| `install-live-lockscreen VIDEO --verify` | `verify` / `verified` | Compatibility entry for the source path's full-length version; unused by GUI |
| `install-live-lockscreen VIDEO --remove [--dry-run]` | `remove` / `removed`, `planned` | Compatibility entry deriving full-length ID from source path; prefer ID-based management |

`--verify` and `--remove` reject edit parameters. Verify conflicts with name, dry-run, and remove. An empty command prints help; `--json` without a subcommand returns `invalid_input`. Bare videos, URLs, Linux, and continuous desktop-playback arguments are outside current entry points.

Help wording and DMG packaging do not change command names, flags, defaults, compatibility operations, version 1 NDJSON, persistence, or media algorithms. `--help`, `--version`, and no-command behavior remain available. A `compatible` or `verified` result checks encoding or installed resources, not actual lock-screen playback or repeated lock cycles. Ownership confirmation, cleanup, and recovery should start with the GUI's inspection and confirmation; use the internal interface below only for scoped maintenance.

`skip` checks more than ID: actual import revalidates ownership and existing media; corruption fails rather than claiming completion. `probe.exists` means only that the ID occurs in the catalog. `probe.output_fps` is the requested interpolation target or, for ordinary import, source rate multiplied by speed. Later decoding/encoding determines normalized output rate and duration; probe duration is an estimate, not a final measurement. A renamed NAME must be nonempty after trimming whitespace; Chinese, spaces, quotes, and leading hyphens are supported. Names need not be unique and do not affect variant IDs.

## 2. Version 1 NDJSON

stdout contains one UTF-8 JSON object per line, each with integer `version: 1`. A command emits zero or more progress events and exactly one result or error, with no events afterward. Success requires exit code 0; error requires nonzero exit. JSON-mode argument errors are structured errors; `--help` and `--version` retain CLI output.

```json
{"version":1,"type":"progress","stage":"transcoding","fraction":0.5}
{"version":1,"type":"result","command":"install","status":"imported","asset_id":"EA714DFC-D75A-588E-AAC4-F79086C50A4E","backup_id":"txn-example"}
```

Example IDs illustrate formats and are not local operation targets. `stage` is `preparing`, `analyzing`, `transcoding`, `verifying`, `thumbnail`, `committing`, or `refreshing`; `fraction` is finite 0–1 or null. Stage fractions do not promise a proportion of overall elapsed time.

Diagnostics, logs, and timing go to stderr. Rust Reporter stops emitting on pipe disconnection but continues the transaction. Swift drains both pipes and waits for natural exit even after progress cancellation or protocol errors. Malformed JSON, wrong version/command, missing required fields, duplicate terminal events, output after termination, or inconsistent exit codes become `protocol_error`; do not handle them by stopping the child.

Field names and known enum spellings remain stable. Unknown extra fields allow compatible extensions; never reduce Apple's catalog to a model that discards unknown fields. The table describes complete Rust production output. Swift validates required GUI-consumed fields while allowing unconsumed fields and nullable keys to be omitted. Extend BackendContract validation when adding GUI-consumed fields; distinguish an omitted nullable key from missing required data.

### Result fields

| command | Required result fields |
| --- | --- |
| `list` | `items` array, `backend_state`, nullable `backup_id` |
| `probe` | `input_path`, `duration_seconds`, `nominal_fps`, `width`, `height`, `display_width`, `display_height`, `track_start_seconds`, `normalized_edit`, `output_duration_seconds`, `output_fps`, `source_id`, `variant_id`, `exists` |
| `install` / `remove` / `rename` / `verify` | Corresponding `status`, `asset_id`, nullable `backup_id`; install also has `tidy`, described below |
| `restore` | Corresponding `status`, nullable `backup_id`, optional `restored_id` and `cleanup` |
| `reorder` | Corresponding `status`, `backup_id` (null for unchanged/dry-run); no asset_id |
| `adopt` | Corresponding `status`, `asset_id`, nullable `plan_token` (present only for `planned`), nullable `recorded` and required `current` ownership evidence `{video_bytes, thumbnail_bytes}` with nullable byte counts, and `changed` |
| `diagnose` | `input_path`, `duration_seconds`, `nominal_fps`, `width`, `height`, `display_width`, `display_height`, `frames`, `frame_durations` (ascending `{seconds, count}` array), `irregular_timing`, `duplicate_frames`, `duplicate_ratio`, `effective_fps`, `typical_distance`, `distance_percentiles` (p05/p25/p50/p75/p95), `recommend_tidy`, `temporal_layers` (null for non-HEVC, otherwise `{declared_layers, vps_layers, vcl_counts}`) |
| `loop_analysis` | `input_path`, `duration_seconds` (whole track), `nominal_fps`, `frames` (within selection), `candidates`, `reason` (null for nonempty candidates, otherwise static/no_match), optional/nullable `selection_seam` |
| `check` | `status`, `input_path`, `normalized_edit`, `output_duration_seconds`, `output_fps`, `frames`, `temporal_layers`, `tidy` |

For install/check, `tidy` is null without normalization; otherwise it is `{dropped_frames, output_fps, output_seconds, interpolated_fps, synthesized_frames}`. With interpolation, `interpolated_fps` is the target and output rate/duration describe interpolated output; otherwise interpolated_fps is null. `synthesized_frames` counts processor-generated intermediate frames; 0 means all frames are original (near-equal rates or integer division), and null means no interpolation. Older helpers omit both interpolation keys.

`selection_seam` is the current selection's own end-to-start score from 0–1, null for static clips or fewer than four frames; older helpers omit it. `backend_state` is `ready`, `recovery_required`, `maintenance_required`, or `unavailable`. Recovery-required output includes its retained backup_id. Maintenance-required state restricts the app to continuing or recovering an uninstall. Dry-run, skip, and unchanged operations create no backup. New successful mutations clean their own terminal records and return backup_id:null; historical responses with a backup ID remain readable.

List items may include nullable integer `preferred_order`. Return System Settings' observed order: ascending `preferredOrder`, then asset-ID string for ties, not catalog-array order. Locally, pre-0.6.0 entries all had 0 and therefore sorted by ID. Saving an order aligns both.

Optional/nullable `processing` contains displayable version 1 metadata: `{version:1, source_duration_seconds, edit:NormalizedEdit}`, without source paths. The asset stores the same object as `phontoProcessing`; only an explicit import transaction writes it. Renaming, reordering, and recovery preserve it. Validate source duration, selection, speed, and interpolation settings. Unknown versions or invalid auxiliary data cause omission on read (equivalent to null), leaving the catalog unchanged. Do not clean old titles, infer parameters from names, or backfill on skip. `list-processing.json` and older `list-ready.json` cover new and old entries.

Each list item has `id`, `name`, nullable `thumbnail_path` / `video_path`, `resource_state`, `selection`, `selection_contexts`, `can_delete` / `delete_block_reason`, and `can_rename` / `rename_block_reason`. Resource states are `ready|missing|unsafe`; selection states are `selected|not_selected|unknown`. The optional boolean `ownership_changed` (older helpers omit it; the GUI defaults to false) means the managed files no longer match their ownership receipt: `can_delete` is then false with `delete_block_reason` `unsafe_entry`, renaming is unaffected, and the GUI offers **Confirm Ownership**, which runs the `adopt` preview/confirm pair. `list-ownership.json` covers the marked state.

Optional/nullable `storage` means confirmed sizes, with omission/null supporting older helpers. Its object is `{video_bytes:u64, thumbnail_bytes:u64, reclaimable_bytes:u64}`: nonnegative integers, a sum representable in UInt64, and reclaimable_bytes no greater than that sum. After validating ownership, expected managed paths, and ancestors, Rust reads logical byte lengths from metadata without following symlinks. It does not open media or read originals/backups. Missing files count as 0; two zero-length regular files remain ready, while either missing file produces missing. Unsafe/nonregular files or other metadata failures hide storage and both paths and yield unsafe. Sizes are read-time snapshots updated by refresh, not physical allocation estimates based on compression, blocks, or APFS sharing.

The two paths identify independently managed copies that passed safety checks. The GUI may display them locally; it must not inspect source directories or place real private paths in fixtures, log examples, or the repository. Managed size is the sum of both files, excluding historical backups. **Successful deletion cleans its temporary recovery copies, so `reclaimable_bytes` equals the managed video and thumbnail logical size.** Existing historical backups are reported separately in Storage & Cleanup. Confirmation must explain the permanent deletion and preserve the distinction between logical bytes removed and physical free space. A committed operation with cleanup pending remains successful and exposes a retryable cleanup outcome. `list-storage.json` uses synthetic `/tmp` paths and covers sizes above 4 GiB, one/all files missing, unsafe resources, and zero-length files. `list-ready.json` preserves an older example without storage.

`selection_contexts` lists every system-selection slot referencing an item, or an empty array. Elements are `{slot, scope}`. Slot is `desktop` (also used for lock-screen animation), `screen_saver` (idle saver, stored as `Idle`), or `unknown` (ID found only in an unrecognized location). Scope is `system_default`, `all_spaces`, `space`, `display`, or `unknown`. Any reference remains in-use; slot reporting does not relax selection/deletion gates. Older helpers omit the field; GUI defaults to an empty array.

Duplicate detection in `diagnose` uses the clip's motion scale. Normally `typical_distance` is median adjacent-signature distance, and distances below 12% of it count as duplicates. If that median is below 0.15, use the median of motion steps above 0.15 only when at least three such steps exist; otherwise conservatively retain frames. Static clips and clips with only one or two cuts retain original frames; mostly duplicated clips can still obtain a motion reference. This fallback means typical_distance need not equal percentile p50. `irregular_timing` means multiple adjacent intervals, allowing ±1 microsecond rounding. `recommend_tidy` is true above 3% duplicates or for irregular timing. These are heuristics, accompanied by raw data.

Deletion and renaming have independent gates. Deletion rejects selected items, unknown selection, or unsafe catalog state. Renaming does not move media and is unaffected by selection or missing originals, but still checks ownership, managed paths, and transaction state. `can_delete == false` does not imply renaming is forbidden.

### Error fields and handling

An error has `code`, nonempty `message`, nullable `backup_id`, and optional `detail`. `message` is an English technical chain for diagnostics; never branch on natural-language text. `detail` is a nonempty human-readable English fallback supplied only when Rust knows the cause, such as missing temporal layers/video tracks, short selections, thumbnail failures, or selection-slot references.

Version 1 additionally supports optional `detail_key` and `detail_arguments`. `detail_key` is a nonempty stable string identifying a localized explanation; `detail_arguments` is an object of named string substitutions, for example `{"width":"3840","height":"2160"}` or `{"status":"-12902"}`. Known production details emit the key and arguments, including an empty object when no substitutions are needed. Legacy errors may omit both fields. A present key requires a nonempty detail fallback; arguments may be omitted, but a present arguments object requires a key and named string values. `error-localized.json` covers an empty argument object, `error-localized-arguments.json` covers dimensions, and `error-detail.json` retains legacy keyless fallback. Swift renders recognized keys in the selected UI language; unknown or absent keys fall back to `detail`. Technical `message` chains and stderr remain English. These additive fields do not change version 1, error codes, stage/reason values, or transaction behavior. The GUI displays the explanation in queue rows and banner summaries and retains the technical message under Details.

| code | Meaning and next action |
| --- | --- |
| `invalid_input` | Invalid arguments, source, or selection; correct input |
| `invalid_name` | Name is empty after trimming whitespace |
| `encoding_failed` | Decode, encode, or thumbnail failure; retain diagnostics without overwriting original resources |
| `validation_failed` | Catalog or media fails requirements; do not bypass validation to force import |
| `not_found` | Target absent; reload library |
| `unsafe_entry` | Ownership, URL, type, or path check failed; do not guess a repair |
| `in_use` | Deletion/rollback of a new import involves a selected item; select another wallpaper first |
| `selection_unknown` | Selection cannot be parsed reliably; avoid potentially deleting a selected item |
| `busy` | Another Phonto transaction holds the lock; wait for normal completion |
| `catalog_changed` | Catalog changed after planning; reload without overwriting later content |
| `recovery_required` | Latest transaction did not finish normally; inspect and recover that backup |
| `maintenance_required` | Uninstall is pending; inspect its phase and continue cleanup or explicitly recover before commit |
| `backend_unavailable` | Backend unavailable; restore availability before operating |
| `io_error` / `internal_error` | Filesystem or unclassified failure; inspect details and backup state |

Swift also defines local `helper_missing`, `protocol_error`, and `library_refresh_failed`, not a new Rust wire version. Refresh failure cannot turn a committed task into an encoding failure; after recovery, continue only waiting tasks. Unknown errors must not silently become success.

### Maintenance results and confirmation

The new `cleanup`, `uninstall`, and `finalize_uninstall` results contain `status` and `report`. The report has `plan_token:string`, `managed_count:u64`, `managed_bytes:u64`, `backup_bytes:u64`, `legacy_bytes:u64`, `reclaimable_bytes:u64`, `retained_bytes:u64`, `items:array`, `blockers:string[]`, and `cleanup_pending:bool`. Items contain `id`, `kind`, `bytes`, `disposition`, and nullable `reason`. IDs are display/diagnostic identifiers, never caller-supplied deletion paths. Preview returns an opaque token; execution requires `--plan-token` and rechecks it under the operation lock. A changed plan requires another preview. Dry-run creates neither directories nor a lock. Reports may carry optional `orphan_bytes` (older helpers omit it). Item kinds include `orphan_media`, managed files the catalog no longer lists but a matching receipt or byte-equal terminal snapshot proves, and `unpublished_staging`, the staging directory of an import whose helper was killed before its journal existed; `cleanup-orphans.json` covers both. The `adopt` preview uses the same token discipline without a report.

Optional `cleanup` on install/remove/rename/reorder/restore is `{pending:bool, detail:string|null}`. A cleanup error must not change the committed status or start rollback. Restore success returns `restored_id` for request correlation and backup_id:null after cleanup; legacy restore responses correlate through backup_id.

## 3. Sources, edits, and UUIDs

Preserve historical full-length 1× identity. Canonicalize the actual source path and use the UTF-8 bytes of its `to_string_lossy()` representation as the UUID v5 name, with this 16-byte namespace:

```text
70 68 6f 6e 74 6f 77 70 70 72 6f 6a 65 63 74 21
```

Return uppercase hyphenated UUIDs. Frozen example: `/tmp/video.mp4` → `EA714DFC-D75A-588E-AAC4-F79086C50A4E`. This demonstrates path identity without requiring the example file to exist.

`NormalizedEdit` has six fields: `start_us:i64`, `end_us:i64|null`, `speed_num:i32`, `speed_den:i32`, `tidy:bool` (`--tidy-frames`; missing old field means false), and `interpolate_fps:i32|null` (`--interpolate-fps`; only 120/240, forcing tidy=true; missing old field means null).

1. Duration must be finite, positive, and below 9,000,000,000 seconds. Defaults are start=0, end=track duration, speed=1.
2. All parameters are finite, `0 <= start < end <= duration`, and speed is 0.25–2. Multiplying boundaries by 1,000,000 and rounding must still leave start_us < end_us.
3. Store end as null when it equals normalized full length. Round speed to millionths, then reduce to its simplest fraction.
4. `{start_us:0,end_us:null,speed_num:1,speed_den:1,tidy:false,interpolate_fps:null}` returns the source UUID directly. Other edits use the source UUID as namespace and the following key for UUID v5. Append `\0tidy` when tidy=true and then `\0fps{N}` for interpolation, e.g. `\0tidy\0fps240`. Non-normalized, non-interpolated edits keep existing identifiers.

```text
phonto-variant-v1\0{start_us}\0{end_us or full}\0{speed_num}/{speed_den}
```

Here `\0` means one NUL byte, not a backslash followed by zero. Preserve prefix, separators, rounding, and case. Display precision must not replace real parameters. Omit full-length end from probe/install arguments so decimal UI rounding cannot change identity or exceed duration.

Deduplication is by path/edit, not content. Replacing contents at a path retains source identity; identical content at another path gets another ID. Manage imports by ID without locating originals.

Samples determine duration. `probe` scans passthrough samples without decoding; for overstated container duration, such as fragmented MP4 interpreted by AVFoundation as approximately twice as long, use the contiguous sample end. When nominal rate differs by over 10%, use sample-average rate too. Stop at gaps longer than one second so stray samples cannot extend duration.

Frame normalization (`--tidy-frames`) decodes the selection first and discards frames almost identical to the previous retained frame by luma signature, using diagnose rules. Distribute retained frames uniformly across the actual selection span divided by speed. Integer output rates use exact `1/N`; otherwise round each frame to microseconds without cumulative drift. Muxing uses the sample timescale, or an integer multiple reaching at least 600, rather than quantizing every stream to 600.

Interpolation (`--interpolate-fps 120|240`) overlays a uniform target-rate grid on normalized retained frames. Original frames exactly on the grid are encoded unchanged; other slots use VideoToolbox `VTFrameProcessor` + `VTFrameRateConversionConfiguration` in quality-priority mode to generate the required phase between adjacent retained frames. After the last retained frame, interpolate toward **the first retained frame of the selection**, preserving a clean source loop seam. Output duration equals the normalized span.

If normalized rate is within 2% of target, e.g. 236→240, generate no intermediate frames; play retained frames at the target rate with at most 2% speed change. Above target, sample the same grid: integer division such as 240→120 keeps only original grid frames; noninteger cases generate phases. Submit batches of at most eight destination buffers with the appropriate subsequent-reference mode, preserving phase/wraparound rules. The processor accepts only 64-bit half-float RGBA, so imports requiring generated frames decode directly to that format; the encoder converts back to 10-bit 4:2:0. Generated frames inherit source color tags.

Configure encoding for target rate, base-layer rate at half target, and a two-second keyframe interval. Use the architecture's bitrate budget (60 Mbps at 4K). The locally observed Apple 240 fps aerials use 11.5–14.6 Mbps, but their smooth live-action content differs from rain animation that became blurry at 15 Mbps; see 0.5.2. When no generated slots exist, use ordinary NV12 decoding without a conversion processor. Only 120 and 240 fps are accepted: both divide evenly for 120/60 Hz displays, and locally supplied Apple aerials use 240 fps.

## 4. System catalog and ownership

Paths below are relative to the current user's home, resolved by Rust in production. Tests use `Paths::new(temporary_directory)`, never a real home fixture or an overridden HOME.

| Path | Purpose |
| --- | --- |
| `Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json` | Shared Apple/third-party catalog |
| `.../aerials/videos/ID.mov` | Independent Phonto output |
| `.../aerials/thumbnails/ID.png` | Independent Phonto thumbnail |
| `Library/Application Support/com.apple.wallpaper/Store/Index.plist` | Read-only selection state; Phonto never writes it |
| `Library/Application Support/Phonto/operation.lock` | Cooperative lock between Phonto instances |
| `Library/Application Support/Phonto/latest` | Latest transaction ID |
| `Library/Application Support/Phonto/backups/txn-.../` | Transaction snapshots and phase records |
| `Library/Application Support/Phonto/cleanup/` | Marked, retryable cleanup of completed transactions and recognized legacy backups |
| `Library/Application Support/Phonto/setup-backups/` | Recognized legacy setup snapshots; explicit historical cleanup only |
| `Library/Application Support/Phonto/maintenance.json` and `uninstall/` | Version 4 bulk-uninstall state, recovery snapshots, and durable finalization records |
| `Library/Application Support/Phonto/ownership.json` | Version 1 managed IDs and file identities; no original-source paths or media copies |

Fixed category ID: `8C75F1C2-7E7E-4B5C-9C5C-50484F4E544F`; subcategory: `8C75F1C2-7E7E-4B5C-9C5C-535542434154`; display name: Phonto.

Ownership is not determined by name alone. Assets must belong to the fixed category, have valid canonical UUIDs, and have MOV/PNG URLs pointing exactly to expected managed paths for that ID. Reject symlink paths/ancestors, abnormal file types, unknown ownership, and name collisions. Percent-encode URLs by UTF-8 byte, preserving letters, digits, and `/ - . _ ~`.

New entries write `id`, `categories`, `subcategories`, `previewImage`, `accessibilityLabel`, `localizedNameKey`, `includeInShuffle:false`, `pointsOfInterest:{}`, `preferredOrder` (maximum valid owned order + 1, at least 0; 0 when none exists), `shotID:"PHONTO_"+first-eight-ID-characters`, `showInTopLevel:true`, and `url-4K-SDR-240FPS`. That URL key is the system's catalog field name, not a promise to upscale all inputs to 4K/240 fps.

Keep Apple JSON as `serde_json::Value` to preserve unknown fields and other objects. Import/deletion updates the owned category's representative asset/preview; removing its last entry removes the owned category. Rename changes only target `accessibilityLabel` and `localizedNameKey`, not order, category representatives, IDs, paths, or media. Serialization may change formatting: preservation refers to JSON content, not byte-identical successful writes.

Selection parsing recursively reads Desktop, Idle, Displays, Spaces, and nested binary Configuration plists; unknown structures or parse failures mean unknown selection. Each scope stores Desktop and Idle. Selecting an aerial for both wallpaper and screen saver writes both; changing wallpaper alone later updates Desktop while Idle retains its old item. On macOS 27, lock animation uses Desktop and idle screen saving uses Idle, confirmed in local 2026-09-07 logs by configuration hashes. Phonto treats either reference as in-use and identifies the slot in list/error explanations so users know which settings panel to change. It never auto-selects an import. Successful mutations request WallpaperAerialsExtension and WallpaperAgent refresh; failures only log diagnostics. System Settings may still require reopening. Read-only operations, skip, and unchanged renames do not refresh.

## 5. Transactions and recovery

| Transaction | Journal format | Snapshot |
| --- | --- | --- |
| Import, replace, delete | `version:1`, operation omitted | `before.json`, `after.json`, `journal.json`; old/new video and thumbnail as needed |
| Rename | `version:2, operation:"rename"` | Those three JSON files only; no media copies |
| Reorder | `version:3, operation:"reorder"` | Three JSON files; asset_id is the Phonto category ID; no media copies |

Shared fields are `id`, `asset_id`, `remove`, `existed`, `old_exists:[video_preexisted,thumbnail_preexisted]`, and `phase`. v2 requires remove=false, existed=true, old_exists=[false,false]; that array means no media snapshot, not deleted media. New code reads existing v1. Older v1-only binaries reject v2 and cannot restore newer rename transactions.

Resource transactions also write an optional `ownership` receipt with the terminal journal. Each identity is captured immediately after the transaction's own resource write; rollback records the identities it restores. Metadata-only journals omit this field. Older journals without it remain readable, but cannot replace a conflicting existing ownership receipt during historical cleanup. Missing receipts may still be established from validated legacy snapshots. The wire protocol and journal version numbers are unchanged.

When any validated terminal journal records identities for an asset, byte-only legacy snapshots cannot establish a missing receipt for that asset. Both historical cleanup preparation and orphan inspection preserve this rule. Orphan proof carries the terminal identities through to final deletion checks rather than discarding them when it enumerates historical snapshots.

Phases are `prepared`, `applying`, `committed`, `rolling_back`, `rolled_back`, `restored`, and `aborted`. Prepared/applying/rolling_back need recovery; committed establishes success.

Normal sequence: read planned catalog/state → acquire cooperative lock → save old snapshots and generate/validate staged resources in a backup temporary directory → write prepared → publish latest → recheck catalog, resources, required selection → write applying → replace/delete resources individually → recheck → atomically replace catalog → write committed. Encoding/staging failures do not overwrite original resources first.

Write and sync same-directory temporary files, rename, then sync the directory; preserve existing permission rules. This is a per-file transaction, not an instantaneous whole-directory filesystem snapshot. Crash inspection allows each file in applying/rolling_back to match recorded before or after; a third state prevents further overwrite.

v1 import/replace/delete backups independently validate target existence, ownership, journal resource flags, and allowed catalog differences. Only the target asset and known Phonto category repairs may change; preserve nontarget assets/categories/root fields and relative order. Dry-run and every recovery write share these checks. Reject historical abnormal backups that lost unknown fields or changed external subcategories; normal historical category repairs remain compatible.

On failure, roll back only while current state still matches snapshots; otherwise retain the journal and require recovery. A rename encountering an external change before its catalog write may become aborted rather than pretending a failed overwrite needs restoration.

Recovery accepts only the ID referenced by latest. Prepared requires before, committed requires after, and intermediate phases allow recorded before/after. Recheck before every destructive step. Reverting a first import deletes its new entry and therefore requires it to be unselected; rename recovery allows selection. v2 neither checks nor rewrites media snapshots, avoiding overwriting later media changes unrelated to a rename.

The cooperative lock constrains Phonto only. Apple and other tools ignore it, leaving a window between final validation and atomic replacement. Do not claim complete cross-process race elimination. Investigate concurrent catalog writers instead of fixing conflicts with whole-library overwrite.

### Cleanup lifecycle

Committed, restored, rolled_back, and aborted records are disposable only after their terminal journal is durable and their shape and ownership have been validated. Automatic cleanup targets the current transaction, not historical records. It detaches a matching latest pointer before moving the directory into the reserved cleanup namespace. A cleanup ownership record survives partial file deletion and is removed last, allowing retries without a dangling latest pointer. Prepared/applying/rolling_back, unrecognized records, unknown files, and unsafe paths remain retained. Explicit historical cleanup recognizes supported v1/v2/v3 records and the documented legacy setup layout; it never interprets paths inside old snapshots as deletion instructions.

Cleanup records use version 2 and persist the original directory and file identities. File checks compare inode, length, mtime, and ctime; directory checks permit timestamps to change as children are removed while requiring the original name and inode. Records also store the device number for diagnostics, but it is never compared: on macOS `st_dev` is a per-boot mount ordinal that an OS update or a different mount order renumbers without touching any file. Restarted cleanup accepts missing previously removed files, but never adopts a new same-named file or a replacement directory. Name-only v1 cleanup records and unrecognized atomic-write remnants remain retained. Legacy setup recognition requires the known before_app_setting_changes snapshot layout and a validation record affirming original_catalog_preserved.

Before first cleanup of transaction proof, preserve any still-present managed resource in ownership.json. Version 1 maps canonical IDs to optional video/thumbnail identities (inode, length, mtime, and ctime; the device number is written for diagnostics only and never compared, because macOS renumbers `st_dev` across boots). A receipt survives normal backup deletion, enabling safe discovery when the system later loses an asset entry. Existing identity mismatches block deletion and replacement. Proven transaction writes/rollback may update their own receipt; successful deletion forgets absent resources. Receipt persistence failure retains the transaction proof and reports cleanup pending, rather than failing the committed operation. Files lacking both current catalog provenance and historical evidence cannot be safely reconstructed from UUID names.

An existing matching receipt remains authoritative. Replacing a conflicting receipt requires both a matching terminal `ownership` identity and the current transaction's `latest` reference, as well as the existing terminal-snapshot byte checks. A leftover `latest` reference alone never authorizes later identity drift. Missing files remain acceptable for cleanup, while any still-present changed file retains its evidence. Snapshot-proven orphan cleanup persists a receipt before removing media and rechecks each individual file identity immediately before removal; partial failures keep that receipt for a later inspection.

Identity drift after a restore, migration, or metadata change is reported rather than guessed around. `list` marks the entry with `ownership_changed`; deletion and replacement fail with `unsafe_entry` and detail key `backend.detail.ownership_identity_changed`; an uninstall preview carries a blocker naming the asset instead of failing. `adopt-lockscreen-ownership` re-records the current identities only for an entry the catalog still exclusively attributes to Phonto, with regular or absent files at its managed paths, under the operation lock, in a ready state, and with the token of a preview that saw the same catalog entry, receipt, and file identities. Adoption reads no media and no originals.

Swift validates the aggregate of recorded/current ownership byte counts during decoding. Each nullable count must fit the unsigned wire type, and their sum must also fit; inconsistent persisted sizes become a decoding error before the confirmation view formats them.

Orphan cleanup checks references against the unchanged catalog during both preview and execution. A remaining category, subcategory, or other catalog reference retains the media with a blocker. This path does not simulate category repair, since it does not write the catalog. Ordinary deletion and full uninstall retain their separate transaction plans, which commit the corresponding category changes.

Storage & Cleanup also lists orphaned media: files at managed paths whose ID the catalog no longer lists, proven by a receipt that still matches or by bytes equal to a terminal transaction's snapshot. Media referenced by an unfinished journal never counts. Removal repeats every check under the lock (no catalog entry or reference, no selection-store reference, unchanged presence, matching proof, no pending transaction), unlinks orphans before the backups holding their proof, and forgets their receipts. Selected, changed, unproven, or unreadable-selection cases are retained with a reason. A `backups/txn-*` directory without `journal.json` is disposable only in the exact layout of a killed import: `before.json`, `after.json`, staged `new-*` media, the system thumbnail generator's `thumbnail-*` directory, no old-media copies, no unknown files, and no `latest` pointer to it. Re-importing an edit whose files remain at the managed path fails with `backend.detail.orphan_media_present` when Phonto can prove them and `backend.detail.unowned_target_exists` otherwise.

### Bulk uninstall

The version 4 uninstall journal is separate from legacy single-asset journals. A small maintenance marker refers to its one authoritative phase record. The plan contains all verified owned assets, media, and one before/after catalog pair. Before any shared-library write, check available space on the backup volume, copy and sync all existing targets, and revalidate the catalog, resources, and selection. Foreign references, unrecognized Phonto subcategories, unsafe paths, and any selected target block removal.

Before commit, errors retain or restore the recorded state without overwriting later unrelated changes. An interrupted precommit uninstall requires explicit `--recover`; after commit, only continuation/finalization is allowed. Successful media and historical cleanup still retain a small maintenance record until the temporary uninstaller removes the inspected app installation and calls finalize-uninstall-state. That final operation rechecks owned state under the operation lock and removes the lock last. No permanent daemon, privileged service, original media, or shared system database is removed. The cooperative-lock limitation above also applies to uninstall and older independent app copies.

Reference checks cover paths and asset/category/subcategory identifiers in preserved catalog objects. Postcommit continuation does not require an old whole-catalog byte snapshot: it verifies that the removed Phonto targets remain absent and unreferenced, preserving any later unrelated changes. Repeat these checks before reporting completion. The final state step also removes an empty ownership ledger. The uninstall journal and maintenance marker record the transaction directory as `[device, inode]` and each backup or cleanup file as `[device, inode, length, mtime, mtime_nsec, ctime, ctime_nsec]`; recovery, continuation, and final cleanup compare every element except the device number and treat any other shape as a mismatch.

The Swift continuation separately persists handoffCommitted before it may remove manager preferences, the app, or finalize Rust state. Missing/false handoff data authorizes only cleanup of that private temporary helper. All deletion entries are preflighted for immutable/append-only flags; startup errors offer an actual reread/retry loop. The final dialog describes the remaining Finish step, and helper runtime files are cleaned before and after that dialog, before its temporary program is removed. These per-file filesystem operations are not a guarantee against every possible hardware interruption.

## Ordering and v3 recovery boundaries

Reorder requests include every current Phonto ID in canonical uppercase UUID form. Reject duplicates, missing/nonowned/unknown IDs, and unsafe paths. Permute assets only among existing Phonto slots, keeping nonowned entries and indices fixed. By ID, every asset field except preferredOrder remains unchanged; category and designated subcategory change representative-resource fields only.

Return unchanged only when request order equals array order **and** each owned preferredOrder already equals 0..n-1. Pre-0.6.0 all-zero values make System Settings order by ID, so even a matching array request must write normalized order values. Append imports after the last owned slot; replacement preserves slot and order.

v3 requires remove=false, existed=true, old_exists=[false,false], and the Phonto category asset_id. Recovery revalidates permitted differences, accepts latest only, and rejects later unrelated catalog changes. Media changes are outside metadata recovery. v1/v2 binaries cannot restore v3: rolling back the app does not roll back ordering, and v3 backups need helper 0.6.0 or later.

## Loop candidates

A candidate is `{start_seconds,end_seconds,score,frames}`: track-relative half-open range, 0≤start<end≤duration, 0≤score≤1, frames≥2, at most three candidates. Score is heuristic, not a success probability. Candidates are endpoint pairs inside the selection. The whole selection's own seam, including an original complete loop, is scored separately as `selection_seam` using identical output-boundary checks; ≥0.75 is treated as directly loopable. Length limits use source seconds; speed does not change returned coordinates, but speed/normalization/interpolation participate in final-boundary filtering. Returning candidates neither imports nor changes selection; GUI confirmation updates ClipEdit while retaining speed and output settings.

Defaults: minimum two seconds, maximum 180 seconds (GUI caps maximum at selection length). Explicit min/max must be finite with 0<min≤max. Too-short windows return no_match; GUI disables search below two seconds. Nearly static input returns static. Endpoints also pass existing microsecond edit normalization, rejecting rounding that would include out-of-boundary frames. Parsing/analysis failures emit source-only errors without reading a real transaction backup_id.
