# Protocol and Persistence

Contracts for Phonto Native's bundled internal backend and saved state. Users launch `Phonto.app`. Owning sources are [`src/main.rs`](../src/main.rs), Rust [`protocol.rs`](../src/macos_live_lockscreen/protocol.rs), Swift [`BackendContract.swift`](../macos/PhontoApp/Sources/PhontoCore/BackendContract.swift), and [protocol fixtures](../tests/fixtures/protocol). Command compatibility, NDJSON, journal, automation-record and app versions are independent. [Architecture](ARCHITECTURE.md) owns execution/GUI boundaries; [Development](DEVELOPMENT.md) owns maintenance procedures and acceptance.

## 1. Commands and read-only boundaries

The GUI invokes only `Contents/Helpers/phonto`, using argument arrays. `VIDEO` means a local path, `ID` a complete uppercase wallpaper UUID, and `BACKUP` an actual returned `txn-...` ID. Global `--json` is placed last by the GUI.

| Internal backend subcommand and arguments | JSON `command` / successful `status` | Write behavior |
| --- | --- | --- |
| `list-lockscreen-wallpapers` | `list`, no status | Read catalog, file state, selection, latest transaction |
| `upgrade-lockscreen-catalog --dry-run` / `--plan-token TOKEN` | `catalog_upgrade` / `planned`, `upgraded`, `unchanged` | Explicit supported catalog version 1-to-2 or 2-to-3 migration; only the root version changes, without media or selection writes |
| `maintain-lockscreen-resources [ID ...] [--dry-run \| --plan-token TOKEN]` | `resources` / `planned`, `completed`, `unchanged`, `partial` | Explicit protection of complete existing resources and restoration of absent resources from verified protected copies; omitted IDs mean all owned catalog entries |
| `activate-lockscreen-wallpaper ID [--dry-run]` | `activate` / `activated`, `unchanged`, `planned` | Select an existing owned asset in supported Desktop/Idle scopes on all displays and Spaces; no import, catalog edit, or media copy |
| `probe-lockscreen-video VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 60\|120\|240] [--super-resolution MODE] [--quality LEVEL]` | `probe`, no status | Read source and entry existence |
| `install-live-lockscreen VIDEO [--name NAME] [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 60\|120\|240] [--super-resolution MODE] [--quality LEVEL] [--if-exists skip\|replace] [--expected-variant ID] [--source-token TOKEN]` | `install` / `imported`, `updated`, `skipped` | Create, replace, or skip a valid duplicate; internal backend defaults to replace for compatibility, GUI uses skip |
| Import above with `--dry-run` | `install` / `planned`, or `skipped` for a valid skip | No lock, backup, directory creation, encoding, or refresh |
| `remove-lockscreen-wallpaper ID [--dry-run \| --keep-undo]` | `remove` / `removed`, `planned` | Delete an owned entry by ID; no original required |
| `rename-lockscreen-wallpaper ID --name NAME [--dry-run]` | `rename` / `renamed`, `unchanged`, `planned` | Change only two name fields; same name returns unchanged |
| `reorder-lockscreen-wallpapers ID... [--dry-run]` | `reorder` / `reordered`, `unchanged`, `planned` | Complete owned-ID order; catalog order/representative resources only, no media copies |
| `restore-lockscreen-backup BACKUP [--dry-run]` | `restore` / `restored`, `planned` | Inspect or restore the latest retained transaction |
| `adopt-lockscreen-ownership ID --dry-run` / `--plan-token TOKEN` | `adopt` / `planned`, `adopted` | Re-record the current identities of an owned entry's managed files after they drifted from their receipt; preview, then confirm |
| `cleanup-lockscreen-backups --dry-run` / `--plan-token TOKEN` | `cleanup` / `planned`, `cleaned`, `partial` | Inspect or clean completed backups, proven orphaned media, and recognized killed-import staging |
| `uninstall-lockscreen-wallpapers [--recover] --dry-run` / `--plan-token TOKEN` | `uninstall` / `planned`, `uninstalled`, `restored`, `partial` | Bulk wallpaper uninstall or precommit recovery |
| `finalize-uninstall-state --dry-run` / `--plan-token TOKEN` | `finalize_uninstall` / `planned`, `finalized`, `partial` | Final state removal by the temporary uninstaller |
| `diagnose-lockscreen-video VIDEO` | `diagnose`, no status | Read-only decode of source or output; intervals, duplicates, effective rate, HEVC layers |
| `analyze-lockscreen-loop VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 60\|120\|240] [--min-seconds 2 --max-seconds 180]` | `loop_analysis`, no status | Read source and return candidates; neither success nor failure accesses the wallpaper library |
| `check-lockscreen-video VIDEO [--start S --end E --speed R] [--tidy-frames] [--interpolate-fps 60\|120\|240] [--super-resolution MODE] [--quality LEVEL] [--preview-id UUID --source-token TOKEN]` | `check` / `compatible` | Validate a scratch encode. Optional private comparison handoff. No wallpaper reads or writes |
| `install-live-lockscreen VIDEO --verify` | `verify` / `verified` | Compatibility entry for the source path's full-length version; unused by GUI |
| `install-live-lockscreen VIDEO --remove [--dry-run]` | `remove` / `removed`, `planned` | Compatibility entry deriving full-length ID from source path; prefer ID-based management |

`--verify` and compatibility `--remove` reject edits; verify also conflicts with name, dry-run and remove. Empty commands print help; `--json` without a subcommand returns `invalid_input`. `--help` and `--version` retain CLI output. Bare videos, URLs, Linux and continuous desktop playback are outside these entry points. Packaging/help changes do not alter flags, defaults or contracts. `compatible`/`verified` establish resource checks, not observed lock-screen playback.

`skip` revalidates ownership/media and remains zero-write; a corrupt duplicate fails. `probe.exists` means catalog-ID presence only. `probe.output_fps` is interpolation target or source rate × speed; normalized rate/duration become final only after decoding/encoding. Rename requires a nonempty trimmed name; Chinese, whitespace inside names, quotes and leading hyphens are supported. Names need not be unique and never affect IDs.

## 2. Version 1 NDJSON

stdout is UTF-8, one JSON object per line with integer `version:1`. Emit zero or more progress events, exactly one result/error, then nothing. Success requires exit 0; error requires nonzero exit. JSON argument errors are structured; help/version are exceptions.

```json
{"version":1,"type":"progress","stage":"transcoding","fraction":0.5}
{"version":1,"type":"result","command":"install","status":"imported","asset_id":"EA714DFC-D75A-588E-AAC4-F79086C50A4E","backup_id":"txn-example"}
```

IDs above are synthetic. Stages are `preparing|analyzing|transcoding|verifying|thumbnail|committing|refreshing`; fraction is finite 0–1 or null, not an elapsed-time estimate. Diagnostics/timing use best-effort stderr. A disconnected pipe stops reporting, not the transaction. Swift drains both pipes and waits for natural exit even after cancellation or malformed output.

Malformed JSON, wrong version/command, missing required data, duplicate terminal events, events after termination or inconsistent exit status become `protocol_error`; they never authorize child termination. Unknown extra fields support compatible extension. The table specifies complete Rust output; Swift requires GUI-consumed fields and permits omitted unconsumed/nullable fields. Add validation when consuming a new field, preserving the distinction between nullable and required data.

The manager sets `PHONTO_ANALYSIS_CONTROL=stdin-v1` only for `diagnose` and `loop_analysis`. Closing that dedicated writer requests early return between compressed samples, decoded frames or candidate batches. A separate `PHONTO_PREPARATION_CONTROL=stdin-v1` connection is recognized for `check` and a pinned, non-dry-run import with both source and variant tokens. The receiver atomically seals import cancellation before any durable generation or catalog publication. A late signal cannot end a transaction. The GUI still drains both pipes and observes exit. Source-only errors do not attach unrelated backup information.

An ordinary `check` removes all scratch media. Comparison requires a fresh nonzero UUID and matching source token, with a maximum of five output seconds. The helper exclusively renames its private directory to `phonto-sample-<lowercase UUID>` inside the same resolved temporary root. Only `new-video.mov` is handed off. A successful comparison includes the request ID, output plan and up to 4096 increasing frame presentation times in seconds. Swift validates the ticket, count and time bounds. It opens the directory without following links, pins its identity and that of the movie and removes only the matching movie and now-empty folder on release.

