# Phonto Native

**English** | [简体中文](README.zh-CN.md)

A native macOS video wallpaper manager maintained by [Frankw618](https://github.com/Frankw618), derived from [museslabs/phonto](https://github.com/museslabs/phonto).

Phonto imports local videos into **System Settings → Wallpaper → Phonto**. Apple's native aerial player handles lock-screen playback and the still frame after unlocking. The manager can quit after importing.

## Features

- Native preview, time-range trimming, and 0.25–2× speed adjustment.
- Read-only frame analysis and 120/240 fps interpolation with conservative motion protection.
- Optional Apple video super resolution, alone or with interpolation, and three HEVC quality levels in the local build.
- Source-aware 8/10-bit processing with declared color information.
- Loop suggestions that change the selection only after confirmation.
- Sequential imports, duplicate detection, renaming, deletion, and ordering synchronized with System Settings.
- Managed storage details, transaction recovery, cleanup, and complete uninstall of verified Phonto-owned data.

## Automatic Switching — local candidate

The local **0.22.1 candidate** includes super resolution, adjustable encoding quality, Automatic Switching, protected copies, and catalog compatibility checks. The public **0.10.2** download below does not. Exact local build and validation details are recorded in the [development guide](docs/DEVELOPMENT.md#automation-deployment-and-acceptance).

Open **Automatic Switching** in the sidebar. **+** creates a preset; **Edit** changes its name and rules; **Delete** sits beside Edit and asks for confirmation.

- **Use Preset**, beside the preset name, selects the wallpaper appropriate now, then follows later triggers. With switching off, **Use and Enable Automatic Switching** also starts the service. Turning on the master switch aligns the current preset once.
- Every rule in the selected preset participates; remove rules you no longer need. Rules select an imported wallpaper on entry to Light/Dark Mode, at a daily time, or at a selected solar daylight level. Initial alignment chooses the most recent timed event, including the previous day; current appearance is the fallback when no timed event is available. Ties use rule order.
- Choose Solar daylight on a colored **15-minute** timeline showing the selected time and sunrise, solar noon and sunset markers. The colors come from an offline clear-sky atmospheric reference. The saved solar altitude and rising/falling direction are recalculated each day locally; the selected clock time changes with the seasons, and a day with no matching crossing has no event. The colors indicate modeled daylight, not live weather.
- Shared **Auto-update Location**, **Locate** and **Enter Manually…** controls sit beside the switch/status, with one location summary; narrow windows stack them. Location toggles and successful acquisition/retry take effect immediately. Only manual coordinates use **Save/Cancel**; saving them selects a fixed location and turns automatic updates off. Opening the page requests no location. Updates run while enabled Solar rules need them; a temporary sampling failure preserves the saved opt-in and the latest valid position.
- **Current** marks the selected preset even while paused: gray when paused or not yet confirmed running, green when running is verified. Only one preset is selected. Creating, renaming, or editing an inactive preset does not use it. Saving active rules or a relevant location change aligns once; deleting the active preset stops switching and chooses no replacement. There are no per-rule Apply Now buttons.
- The enabled helper continues after the manager quits. Disabling drains current work and stops the helper. Manual wallpaper choices remain until another trigger or explicit preset alignment. Times follow the Mac; solar calculations are offline, and unavailable location pauses only solar rules.
- Before a scheduled or explicitly requested switch, a missing target can be restored from its verified recovery copy. If that copy is unavailable, changed, or cannot be restored, switching pauses with a visible error and keeps the rules. Fix the wallpaper, then choose **Resume Automatic Switching**; ordinary refresh or restart does not silently retry. Each occurrence has a bounded recovery attempt, and later user edits or disable requests prevent an obsolete activation.

Deleting a wallpaper lists every preset/rule that uses it. In the same confirmation, remove each linked rule or choose its replacement. Empty presets are retained; emptying the current preset turns switching off and stops its helper. Cancel saves nothing. If a definite removal failure leaves the same usable target, Phonto attempts to restore the reviewed rules. If the outcome is uncertain, the dialog reports which changes were saved.

Preset activation updates supported Desktop/Lock Screen and Screen Saver scopes together across displays and Spaces; unsupported selection layouts are refused.

## Requirements

Apple Silicon, with a macOS 26 deployment target. Intel and macOS 26 operation have not been validated. Builds are ad-hoc signed and not notarized.

The system wallpaper catalog is not a stable third-party import API; compatibility needs verification after macOS updates. Previews and automated tests do not prove lock-screen, sleep/wake, or restart playback. See [acceptance limits](docs/DEVELOPMENT.md#4-test-and-acceptance-layers). Native random rotation is not enabled.

The local candidate reports when macOS requires a newer wallpaper catalog, with expandable version and reason details. **Repair Compatibility** reviews the supported catalog version 1-to-2 or 2-to-3 migration before changing it, preserving existing wallpapers, other providers, and system selection. The 2-to-3 repair addresses the catalog mismatch observed on macOS 27.3 beta. Unsupported combinations or custom catalog sources require inspection; Phonto does not automatically adapt to future versions or chain migrations. Selection badges describe saved system configuration, not observed playback. Opening or refreshing Phonto never migrates the catalog.

## Installation

[Download 0.10.2](https://github.com/Frankw618/phonto-native/releases/tag/v0.10.2) · [Releases](https://github.com/Frankw618/phonto-native/releases) · [Issues](https://github.com/Frankw618/phonto-native/issues)

1. Download and open the Apple Silicon DMG.
2. Drag `Phonto.app` onto its Applications shortcut, eject the image, and launch from Applications. Before replacing an existing app, disable automatic switching if present and quit normally.
3. If macOS blocks the unnotarized app, verify its source and follow [Apple's instructions](https://support.apple.com/102445) in System Settings → Privacy & Security. Keep system-wide security checks enabled.

The DMG contains the app and Applications shortcut. Source, checksums and manifests are separate downloads, unnecessary for manual installation. Licenses and acknowledgments remain inside the app.

## Usage

Launch `Phonto.app`; its bundled helper is an internal backend, not a required terminal workflow. The UI uses Simplified Chinese when it is the computer's first preferred language and U.S. English otherwise. Restart after changing that preference; there is no in-app language setting.

1. Use **Add Videos**, Command-O, or drag and drop.
2. Set the name and selection. **Trim Video** opens native trimming; **Exact Times** accepts seconds. The player's speed menu controls both editing preview and imported output.
3. Optionally use **Analyze Frames**, **Interpolation**, or **Find Loops**. Confirm a loop with **Use This Selection**. Ordinary imports retain original frame timing. Interpolation internally checks exact repeated images and preserves holds; abrupt or large local changes use original frames instead of distorted motion synthesis.
4. Confirm import, then choose the item in System Settings → Wallpaper → Phonto. Screen Saver may need a separate selection.

### Video output in the local build

- Choose **Compare Output** from the editor to render up to three or five seconds at the selected speed, resolution, interpolation and quality. Adjust the starting point, drag the split line, compare side by side, zoom and pan, or step through the encoded frames. Render a second recipe over the same interval to compare it against the first. **Use Settings** updates the draft only. No sample enters the wallpaper catalog.
- **Output Presets** saves interpolation, scale and quality. **Apply to All Videos…** validates every open draft before applying the same settings. Names, trims and speeds stay independent.
- For an existing item, choose **More Actions → Reprocess from Original…** and select the original file. Check the scene and saved trim before importing. Missing recipes use editor defaults. A new output gets a separate ID. Preview it from the queue and keep both, or explicitly review **Replace Previous Version…** to take the previous position, favorite, collections and linked rules. Switch away from a selected predecessor first. An unchanged recipe for the same source reuses its existing identity.
- A short high-contrast flash uses the preceding picture until the actual change. Moving edges with comparable entering and leaving areas retain interpolation. The tiled scaler uses smooth overlapping edges. For declared HDR, Phonto checks 10-bit output and matching declared color and static HDR fields. Dynamic HDR behavior depends on system support.

**Super resolution** defaults to Off. Choose a supported multiplier to enhance the picture before optional 120/240 fps interpolation. For 4K output, choose 3× for 720p, 2× for 1080p or 1.5× for 1440p. The regular player shows the source. **Compare Output** opens a separately rendered sample. The editor shows output dimensions, estimated average frame rate, target bitrate, per-movie size, the total including the recovery copy and estimated peak space during import. For variable frame rates the source summary distinguishes nominal cadence and average fps. The queue rechecks the actual selection.

On this Mac, Phonto checks the encoder with a short synthetic pattern for eligible 720p, 1080p and 1440p output. This avoids repeating expensive processing when offline encoding emits only one temporal layer. Short plain clips skip this check. During interpolation, a dense pattern of fine edges keeps the original encoder order. Resolution, precision and quality settings stay fixed. For eligible 8-bit SDR input an original frame can start encoding while the next pictures are being generated. At 1080p the nine intermediate frames from 24 to 240 fps fit in one conversion request. HDR, wide-color, full-range and higher or unknown depth retain their existing order and batch limits. Memory pressure trims idle buffers and thumbnails. It never lowers the chosen quality.

**Cancel Analysis** stops a read-only scan at a processing checkpoint. In the import queue, drag waiting jobs to reorder, pause the next job or cancel one job before the library commit. Estimated time appears once the main encoding pass has stable progress. A started transaction always finishes safely. Confirmed unfinished imports keep their local paths and settings on this Mac until completion or removal. After an interruption, the queue opens paused. Choose **Check and Continue** to revalidate the sources and resume. In the queue, **Retry** checks the original source and settings again before retrying just that failed or cancelled task. Other paused jobs stay paused. Select a changed source again. A saved import with a refresh warning needs only a refresh.

Apple’s editing model generates 4× frames. Smaller targets use a single in-memory resize. If needed, choose **Download Apple Model** in the editor. Fast modes use a separate low-latency model on compatible 8-bit sources. Large inputs use overlapping tiles, which can introduce visible seams. Processing 4K into 8K can take substantial time and memory. System playback above 4K is unverified.

**Encoding quality** works independently. At 4K through 240 fps, Standard, High and Ultra target 160, 240 and 320 Mbps respectively. For a 35-second movie, that is roughly 700 MB, 1.05 GB or 1.4 GB per copy. Actual size varies. Phonto also stores a protected copy. Try High first for a detailed source that is already 4K. Higher bitrate can reduce compression loss. Neither enhancement guarantees accurate motion, lossless output or complete HDR fidelity.

Each different processing recipe gets a separate identity. With super resolution off and Standard quality selected, previous edit identities stay unchanged. Existing wallpapers remain untouched.

Processing reuses source inspection within each operation and writes compressed output through a bounded queue. Find Loops avoids building complete interpolated timelines just to score their endpoints. Its scores are suggestions based on visual features and motion; preview the proposed seam before accepting it.

Processing details appear separately from titles. Imports contain no audio. Volume/speed changes in a library preview affect only that preview.

## Storage and library management

- In the local candidate, new imports retain a separate protected copy in Phonto's Application Support directory. macOS may reclaim its wallpaper playback files; **Recovery Copies…** can rebuild missing resources from that protected copy without re-encoding or changing wallpaper names, order, or automatic-switching targets. Use the same action once to protect existing healthy imports. Review the additional storage before confirming; opening the library never copies or restores files automatically. A deletion keeps recovery evidence until its undo expires or you approve cleanup.
- **Original videos stay read-only.** Pending imports need their source; completed imports use independent managed copies. Identical source paths and editing parameters skip an existing valid version. Renaming does not create a version; changing selection, speed or processing does. Existing output is not automatically re-encoded.
- **All Wallpapers** filters the view by favorite or collection. Use each card’s **More Actions** menu to organize it. Removing a collection leaves the wallpapers intact. Choose **All Wallpapers** for reordering.
- Under **Automatic Switching**, the history button shows up to 20 recorded results. If the updated helper needs authorization, Phonto reports whether a saved location can still serve daylight rules. Use **Retry Location Setup** to request access explicitly.
- Switch between **Grid** and a compact **List** in the wallpaper toolbar; Phonto remembers the presentation. Both use the same order. During a drag, hold near the top or bottom of the wallpaper area (or over its header) to scroll; release at the insertion line, then choose **Save Order**. **Cancel** discards the draft. Small overshoots past the top or bottom window edge keep scrolling; return over the library before dropping.
- Cards show the combined size of playback files and protected copies. **More Actions (⋯)** contains rename, deletion and storage actions. **Storage Location** separates playback and recovery-copy sizes and shows playback paths and Finder access; missing or unknown files are labeled. Drag wallpapers or use **Reorder → Save Order** to synchronize order. An in-use wallpaper can be renamed; choose another Wallpaper/Screen Saver before deleting it. **Undo Deletion** restores the latest deletion while the reviewed state still matches. The next library write, including an automatic selection change, or explicit cleanup can end that window. In the same session, unchanged rule settings can also be restored. Disabled switching stays off.
- **Phonto Native → Storage & Cleanup…** previews removable historical backups, staging and proven orphaned media. The sheet shows playback and recovery storage, with a size-ranked breakdown. Ordinary operations clean their own temporary backups except for the latest deletion undo. Interrupted work keeps recovery material. Opening the library never performs historical cleanup. A cleanup failure does not undo a committed operation and can be retried. Size estimates are logical bytes, not guaranteed reclaimed disk space.
- **Uninstall Phonto Native…** removes the current user's owned wallpapers, app data and running installation, preserving originals and other providers. It checks selection, permissions and recovery first, and reports incomplete work. Unknown or changed files stay protected. **Ownership needs confirmation** requires reviewing **Confirm Ownership…**. Confirm only if you have not replaced those managed files yourself.
- A temporary library writer can delay a switch or the final import step. Interrupted transactions still need explicit recovery. If the catalog contains ambiguous duplicate fields, Phonto allows inspection and blocks changes. Deleting a linked wallpaper checks removal permissions before saving the rule changes.
- Each completed import refreshes the library. A failed refresh preserves completed work and pauses the queue. Stopping pending tasks or quitting never interrupts a started write; reopening leaves recovered jobs paused. Recovery requires inspecting and confirming the latest transaction in the app; never overwrite the whole system catalog manually.

Reopen System Settings if it shows an outdated list. More recovery guidance is in [Development and Operations](docs/DEVELOPMENT.md#6-wallpaper-inspection-recovery-and-troubleshooting).

## Developer-only source builds

Dependencies are vendored and resolved offline; scripts do not install missing tools or packages. Use the reviewed Xcode/Rust setup described in [Development and Operations](docs/DEVELOPMENT.md).

```sh
./script/build_and_run.sh
./script/build_and_run.sh --release --build-only
./script/check.sh --full
```

The default builds a debug app and opens its management window. `--build-only` suppresses launch; `--release` selects optimization. Before building/replacing, disable automation and quit normally. Keep the detached manifest with saved or transferred candidate packages. Builds use ad-hoc signing and do not publish automatically.

## Documentation

| Topic | Document |
| --- | --- |
| Maintenance navigation and ownership | [Maintenance Guide](MAINTENANCE.md) |
| Modules, data flow and concurrency | [Architecture and Code Map](docs/ARCHITECTURE.md) |
| Backend contracts, storage and recovery | [Protocol and Persistence](docs/PROTOCOL-AND-PERSISTENCE.md) |
| Tools, checks, installation, rollback and cleanup | [Development and Operations](docs/DEVELOPMENT.md) |
| Version changes and compatibility boundaries | [Changelog](docs/CHANGELOG.md) |
| Public-release packaging | [Release Guide](docs/RELEASING.md) |
| Original upstream materials | [Upstream Provenance](docs/upstream/ORIGIN.md) |

Maintenance documentation is English; this README is also available in Simplified Chinese.

## License

[GPL-3.0-or-later](LICENSE), with upstream copyright preserved. [NOTICE](NOTICE) records provenance, modifications and warranty statements; [Third-Party Notices](THIRD_PARTY_NOTICES.md) lists dependency licenses. The app also provides **Open Source Licenses and Acknowledgments**.

Independent maintenance does not imply endorsement by the upstream project or Apple.