### Result fields

| command | Required result fields |
| --- | --- |
| `list` | `items` array, `backend_state`, nullable `backup_id` |
| `catalog_upgrade` | `status`, `report:{plan_token,from_version,to_version,managed_count,changes_required}`, nullable `backup_id` / `reload_warning` |
| `activate` | `status`, `asset_id`, `scope:"all_displays_and_spaces"`, `slots:["desktop","screen_saver"]`, `changed_nodes:u64`, nullable `backup_id` / `reload_warning`, optional `cleanup` |
| `probe` | `input_path`, `duration_seconds`, `nominal_fps`, `width`, `height`, `display_width`, `display_height`, `track_start_seconds`, `normalized_edit`, `output_duration_seconds`, `output_fps`, `source_id`, `variant_id`, `exists` plus optional `source_token`, `super_resolution`, `hdr_format` (`pq`, `hlg` or `static`) and `output` |
| `install` / `remove` / `rename` / `verify` | Corresponding `status`, `asset_id`, nullable `backup_id`; install also has `tidy`, described below |
| `restore` | Corresponding `status`, nullable `backup_id`, optional `restored_id` and `cleanup` |
| `reorder` | Corresponding `status`, `backup_id` (null for unchanged/dry-run); no asset_id |
| `adopt` | Corresponding `status`, `asset_id`, nullable `plan_token` (present only for `planned`), nullable `recorded` and required `current` ownership evidence `{video_bytes, thumbnail_bytes}` with nullable byte counts, and `changed` |
| `diagnose` | `input_path`, `duration_seconds`, `nominal_fps`, `width`, `height`, `display_width`, `display_height`, `frames`, `frame_durations` (ascending `{seconds, count}` array), `irregular_timing`, `duplicate_frames`, `duplicate_ratio`, `effective_fps`, `typical_distance`, `distance_percentiles` (p05/p25/p50/p75/p95), `recommend_tidy`, `temporal_layers` (null for non-HEVC, otherwise `{declared_layers, vps_layers, vcl_counts}`) |
| `loop_analysis` | `input_path`, `duration_seconds` (whole track), `nominal_fps`, `frames` (within selection), `candidates`, `reason` (null for nonempty candidates, otherwise static/no_match), optional/nullable `selection_seam` |
| `check` | `status`, `input_path`, `normalized_edit`, `output_duration_seconds`, `output_fps`, `frames`, `temporal_layers`, `tidy` and optional `output`. Comparison also returns `preview_id` and `preview_times` |

A stale `cleanup` confirmation token returns `catalog_changed` and changes no resources; obtain and review a fresh preview before retrying.

Additional result contracts:

| Field | Meaning / compatibility |
| --- | --- |
| `tidy` on install/check | Null without internal or legacy frame preparation; otherwise `{dropped_frames,output_fps,output_seconds,interpolated_fps,synthesized_frames}`. Interpolation supplies target/rate/duration and generated-frame count; 0 generated means originals only, null means no interpolation. Old helpers omit the two interpolation keys. |
| `selection_seam` | Current selection's 0–1 seam score; null for static/fewer-than-four-frame input, omitted by old helpers. |
| `backend_state` | `ready|recovery_required|maintenance_required|unavailable`. Recovery includes its retained backup ID; maintenance permits only uninstall continuation/precommit recovery. |
| `backup_id` | Null for dry-run/skip/unchanged and after successful terminal cleanup. Legacy successful responses with retained backup IDs remain readable. |

A list item contains `id`, `name`, nullable managed `thumbnail_path`/`video_path`, `resource_state:ready|missing|unsafe`, `selection:selected|not_selected|unknown`, `can_delete`/`delete_block_reason`, and `can_rename`/`rename_block_reason`. Optional `preferred_order` follows the system's order: ascending preferredOrder, then asset-ID string, not JSON array order. Saving an order aligns both representations.

| Additive list field | Contract |
| --- | --- |
| `selection_contexts` | `{slot,scope}[]`, empty when unreferenced. Slots: `desktop|screen_saver|unknown`; scopes: `system_default|all_spaces|space|display|unknown`. Older omission defaults to `[]`. Any reference still means in-use. |
| `ownership_changed` | Older omission defaults to false. Receipt drift blocks deletion with `unsafe_entry` but does not by itself block rename; Confirm Ownership uses the token-bound `adopt` preview/confirm pair. |
| `processing` | Optional/nullable `{version:1\|2,source_duration_seconds,edit:NormalizedEdit}`; stored identically as owned-asset `phontoProcessing`. Validate duration, range, speed, interpolation and the version-specific output recipe; unknown/invalid auxiliary data is omitted without hiding the item or writing repairs. Import alone writes it; rename/reorder/recovery preserve it, skip never backfills, and titles are never parsed/migrated. |
| `storage` | Optional/nullable `{video_bytes:u64,thumbnail_bytes:u64,reclaimable_bytes:u64}`. Values and their sum must fit UInt64; reclaimable ≤ sum. Metadata-only logical lengths, not physical/APFS/compressed allocation. |
| `protection_state` / `can_repair` / `durable_bytes` | Optional protected-copy status (`protected|unprotected|unavailable|unsafe`), safe missing-resource repair eligibility, and logical protected-copy bytes. Older omission disables the new action. `storage` continues to describe deployment files; clients add verified durable bytes for combined storage/deletion totals with overflow checks. |

Managed paths/sizes are returned only after ownership, path, ancestor and regular-file checks. Missing files count as 0 and yield `missing`; two existing zero-length files still list as `ready`. Unsafe/nonregular/unreadable resources hide both paths/storage and yield `unsafe`. No source media or backups are read for this report. Deletion cleans its temporary recovery copies, so reclaimable bytes equal managed video + thumbnail logical size; historical backups are reported separately. A committed deletion with cleanup pending remains successful. Fixtures `list-processing.json`, `list-ownership.json`, `list-storage.json` and legacy `list-ready.json` cover these extensions, including >4 GiB and missing/zero-size cases.

Deletion rejects selected, selection-unknown or unsafe targets. Rename changes no media and is independent of selection/source presence, while still checking catalog ownership, managed paths and transaction state. `can_delete:false` does not imply `can_rename:false`.

`diagnose` uses coarse luma signatures to screen repeat candidates and retains the existing conservative static/sparse-change policy. Actual duplicate counts additionally require full visible NV12/P010 Y/UV equality from the decoding pass; coarse similarity is not deletion authority. `typical_distance` and percentiles remain diagnostic motion estimates. `irregular_timing` reports intervals beyond normal time-base rounding; it is informational and does not alone recommend processing. `recommend_tidy` remains a legacy wire field and is true only when verified removable duplicates exceed 3%; the GUI exposes no standalone tidy action.

The existing optional `reload_warning` is also recognized on committed install, remove, rename, reorder, restore and uninstall results. A saved change remains successful even if requesting system reload failed. Dry runs, skips and unchanged results cannot issue a reload. See `install-reload-warning.json`.

### Error fields and handling

Errors contain `code`, nonempty English diagnostic `message`, nullable `backup_id`, and optional nonempty English `detail`. Never branch on message text. Optional `detail_key` names a localized explanation; `detail_arguments` is an object of named string substitutions, e.g. `{"width":"3840","height":"2160"}`. A present key requires fallback detail; arguments require a key, may be omitted, and may be `{}`. Legacy errors omit both. Unknown keys fall back to detail; technical message chains/stderr remain English. Fixtures `error-localized.json`, `error-localized-arguments.json` and `error-detail.json` cover all forms without changing wire v1.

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
| `cancelled` | Unpublished preparation stopped at a cooperative checkpoint. No committed operation is reported as cancelled. |
| `busy` | Another Phonto transaction holds the lock; wait for normal completion |
| `catalog_changed` | Catalog changed after planning; reload without overwriting later content |
| `recovery_required` | Latest transaction did not finish normally; inspect and recover that backup |
| `maintenance_required` | Uninstall is pending; inspect its phase and continue cleanup or explicitly recover before commit |
| `backend_unavailable` | Backend unavailable; restore availability before operating |
| `catalog_incompatible` | Catalog version or source cannot safely support import/activation; review compatibility and the explicit migration action |
| `io_error` / `internal_error` | Filesystem or unclassified failure; inspect details and backup state |

Swift-local `helper_missing`, `protocol_error` and `library_refresh_failed` do not create a Rust wire version. A read/cleanup failure cannot relabel a committed mutation as an encoding failure; unknown errors never imply success.

### Maintenance results and confirmation

`cleanup`, `uninstall` and `finalize_uninstall` return `status` plus `report`:

- `plan_token:string`; `managed_count`, `managed_bytes`, `backup_bytes`, `legacy_bytes`, `reclaimable_bytes`, `retained_bytes` as u64; `items:array`; `blockers:string[]`; `cleanup_pending:bool`.
- Each item: `id`, `kind`, `bytes`, `disposition`, nullable `reason`. IDs are display identifiers, never caller-supplied deletion paths.
- Optional `orphan_bytes` supports older omission. Kinds include `orphan_media` and `unpublished_staging`; see [Cleanup lifecycle](#cleanup-lifecycle) and `cleanup-orphans.json`.

Preview returns an opaque token; execution requires `--plan-token` and rechecks under `operation.lock`. Changed evidence requires a new preview. Dry-run creates neither directories nor lock. `adopt` uses the same token discipline without a report; nullable recorded/current ownership byte counts and their aggregate must fit the wire type before formatting.

Optional mutation `cleanup` is `{pending:bool,detail:string|null}`. Cleanup failure never rolls back a commit. Restore success correlates through `restored_id` and returns backup_id:null after cleanup; legacy responses correlate through backup_id.

### Protected resources capability and outcome

`list.capabilities.resource_maintenance_v1:true` advertises protected-copy maintenance. `resources` returns `report` with a nonempty `plan_token`, `protect_count`, `repair_count`, `unavailable_count`, `blocked_count`, `durable_bytes`, `completed_count`, optional `failure`, and `items:[{id,name,action,bytes,reason?}]`; actions are `protect|repair|none|unavailable|blocked`. Item bytes describe planned writes, while durable bytes describe protected copies in the scope. Preview is read-only with completed_count zero; confirmation must use the exact reviewed scope and token. The bytes reviewed before media hashing remain the execution baseline. Only the batch’s own committed changes advance it. Blocked items prevent the operation, unavailable items remain preserved, and partial results distinguish earlier committed work from a later failure. Counts, identities, statuses and UInt64 totals are validated on both sides. A postcommit player reload warning is separate from the resource result.

### Activation capability and outcome

`list.capabilities:{"activation_v1":true}` negotiates activation; missing means unsupported regardless of app version. Activation selects one installed, exclusively owned asset without importing, editing the catalog or copying media. `changed_nodes` counts changed Desktop/Idle/linked nodes. Fully unchanged selection preserves original bytes without lock/journal/cleanup/reload; dry-run writes nothing.

`activated` confirms commit. `reload_warning` describes a later player-refresh problem and cannot turn commit into failure. Neither result nor reload proves visible playback. `activation-*` fixtures cover planned, unchanged and committed-with-warning cases.

### Catalog compatibility and upgrade

List adds `catalog_compatibility:{state,local_version,system_version,can_upgrade,detail}`. Versions and detail are nullable. State is `compatible|upgrade_required|unsupported|unknown`; older omission means uninspected, not compatible. `capabilities.catalog_upgrade_v1:true` advertises the explicit migration command. Compatibility describes the catalog version/source checks only, not Apple's current in-memory catalog or visible playback. Transaction `backend_state` and per-item resource/selection facts retain their separate meanings.

Production inspection reads the system aerial extension's bundled catalog and relevant effective catalog-source preferences. Tests inject those inputs. With readable evidence and the default source, the version policy is:

| Local / system version | State | Migration |
| --- | --- | --- |
| 1/1, 2/1, 2/2, 3/3 | `compatible` | None; an upgrade request is zero-write `unchanged` |
| 1/2, 2/3 | `upgrade_required` | Explicit 1-to-2 or 2-to-3 preview and confirmation |
| 1/3, 3/1, 3/2, any version 4 or higher | `unsupported` | None; no chained upgrade or downgrade |

Invalid versions and custom/forced sources remain unsupported; unreadable evidence remains unknown. Import checks precede duplicate-skip and activation checks precede unchanged; mutation-time rechecks detect changed evidence. Inspection, resource maintenance, selection-safe management and recovery remain available under their existing guards.

Only the two explicit transitions above are offered. JSON protocol v1, the command arguments, `catalog_upgrade_v1` capability and report fields are unchanged. Preview carries a nonempty `plan_token` bound to the exact catalog, system catalog and source evidence. An unsupported preview returns `catalog_incompatible`; a stale confirmation returns `catalog_changed` without a migration. `report` versions/count are unsigned integers. `changes_required` is true for `planned`/`upgraded` and false for `unchanged`. Only `upgraded` may carry `reload_warning`; successful migration returns the intentionally retained recovery backup. An unchanged operation creates no lock, backup, directory, or reload.

Migration parses unambiguous JSON and replaces only the root integer version token: `1` with `2`, or `2` with `3`. Every other byte is preserved, including whitespace, unknown numeric spellings, fields and ordering; the shared snapshot validator enforces the exact transformation selected by the transition. Other providers, managed resources, durable references, ownership receipts, and selection are preserved. The migration does not merge newly bundled Apple catalog entries. Future versions require independent inspection; there is no arbitrary target-version flag or automatic adaptation. Postcommit reload or list failures are separate warnings, never evidence that the migration did not commit or that system playback was verified.

## 3. Sources, edits, and UUIDs

`nominal_fps` describes source cadence. For a plain probe, `output_fps` estimates the average using intersecting samples and selection duration including the final hold. With interpolation the requested grid rate is used. `check` reports the actual submitted count divided by the confirmed end of the encoded frame ledger. See `probe-vfr.json`. Timing, temporal-layer configuration and bitrate continue to use the independent encoder plan.

The additional probe fields are additive to protocol v1. Older replies may omit all three. `source_token` is an opaque UUID derived from the open file’s identity. Pending duplicates require both matching file identity and a matching variant ID. The GUI rechecks identity on confirmation and supplies `--source-token` and `--expected-variant` on install. A mismatch is `invalid_input` before skip or mutation. The token is not a persistent asset ID. `super_resolution` contains `available` (supported non-off modes), `model` (`ready`, `download_required`, `downloading` or `unavailable`), `model_width` and `model_height` (one processing tile). `output` contains encoded `width`, `height`, presentation `display_width`, `display_height`, and `bitrate_bps`. A check returns the completed encode plan. The GUI estimate is advisory.

New `MODE` choices depend on the source and Apple model availability. Off preserves the source. The only upscale routes are 1280 × 720 (`quality-3x`), 1920 × 1080 (`quality-2x` or `fast-2x`) and 2560 × 1440 (`quality-1.5x` or `fast-1.5x`) to 3840 × 2160, including transposed rasters. Old `quality-4x` and `fast-4x` values remain readable for identity, display and verified duplicate skips. They cannot request a new encode.

`LEVEL` maps `standard`, `high`, `ultra` and `extreme` to fixed `bitrate_bps` values of 30000000, 60000000, 120000000 and 160000000. Extreme requires a final 3840 × 2160 or 2160 × 3840 raster and a 240 fps encoder rate, after scaling and interpolation or speed adjustment. Other requested outputs reject Extreme. Compare `probe-60.json`, `probe-enhanced.json` and `probe-extreme.json`. The rate is an average target. It is absent from the identity key so previously imported recipes retain their IDs.

A nondefault request adds `output:{super_resolution:MODE,quality:LEVEL}` to the normalized edit. The original `phontoProcessing` v1 shape remains exact for defaults. A nondefault output requires recipe v2. Neither recipe stores a path or source token. Full-length 1× source identity also requires no interpolation, tidying, super resolution or quality override.

For historical full-length 1× identity, canonicalize the actual source path and use UTF-8 bytes of `to_string_lossy()` as the UUID v5 name with namespace:

```text
70 68 6f 6e 74 6f 77 70 70 72 6f 6a 65 63 74 21
```

Return uppercase hyphenated UUIDs. Frozen example: `/tmp/video.mp4` → `EA714DFC-D75A-588E-AAC4-F79086C50A4E`. Identity is path/edit-based: replacing content at the same path retains identity; identical content at another path does not. Imported entries are managed by ID without originals.

`NormalizedEdit` fields: `start_us:i64`, `end_us:i64|null`, `speed_num:i32`, `speed_den:i32`, `tidy:bool`, `interpolate_fps:i32|null`. Old missing tidy defaults false; missing interpolation defaults null. Only 60/120/240 interpolation is accepted and it forces tidy=true.

1. Duration is finite, positive, below 9,000,000,000 seconds. Defaults: start=0, end=track duration, speed=1.
2. Parameters are finite, `0 ≤ start < end ≤ duration`, speed 0.25–2; rounding boundaries to microseconds must still leave start_us < end_us.
3. Full-length end stores null. Round speed to millionths, then reduce the fraction.
4. `{start_us:0,end_us:null,speed_num:1,speed_den:1,tidy:false,interpolate_fps:null}` returns the source UUID. Otherwise use the source UUID as v5 namespace with this key:

```text
phonto-variant-v1\0{start_us}\0{end_us or full}\0{speed_num}/{speed_den}
```

Append `\0tidy` when enabled, then `\0fps{N}` for interpolation. Here `\0` is one NUL byte, not two literal characters. For nondefault values append `\0sr:MODE` then `\0quality:LEVEL`, omitting the suffix for each default. Preserve prefix/separators/rounding/case. Omit full-length end from command arguments so display rounding cannot alter identity or exceed duration.

`probe` scans compressed samples without decoding: use contiguous sample end for overstated container duration, stop at gaps >1 second, and use sample-average rate when nominal differs >10%. Its estimates do not override final encoded checks.

Legacy explicit tidying and internal interpolation preparation merge only verified pixel-identical repeat candidates into the preceding hold. Retained source PTS, selection boundaries and speed are preserved using a 120,000,000-tick time base; positions are computed independently without cumulative rounding. Output FPS without interpolation is the average retained count per output duration, not a promise of CFR. Ordinary GUI imports do not enable this path. The `tidy` field and `--tidy-frames` remain for existing identifiers, records and internal compatibility; enabling interpolation still normalizes its internal preparation flag. Mux at the sample timescale or an integer multiple at least 600. Ordinary encoding obtains one next-frame lookahead beyond the selection when available, while retaining the original output bounds. If decoded duration is missing at true EOF, the validated source end determines the final hold; the preceding interval is not an authoritative tail duration.

Interpolation overlays a complete target-rate grid on the retained source timeline. Grid-aligned originals remain unchanged. Uniform cadence within 2% of target uses original-frame sampling while preserving total duration, rather than globally speeding up the clip. Other safe intervals use quality-priority `VTFrameProcessor`. Large global or regional changes, long holds and unsafe loop seams protect two neighbors on either side. A small, abrupt unidirectional luminance change protects only its own interval so nearby motion remains smooth. These thresholds are conservative heuristics, not a guarantee against every artifact. Wide integer arithmetic protects grid calculations; exact integer decimation must not synthesize because of time-base rounding. For eligible 8-bit SDR sources an aligned leading original can enter compression before the generated positions. Submit at most nine generated buffers through 1080p, eight through UHD, and one for larger rasters. Pressure can further bound that path without dropping any phases. Other signal families keep the legacy batches of at most eight frames and at most eight UHD pictures worth of destinations, with interpolation before compression. Generated frames use RGBA half floats and source color tags before Main10 encoding; no-generated-slot paths use source-aware NV12/P010 without creating a frame processor. During upsampling only, an original may replace an extremely close grid slot within both 1/16 of the output interval and 1/32 of the shorter neighboring source interval. This does not cross protected cuts/holds/seams, remove grid slots or permit local downsampling.

## 4. System catalog and ownership

Paths are relative to the current user's home. Tests use `Paths::new(temporary_directory)` without accessing a real wallpaper library or overriding HOME.

| Path | Purpose |
| --- | --- |
| `Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json` | Shared Apple/third-party catalog |
| `.../aerials/videos/ID.mov` | Independent Phonto output |
| `.../aerials/thumbnails/ID.png` | Independent Phonto thumbnail |
| `Library/Application Support/com.apple.wallpaper/Store/Index.plist` | Read by management; written only by explicit activation or restoration of its validated v5 transaction |
| `Library/Application Support/Phonto/operation.lock` | Cooperative lock between Phonto instances |
| `Library/Application Support/Phonto/latest` | Latest transaction ID |
| `Library/Application Support/Phonto/backups/txn-.../` | Transaction snapshots and phase records |
| `Library/Application Support/Phonto/cleanup/` | Marked, retryable cleanup of completed transactions and recognized legacy backups |
| `Library/Application Support/Phonto/setup-backups/` | Recognized legacy setup snapshots; explicit historical cleanup only |
| `Library/Application Support/Phonto/maintenance.json` and `uninstall/` | Version 4 bulk-uninstall state, recovery snapshots, and durable finalization records |
| `Library/Application Support/Phonto/ownership.json` | Version 1 managed IDs and file identities; no original-source paths or media copies |
| `Library/Application Support/Phonto/managed-media/ID/GENERATION/` | Phonto-owned immutable encoded masters (`video.mov`, `thumbnail.png`, versioned `record.json` with identity/SHA-256 evidence and optional staging-origin proof), separate from system deployment copies |
| `Library/Application Support/Phonto/media-staging/stage-GENERATION/` | Mutable protected-copy staging with durable directory/file identity claims created before media copying; explicit cleanup/uninstall only |
| `Library/Application Support/Phonto/automation/` | Local rule/configuration, runtime checkpoint, process lease, and service-stop records; no media copies |

Fixed category: `8C75F1C2-7E7E-4B5C-9C5C-50484F4E544F`; subcategory: `8C75F1C2-7E7E-4B5C-9C5C-535542434154`; display name: Phonto.

Owned assets must belong to the fixed category, use canonical UUIDs and point MOV/PNG URLs exactly to that ID's expected managed paths. Names alone prove nothing. Reject symlinks/ancestors, abnormal types, unknown ownership and name collisions. URL encoding is UTF-8 byte percent-encoding, preserving letters, digits and `/ - . _ ~`.

New asset fields are `id`, `categories`, `subcategories`, `previewImage`, `accessibilityLabel`, `localizedNameKey`, `includeInShuffle:false`, `pointsOfInterest:{}`, `preferredOrder` (max valid owned order +1, at least 0; 0 if none), `shotID:"PHONTO_"+first-eight-ID-characters`, `showInTopLevel:true`, and `url-4K-SDR-240FPS`. The URL key does not promise upscaling to 4K/240 fps.

Catalog reads are bounded to 32 MiB and selection reads to 16 MiB before decoding. Catalog mutations, including renames, ordering, uninstall and recovery, reject duplicate keys at any depth. A list may show a parseable ambiguous catalog as unavailable for diagnosis with no usable media paths or mutation authority. A live operation lock returns `busy` without creating state during a read. An unlocked pending journal still requires recovery.

Use `serde_json::Value` to preserve unknown Apple fields/objects. Import/deletion repair only the owned representative asset/preview; removing the last owned entry removes its category. Rename changes target `accessibilityLabel`/`localizedNameKey` only. Content preservation does not imply byte-identical JSON formatting after successful serialization.

Selection parsing recursively covers Desktop, Idle, Displays, Spaces and nested binary Configuration plists. Unknown structures/failures mean unknown selection. Desktop drives wallpaper/lock animation; Idle is screen saver. Either reference is in-use, including when later desktop-only selection leaves the old Idle asset. Import never selects itself. Successful mutations request WallpaperAerialsExtension/WallpaperAgent refresh; refresh failure is diagnostic and System Settings may require reopening. Read-only/skip/unchanged operations do not refresh.

## 5. Transactions and recovery

Protected-copy references use owned-asset `phontoDurable:{version:1,generation:UUID}`. A new immutable master is complete and validated before its catalog reference commits. Resource maintenance writes journal v12 `repair` to fill only absent managed files and v7 `protect` to add only that owned reference; legacy v6 and v8 repair remain readable. Repair preserves exact catalog bytes and never changes selection; existing resources and later unrelated changes cannot be overwritten. Ordinary import and replacement publish the corresponding master before committing. Skip remains zero-write. Superseded masters are retained through rollback authority, then cleaned only under verified terminal-transaction or explicit cleanup authority. Deletion and uninstall remove verified masters; a deleted catalog entry is never recreated by repair.

The `managed-media` root is also a format boundary. Installation or rollback below 0.16.0 is refused while it exists, including when empty, because older imports could retain stale master references. The installer preserves all media and does not edit the wallpaper catalog to force compatibility. A future migration must be explicit and separately validated. Pending resource journals block replacement; terminal v6/v7 journals are recognized by compatible 0.16.0+ destinations, while v8 repair journals and their cleanup witnesses require 0.17.0+. Compatibility checks include interrupted cleanup receipts after a journal has been removed.

| Transaction | Journal format | Snapshot |
| --- | --- | --- |
| Import, replace, delete | `version:11`, operation omitted | Before and after catalog, old/new media, original and published identities, exclusive relocation evidence |
| Legacy media | `version:1`, operation omitted | Before and after catalog, old and new media as needed |
| Resource repair | `version:12, operation:"repair"` | Exact catalog and identities, only missing media is staged |
| Protection | `version:7, operation:"protect"` | New master reference on an owned asset |
| Rename | `version:2, operation:"rename"` | Those three JSON files only; no media copies |
| Reorder | `version:3, operation:"reorder"` | Three JSON files; asset_id is the Phonto category ID; no media copies |
| Catalog upgrade | `version:9` for 1-to-2, `version:10` for 2-to-3; `operation:"catalog_upgrade"` | Exact before/after catalog, source evidence and journal; no media copies or selection changes; retained for guarded recovery |
| Activate | `version:5, operation:"activate"` | `before.json` and `after.json` contain exact plist bytes despite their historical filenames; `journal.json` includes catalog/resource evidence, no media copies |

v11 and v12 require 0.21.0 or newer. The shared `repair_identity` record retains `before`, `published` and per-file publication claims. Only v11 has `displaced` authority. It moves originals to `retired-video.mov` or `retired-thumbnail.png` using exclusive renames after validating the original stamp. The relocated identity is checked again. A replacement is published without clobbering a later file. Recovery recognizes the verified gap after displacement, returns an original only to a vacant path and never discards an unproven displaced file. Retained displacement and layer-trial cleanup inventories block downgrades to older readers even after the journal has been removed.

v12 records unchanged present media without copying them. Confirmation verifies the deployed and protected digests under the writer lease, compares pinned file and directory identities during staging and independently hashes each new staged resource. Untouched files must retain their identities throughout. Sparse repairs cannot retire master generations.

Repair v8 and current publication stage `publish-video.mov` / `publish-thumbnail.png` witnesses inside the transaction directory and durably records their inode, birth time, size and modification identity before exclusive publication. While publication is pending, only the recorded inode with unchanged content and an absent witness path can complete recovery; the rename-specific change-time allowance does not apply after the exact published stamp is saved. Later replacements remain protected. Atomic publication requires the transaction and destination to share a filesystem; cross-device publication fails safely. Cleanup retains and inventories the witnesses and their authority through retries.

Shared journal fields: `id`, `asset_id`, `remove`, `existed`, `old_exists:[video_preexisted,thumbnail_preexisted]`, `phase`. v2 requires remove=false, existed=true, old_exists=[false,false] (no media snapshots, not deleted media). Existing v1 remains readable; v1-only binaries reject v2. v3 constraints appear under [Ordering](#ordering-and-v3-recovery-boundaries); bulk uninstall has a separate v4 journal.

Catalog-upgrade v9 and v10 use the Phonto category ID, remove=false, existed=true and old_exists=[false,false]. The persisted journal version selects the permitted transition: v9 authorizes only root version 1-to-2, and v10 only 2-to-3. Recovery and cleanup reject generation/snapshot mismatches through the same validator. Their evidence grants no media, ownership, protection or selection authority. Recovery remains latest-only and rejects later unrelated changes.

App 0.19.4 and newer recognize v9; 0.19.5 and newer recognize v10. Older destinations must reject incompatible retained evidence in both backups and cleanup staging rather than deleting it to permit downgrade. Pending journals of every supported version block app replacement. Intentional retention is distinct from pending cleanup; explicit cleanup still validates the snapshots before removing them. An app rollback package does not bypass these guards, and restoring older catalog bytes does not establish compatibility with the current macOS.

Resource journals may carry terminal `ownership` identities captured immediately after their own writes, including restoration writes. Metadata-only journals omit them. Legacy journals without receipts remain readable but cannot replace conflicting receipts. If any validated terminal journal records identities for an asset, byte-only older snapshots cannot establish its missing receipt; orphan proof retains the stronger terminal identity through deletion.

Phases: `prepared|applying|committed|rolling_back|rolled_back|restored|aborted`. Prepared/applying/rolling_back require recovery; committed establishes success.

Normal import sequence: plan → briefly reserve private staging → encode and validate under its directory lease → reacquire the writer lease and recheck → sync snapshots/staged validated resources → prepared → publish latest → revalidate catalog/resources/required selection → applying → mutate individual resources → revalidate → atomic catalog replace → committed. Staging/encoding failures do not first overwrite existing resources. Atomic publication writes/syncs same-directory temporary files, renames, then syncs the parent while preserving permissions.

Restoration of live state is latest-ID-only. A distinct pre-publication failure can leave a single `prepared` record outside `latest`. The manager surfaces that ID as recovery required and blocks new writes. Explicit dry-run and confirmation validate the snapshots and unchanged before state. Under lock confirmation marks only that record `aborted` and retires its evidence without replacing the previous pointer, rewriting live media, restoring an old catalog or reloading the player. Ambiguous or invalid evidence stays blocked. Prepared requires before; committed requires after; intermediate phases permit recorded before/after per file and the v11 displacement gap described above. Any third state blocks overwrite. Validate target ownership/existence, journal flags and permitted catalog differences on dry-run and before every destructive step. Preserve unrelated root/assets/categories/subcategories and relative order; reject abnormal historical backups that lost unknown data. A first-import rollback also requires the new asset unselected. Rename recovery allows selection and never checks/rewrites media snapshots. A rename blocked before its catalog write can become aborted.

On failure, roll back only while current evidence matches; otherwise retain recovery proof. This is a per-file transaction, not an atomic directory snapshot. `operation.lock` coordinates Phonto only: Apple/other writers leave a final-validation-to-replacement race window, never authority to overwrite a whole library on conflict.

### Deletion undo and local manager data

The optional `remove --keep-undo` policy is mutually exclusive with dry-run. Successful removal returns `backup_id` with a `txn-undo-` prefix and omits `cleanup`. The record is a normal v11 removal journal with a committed phase. An ordinary fresh read exposes the current ID. A new writer retires this opt-in record with the same validated cleanup machinery. Failed retirement leaves inspectable evidence. Only the latest guarded transaction can be restored. Catalog and media recovery are separate from rewriting rules. The default backend removal policy still cleans completed operations.

The manager stores versioned local preferences for favorites, collections and processing presets under `Phonto.libraryPreferences.v1`. Presets using 60 fps or Extreme live in `Phonto.extendedOutputPresets.v1` with their insertion positions. This preserves the original reader and survives edits to favorites and collections on build 69. The two preference records share a 2 MiB budget. Unfinished jobs use `Phonto.pendingImports.v1`. Finish or remove jobs using the new options before downgrading to a manager that cannot decode them. The binary property list carries the source path, confirmation token, variant, name, timing, output options and optional predecessor ID. The preference has a 2 MiB limit. Only explicit resumption can re-probe the files, and changed identities prevent import. No queued replacement can directly delete or overwrite a predecessor. Failed and completed rows drop out of the checkpoint. The manager clears its saved data on committed uninstall.

### Cleanup lifecycle

Protected-copy staging is separate from active generations. Before copying media, `media-staging/stage-GENERATION` records its directory and precreated file identities; an interrupted copy cannot poison an existing wallpaper's active master directory. The existing cleanup v2 machinery handles `durable_staging` and unreferenced `durable_generation` items, with an owner ID and pinned identity evidence. Current catalog, selection and transaction/recovery references are retained and rechecked before deletion. This includes a complete generation published before its import journal, for either a first import or a failed replacement. Unknown staging remains visible for inspection without blocking another asset's targeted cleanup.

Terminal resource cleanup preserves the committed managed-file ownership receipt before retiring older masters. Retirement follows the asset's current generation and pinned transaction evidence, not merely the global latest transaction, so an unrelated later import cannot discard the evidence needed to finish earlier cleanup. The durable record is removed last; already-absent proven files are accepted during retry, while later replacements or unknown files remain protected. Normal deletion also drains its proven staging copies. The format directory remains until complete uninstall or an explicit compatible migration.

Cleanup confirmation uses a reviewed `remove` disposition even for an empty owned directory with zero reclaimable bytes. Terminal committed/restored/rolled_back/aborted records become disposable only after durable journal/shape/ownership validation. Automatic cleanup targets its own transaction. Detach matching `latest`, move into the reserved cleanup namespace, and remove its ownership record last so partial deletion stays retryable. Unfinished/unknown records, unsafe paths and unknown files remain retained. Historical cleanup uses the same supported transaction-journal validators and recognizes the known legacy `before_app_setting_changes` layout with `original_catalog_preserved` validation; snapshot paths are never deletion instructions.

Cleanup v2 records original directory/file identities. Files compare inode, length, mtime and ctime; directories compare original name/inode while allowing child-removal timestamp changes. Device is diagnostic only because macOS renumbers `st_dev` across boots. Previously removed files may remain absent; new same-named files/directories cannot be adopted. Name-only cleanup v1 and unknown atomic-write remnants stay retained.

Before deleting transaction proof, persist any still-present managed resources in ownership.json v1: canonical ID → optional video/thumbnail identities using the same file comparison rules. Matching receipts remain authoritative. Proven transaction/rollback writes may publish their own identities; replacing a conflicting receipt additionally requires matching terminal ownership, that transaction's current `latest` reference, and terminal-snapshot byte checks. `latest` alone never authorizes drift. Legacy snapshots may seed missing receipts only when no stronger terminal identity exists. Missing files are acceptable; changed present files retain proof. Receipt-write failure reports cleanup pending without undoing a commit.

Identity drift is reported as `ownership_changed` / `unsafe_entry` with detail key `backend.detail.ownership_identity_changed`; uninstall preview reports a named blocker. `adopt-lockscreen-ownership` records current identities only when the unchanged catalog exclusively attributes the entry to Phonto, managed files are regular/absent, state is ready, and a preview token binds that catalog entry, receipt and file identities under the lock. It reads neither media nor originals.

Orphan media has no catalog entry and is proven by a matching receipt or byte-equal terminal snapshot, never UUID-shaped filenames or unfinished-journal media. Preview and execution both preserve any catalog/category/subcategory/selection reference. Under the lock, recheck unchanged absence/presence, proof and pending transactions; persist snapshot-derived ownership before the first unlink, then check each file identity immediately before removal. Unlink media before backups holding proof and forget receipts only when resources are absent. Partial failures preserve receipts. Selected, changed, unproven or selection-unreadable cases remain with blockers. Unlike deletion/uninstall, orphan cleanup does not simulate category repair or write the catalog.

An active encoder keeps its staging directory locked through publication. An interrupted private compression trial may leave only a six-character alphanumeric suffix under the `layer-trial-` prefix with `trial.mov`. Unknown entries block removal. On a later cleanup review only an unleased directory matching the exact approved shape is eligible. Journal-less `backups/txn-*` is disposable only in the killed-import staging shape: `before.json`, `after.json`, staged `new-*`, thumbnail-generator `thumbnail-*` directory, no old-media copies/unknown files and no `latest` reference. Reimport into an occupied orphan path fails with `backend.detail.orphan_media_present` when provenance is proven, otherwise `backend.detail.unowned_target_exists`.

### Bulk uninstall

Uninstall v4 has one authoritative phase journal and a small maintenance marker. Its plan binds all owned assets/media and one before/after catalog pair. Before shared-library writes, check backup-volume space, copy/sync all existing targets, then revalidate catalog/resources/selection. Foreign references, unknown Phonto subcategories, unsafe paths or selected targets block removal.

Precommit failure may preserve/restore matching evidence; interrupted precommit work requires explicit `--recover`. After commit only continuation/finalization is allowed. Generations bound to the uninstall journal stay under its identity-checked record-last retirement path, even after a partial unlink. The ordinary orphan scan excludes these generations. Bulk deletion verifies the initial full set, compares bytes for each current target and checks live and backup file identities across the set at every step. Continuation verifies removed targets remain absent/unreferenced, including preserved catalog path/category/subcategory references; it does not require old whole-catalog bytes or overwrite unrelated later changes. Repeat checks before reporting completion.

`finalize-uninstall-state` runs after the temporary helper removes the inspected app. It rechecks state under `operation.lock`, removes an empty ownership ledger, and removes the lock last. Automation must be disabled/unregistered; unrelated services, source media and shared system databases remain outside scope.

Uninstall journal/marker directory identity is `[device,inode]`; backup/cleanup file identity is `[device,inode,length,mtime,mtime_nsec,ctime,ctime_nsec]`. Compare every element except device and reject other shapes. Swift separately persists `handoffCommitted` before manager preferences, app removal or Rust finalization; missing/false handoff authorizes only private temporary-helper cleanup. Immutable/append-only entries block preflight. Startup failure supports reread/retry, and helper runtime cleanup surrounds its final Finish dialog before deleting its temporary executable. Per-file operations cannot guarantee recovery from every hardware interruption.

### Explicit selection and v5 recovery

Activation requires canonical/exclusively owned ID and references, two nonempty managed resources, matching ownership identities and readable selection. Resource presence is rechecked inside the transaction; definite missing-resource failures use `not_found` so automatic switching can inspect and repair its target. Uncertain writes remain recovery-required and are not replayed. Supported scope is all displays/Spaces, Desktop+Idle together; linked containers stay linked. Recognized single-choice aerial/image providers may change to the target. Reject enabled shuffle, multiple choices, unknown providers, mixed/unknown linked layouts, hidden selection records (including choice metadata/decoded configuration) and unsupported structures as a whole.

The transform preserves unrelated plist/configuration fields: change provider/assetID, update existing selectedID, clear old Files references, and update existing LastSet/LastUse in changed slots. It does not touch entries.json, media, sources or ownership ledger; no other management command gains selection authority.

V5 binds exact catalog text, activation timestamp and target resource identities. Under the lock recheck that evidence/exact selection bytes, journal before/after plist bytes, atomically publish after and commit. Restoration revalidates the permitted transform, unchanged catalog/resources and current selection matching allowed before/after; later unrelated selection changes block restoration. Terminal cleanup removes only this journal. Postcommit player reload is a separate warning; fixtures suppress it. Downgrade rules appear below and never delete proof merely to accept an older app.

## Automation persistence

The application build manifest records the signing mode (`development` or `adhoc`) from 0.23.1 onward. This is build provenance only. Neither the NDJSON protocol nor any automation record, wallpaper or journal schema changes. Older verified ad hoc bundles can omit the mode. The local certificate selector is never an automation preference.

| Records | Version / dates | Owner and concurrency |
| --- | --- | --- |
| `automation/rules.json` | v6; Unix milliseconds | GUI; independent revision and `rules.lock` |
| `automation/runtime.json` | v4; Unix milliseconds | Agent; independent revision and `runtime.lock` |
| `agent-session.json`, `control-stop.json`, `control-stopped.json`, `service-state.json` | v1; Swift Date seconds since 2001 | Process/session-bound service control |
| `manual-request.json` | v2; Swift Date seconds since 2001 | Exact owner/nonce and purpose, serialized by `manual.lock`; v1 reads as location authorization |
| `manual-ready.json`, `manual-completed.json` | v1; Swift Date seconds since 2001 | Bound to the request and agent session |
| Authorization/probe JSON | v2; Swift Date seconds since 2001 | Separate request-bound private directory; report dates use Unix milliseconds |

Rules/runtime saves compare expected revisions, reject symlinks/nonregular files, sync temporary bytes and atomically replace. Decoding supported older versions migrates only in memory; the next explicit owner save emits current format. Unknown versions block. Backend NDJSON v1 and activation journal v5 do not change.

| Legacy read | In-memory defaults |
| --- | --- |
| Rules v1 | Wrap `rules` in `Default`, UUID `AD7EE957-9BA4-5B01-8C2A-50484F4E544F`, and make it active |
| Rules v1/v2 | Automatic location false |
| Rules v1/v2/v3 | No alignment request |
| Rules v1–v4 | Ignore former rule `enabled` fields; every retained rule participates. No read-time write or alignment request. |
| Rules v1–v5 | Daily and appearance rules retain their values and bytes on read; an explicit save writes v6. Retired `solar(event, offsetMinutes)` triggers are rejected, never converted to an altitude rule. |
| Runtime v1 | Empty location, consumed solar IDs and handled-manual state |
| Runtime v1/v2 | No alignment result |
| Runtime v1–v3 | No resource-recovery pause; the next explicit runtime save writes v4 |

Rules fields: `version`, `revision:UInt64`, `globalEnabled`, `activatedAt`, optional shared `location`, `autoUpdateLocation`, ordered `presets`, required nullable `activePresetID` (v2+), optional `alignmentRequest`. Presets contain `id`, trimmed name (1–80 characters, ≤512 UTF-8 bytes) and ordered rules; at most 32 presets / 128 rules each. IDs are unique; rule IDs are unique across presets. Rules bind id/trigger/managed targetID/activatedAt; there is no per-rule enablement field or runtime filter; targets normalize to uppercase UUIDs, never source paths. Deleting the active preset leaves null rather than selecting another. Shared location carries latitude/longitude/timeZoneIdentifier/label and optional capturedAt/source (`manual|oneTime`); missing legacy evidence is not invented. Preset and manual-location draft saves update disjoint fields under their captured revision. Explicit location toggles, Locate and setup/retry commit only location policy/evidence under a captured revision without creating a draft. Manual coordinate Save selects fixed mode; Cancel writes nothing. Formats remain rules v6/runtime v4.

Solar rules use `{"solarAltitude":{"degrees":Double,"direction":"rising"|"falling"}}`. Degrees are finite geometric solar altitude in −90…+90, without a weather or atmospheric-refraction correction. Each rule follows the selected altitude crossing and direction on successive local calendar days. A day with no crossing produces no occurrence. New solar-altitude triggers require rules v6; mislabelled older documents and unknown directions are rejected. Sunrise/sunset calculations remain read-only visual markers, not an alternative stored trigger or implicit migration path.

`alignmentRequest` is `{id:UUID,presetID:UUID,requestedAt:Date,resumesResourcePause?:Bool}`. Use/enable and relevant explicit active-rule/location saves create it atomically with configuration. Only explicit use/enable/resume actions set `resumesResourcePause:true`; routine rule/location saves do not release a recovery pause. Disabled/no-matching-active configuration clears it. Ordinary revisions, legacy reads and runtime fixes never manufacture intent. Initial resolution is separate from future event baselines; its policy is specified in [Architecture](ARCHITECTURE.md#7-automatic-switching-candidate).

Runtime fields: `version`, `revision`, `lastCheckedAt`, `observedAppearance`, `lastSeenDocumentRevision`, `deferredOccurrence`, `pendingOccurrence`, `recentResults`, `updatedAt`, `failureMessage`, `failureAt`, `locationState`, `consumedSolarIDs`, `handledManualRequestID`, optional `alignment`. Keep at most 20 recent results and 512 consumed solar IDs. Alignment fields are `requestID`, `presetID`, `phase`, `updatedAt`, optional `waitingReason`, `ruleID`, `targetID`, `message`. Phases: `requested|waiting|applying|applied|unchanged|failed|uncertain`; last four are terminal. Waiting reasons: `location|condition|busy`, allowed only in waiting phase. Occurrences may include `alignmentRequestID`, giving explicit reactivation an identity independent of historical scheduled occurrences.

Persist pending before a write. Restart with unresolved pending records uncertainty, not retry. Only unstarted busy work is deferred; changed configuration/baselines or superseding intent invalidates it and execution rechecks freshness. Fulfilled alignment stays terminal across restart/GPS updates. Manual system selection remains until a later scheduled event or explicit request.

Runtime v4 adds optional `resourceRecovery:{phase:repairing|paused,targetID,alignmentRequestID?,updatedAt,message?}`. Repairing requires matching pending work; paused requires a bounded nonempty diagnostic. An enabled selection may preview and confirm resources for exactly its missing target, then re-list and revalidate intent before activation. A transient busy/stale plan defers a fresh attempt. Unavailable/changed masters or failed/uncertain recovery pause scheduling durably without deleting rules or silently selecting another target. Restart during repair records uncertainty and pauses; ordinary restart, timers, refresh, location changes and manual-library completion cannot clear it. Explicit resume creates a fresh alignment request, and stop/disable still drains every started writer before exit.

Optional `lastResourceRepair:{occurrenceID,completedAt,reloadWarning?}` records the latest successful resource repair independently of activation. It bounds each occurrence to one successful repair across Busy deferral and restart and carries a postcommit player-refresh warning into the terminal selection result. A definite activation resource failure may perform one fresh read and, if no repair has been used and the target is verifiably recoverable, one repair/activation retry. Uncertain activation is never replayed; failure after a successful repair pauses instead of repeatedly copying files under disk pressure.

Store baselines advance on initial/global enable/preset change and on new/changed rules. Name-only/unchanged/reordered rules retain theirs. Changing an altitude or direction advances that rule's baseline. Location changes affecting calculation/fallback eligibility advance solar baselines across presets; metadata-only saved-location refresh does not. Alignment never backdates these markers. Daily/solar use the Mac time zone; daily DST gaps use the next valid instant and repeated times the first instance. Solar crossings are absolute instants within the real local calendar-day interval, including 23/25-hour days. Searches are bounded through one annual cycle (370 days); days without a crossing are skipped rather than assigned a guessed clock time. Equal timestamps use saved rule order. Consumed solar IDs bind rule, activation baseline, local date and `altitude-rising` or `altitude-falling` to prevent replay after coordinate refinements. They do not depend on a rounded calculated timestamp; editing the altitude establishes a new baseline instead.

`locationState` owns status, automatic fix (coordinates/timestamp/accuracy/systemTimeZoneID), requestedAt/lastAttemptAt/failureMessage, solarContext and solarContextBaseline. Automatic acquisition requires global enable + saved autoUpdateLocation + a solar rule in the current preset. Normal retry is hourly; system-event/time-zone retries coalesce to one minute; native acquisition times out after 30 seconds. Valid fresh fixes are ≤5 minutes old (≤30 seconds future tolerance), accuracy 0…10,000 m, and current-zone. A current-zone fix remains cached up to 24 hours. An explicitly acquired saved `oneTime` sample with known time/current zone and the same age bound is usable immediately, including before an agent checkpoint exists, and takes precedence over an older valid automatic fix. A newer/equal automatic fix keeps priority. Legacy `manual` fallback evidence remains eligible only after denied/failed/unavailable acquisition when no usable automatic fix exists. Fixed/manual mode uses its valid current-zone saved position without automatic-cache expiry. Missing location pauses only solar rules; no weather/geocoding/external time-zone request occurs. A ≥10 km or time-zone context change advances the solar context baseline; first automatic acquisition does not invent missed events.

`agent.lock` enforces one production helper. App identity pins parent/backend/helper and optional helperInfoSHA256; old bare-helper sessions omit that metadata field. Before 0.12.1 the executable is `Contents/Helpers/PhontoAutomationAgent`; from 0.12.1 it is `Contents/Helpers/PhontoAutomationAgent.app/Contents/MacOS/PhontoAutomationAgent`. Reject mixed layouts and never substitute parent Bundle.main for helper location identity. Session v1 adds optional `process` (PID, UID, birth time, executable path): old sessions remain readable for stop/recovery but cannot prove new startup. Publish only after runtime setup, and verify current process plus full installation rather than PID existence/registration alone. Stop acknowledgment binds request and pinned session after natural writer completion; unregistration and verified exit follow.

Manual requests v2 require `purpose:locationAuthorization|libraryMutation`; unknown versions/purposes block. Publish nonce/owner request; the agent drains started work and acknowledges readiness. The owner completes only after its writes and coordinated cleanup drain. Location authorization retains future-only resumption and one saved-policy location retry; library mutation retains the event baseline/deferred work/appearance observation and location retry time, so missed events catch up normally without forcing GPS. Completion is consumed once. It copies no draft coordinates and creates no alignment. Orphan/uncertain ownership blocks; lease release is not completion.

Linked-wallpaper deletion reviews an exact optional rules snapshot, then holds a rules transaction lease across fresh library validation, saving all chosen rule removals/replacements and the naturally drained Rust removal. No other rules writer/registration/stop publication can interleave. Cancellation cannot release the lease early. Empty presets remain; an emptied current preset saves globalEnabled=false and clears alignment before helper shutdown after lease release. Other active rule changes request alignment; inactive-only resolutions do not. A definite failure may restore the checked rules while the lease still matches and a new listing confirms the same usable target. Uncertain outcomes and conflicting settings retain the safer saved resolutions and require fresh review. The shared current-format fixtures are under `tests/fixtures/protocol/automation/`.

Complete uninstall requires disabled/stopped automation, actual SMAppService inspection, no held operation/agent/rules/runtime/manual leases, and bound state identities. New rule writes, registration and manual-request publication check maintenance while holding the same rules admission lease. Uninstall holds that lease until its marker is durable, including when automation state did not exist initially. Stop/drain/completion paths remain usable; a manual request releases the admission lease before waiting for the agent. State-retirement/uninstall readers recognize rules v1–v6 and runtime v1–v4, including known temporary records; manual requests support v1/v2 and other controls remain v1. Shared compatibility fixture expectations exercise the app models, installer retirement decisions and Rust uninstall readers; each implementation retains its own domain validation. Installer compatibility is:

| Destination app | Maximum rules/runtime | Additional retirement/blocking rules |
| --- | --- | --- |
| Before 0.11.0 | No automation | Retire automation directory; all v5 journals block downgrade |
| 0.11.0 | v1 / v1 | Presets v2+ or manual-barrier state require retirement |
| 0.11.1 | v2 / v1 | Rules v3+, runtime v2+ or manual-barrier state require retirement |
| 0.12.0–0.12.1 | v3 / v2 | Retire if globalEnabled or autoUpdateLocation is true |
| 0.12.2–0.12.3 | v3 / v2 | Rules v4/runtime v3 require retirement |
| 0.13.x | v4 / v3 | Rules v5 or manual request v2 require retirement |
| 0.14.x | v5 / v3 | Rules v6 requires whole-directory retirement; manual request v2 supported |
| 0.15.0–0.15.2 | v6 / v3 | Solar-altitude rules supported; runtime v4 requires retirement; protected media blocks downgrade |
| 0.16.0 | v6 / v4 | Protected media and v6/v7 resource journals; v8 repair and cleanup witnesses block downgrade |
| 0.17.0–0.20.0 | v6 / v4 | v8 recoverable repair publication; current runtime accepted by uninstall; unfinished uninstall blocks replacement |

For 0.21.0 and later, rules v6 and runtime v4 remain current. Journal v11 and v12 are recognized by their exact operation. Pending journals still block replacement.

Manual request v2 requires whole-directory retirement for every pre-0.14.0 destination, including when rules are absent. The enabled/auto-location retirement rule applies to every pre-0.12.2 destination. Any incompatible recognized record retires the entire directory, preserving inactive presets and bytes in a hash-bound installation receipt; compatible older-format bytes remain unchanged. Failed replacement restores it. App rollback neither changes wallpaper selection nor re-enables retired rules or revokes OS grants. 0.11.0+ destinations can retain recognized terminal v5 journals, but unfinished/newer journals still block. A complete `retired_automation` receipt (version, ID, `automation-state` path, SHA256) protects that receipt directory even when nonlatest; unknown/changed evidence blocks cleanup. Only explicit user disposal releases this retained backup.

### Location authorization and diagnostic records

The diagnostic job `local.frank.phonto.manager.location-probe` runs the nested helper with `--location-probe`, without KeepAlive. Its private user-temporary directory holds `probe.lock`, authorization/probe ticket-consumed-result records, `started.json`, optional private `authorization-fix.json` and `cancelled.json`. New JSON is v2; known v1 is eligible only for explicit owned cleanup, not proof of new authorization/startup.

Authorization tickets bind nonce, UID, exact parent/helper identity, manager PID/birth and a 360-second lifetime. Publication holds operation.lock + production agent.lock and rejects maintenance. Production rechecks retained authorization/probe state under agent.lock before publishing its session. LaunchServices opens `--location-authorize REQUEST_ID`; the helper consumes the ticket under lease, verifies the producer, waits for real foreground activation, then uses separate consent/acquisition deadlines. Cancellation writes its matching record and waits for natural exit. Authorization/probe modes never read production rules or construct production runtime/backend.

For the diagnostic path, after authorization exits the manager verifies its result, registers the probe and waits for matching `started.json` before exiting normally. Startup binds request/UID/installation/helper bundle/process/start time and is published under the probe lease. Unconsumed pre-entry failure permits bounded start/rebind recovery; consumed tickets cannot replay. The five-minute probe ticket binds both exact foreground producers, waits for their exit using wall-clock and monotonic deadlines, revalidates installation, then acquires without prompting.

Authorization results include helper identity, authorization, usable-fix flag, request/sample/completion times and accuracy/age. Background results separately include `managerExited`, `authorizationHelperExited`, `usableFix`, `newSample`, times, app/build/source/helper/PID and bounded reason. A recent cache can be usable without being a new sample. Reports omit coordinates/place names/target wallpapers. Persisted dates remain Swift reference-epoch seconds; manager reports use Unix milliseconds.

Manager flags are `--location-probe-request`, `--location-probe-report`, `--location-probe-cleanup`; ordinary startup never registers the diagnostic. Cleanup waits boundedly for natural lease release, then holds the lease across owned unregistration/removal; foreign/changed evidence is preserved. Even a missing directory requires verified exit of the known authorization helper. Retained evidence blocks build/install/uninstall without a loaded job; uninstall continuation independently rechecks liveness/evidence before clearing preferences/app state.

Inline setup never registers the diagnostic probe. Cleanup binds the exact service-owned ticket and operation intent; cancellation invalidates late callbacks and prevents configuration writes. The private authorization fix binds position/accuracy/system zone/sample time to nonce/UID/installation; only its owning service may read it as transient evidence before cleanup. It is absent from diagnostic output and is never copied by the GUI into runtime. After cleanup/restoration succeeds, the explicit automatic-location control commits opt-in and any verified fresh sample under the captured rules revision. A completed permission grant without a fresh sample may persist opt-in while preserving the saved position. The explicit location commit owns any relevant alignment request.

## Ordering and v3 recovery boundaries

Reorder requires every current owned canonical uppercase UUID exactly once. Reject duplicate/missing/nonowned/unknown IDs and unsafe paths. Permute only existing Phonto array slots, keeping nonowned entries/indices fixed; per-asset fields except preferredOrder stay unchanged. Category/designated subcategory may change only representative-resource fields.

Unchanged requires both requested array order and preferredOrder values 0..n−1. Legacy all-zero values sort by ID in System Settings and require normalization even when array order matches. New imports append after the last owned slot; replacement preserves slot/order.

v3 requires remove=false, existed=true, old_exists=[false,false], and category asset_id. Latest-only recovery revalidates allowed differences and rejects unrelated later catalog changes; media lies outside this metadata recovery. Helpers before 0.6.0 cannot restore v3; app rollback does not restore ordering.

## Loop candidates

Candidate: `{start_seconds,end_seconds,score,frames}` with track-relative half-open range, `0≤start<end≤duration`, `0≤score≤1`, frames≥2, at most three candidates. Score is heuristic, not probability. Candidates lie inside the selection; its own seam is scored separately with identical output-boundary checks as selection_seam, where ≥0.75 means directly loopable. Source-second limits do not change with speed, though speed/tidy/interpolation affect final-boundary filtering. Confirmation changes ClipEdit range while preserving output settings; analysis itself imports/selects nothing.

Default min/max: 2/180 seconds, GUI maximum capped to selection length. Explicit limits must be finite, `0<min≤max`. Short windows return `no_match` (GUI disables search below 2 seconds); nearly static input returns `static`. Endpoints pass microsecond normalization without admitting out-of-range frames. Parse/analysis errors are source-only and never read a real transaction backup_id.
