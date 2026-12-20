# Using Phonto Native

[Home](../README.md) · [Build and install](BUILDING.md) · [System compatibility](#check-catalog-compatibility)

| I want to… | Start here |
| --- | --- |
| Make a wallpaper from a clip | [First import](#import-a-video) · [Loop suggestions](#find-a-loop) |
| Check motion, detail and storage cost | [Compare output](#compare-output) · [Resolution and frame rate](#choose-resolution-and-frame-rate) · [Quality and size](#choose-quality-and-estimate-storage) |
| Finish a batch or edit an existing wallpaper | [Import queue](#manage-the-import-queue) · [Reprocessing](#reprocess-an-existing-wallpaper) |
| Organize the collection | [Library and ordering](#organize-the-library) · [Deletion and undo](#delete-or-restore-a-wallpaper) |
| Match wallpapers to the time of day | [Automatic Switching](#set-up-automatic-switching) · [Solar rules and location](#choose-daylight-and-location) |
| Restore missing files or resolve a warning | [Recovery](#restore-missing-files) · [Interrupted operations](#resolve-an-interrupted-operation) · [Compatibility](#check-catalog-compatibility) |
| Free space or remove the app | [Storage, cleanup and uninstall](#clean-up-storage-or-uninstall) |

## Import a video

![Prepare Wallpapers with a trimmed clip, 120 fps interpolation and 4K selected](images/editor.png)

Open `Phonto.app`. Opening or refreshing the library reads its current state. A previously enabled automation rule can still run independently. The bundled `Contents/Helpers/phonto` executable is an internal backend. All of the steps below use the app and System Settings.

1. Choose **Add Videos**, press **Command-O**, or drag local videos into the window. The editor starts in normal preview. It reads the original without changing it.
2. Set the display name. Choose **Trim Video** for the native trim controls, or enter seconds under **Exact Times**. Finish or cancel trimming before continuing. Cancelling restores your previous selection.
3. Choose a speed from the player's menu. The **0.25–2×** setting affects both the editing preview and the imported clip. You can also [look for a loop](#find-a-loop) or [compare output](#compare-output) before committing.
4. Choose **Add to Import Queue** to confirm your edits and start importing. The queue processes one video at a time.
5. Once the import completes, choose the item in **System Settings → Wallpaper → Phonto**. You may need to select it separately in **Screen Saver**. If the list looks stale, close and reopen System Settings.

Importing leaves the current wallpaper selection alone. Apple's aerial player handles lock-screen playback and the still frame after unlocking. You can quit the manager after importing. Phonto does not play a continuous video over the desktop or enable native random rotation.

The app follows the first language in the Mac's preferred languages list. It uses Simplified Chinese if that language is first and U.S. English otherwise. Restart the app after changing the system preference. There is no separate language setting in the app.

### Find a loop

**Analyze Frames** checks timing and repeated pictures. **Find Loops** looks for segments between two seconds and three minutes within the current selection. It considers speed and interpolation when comparing motion and visual features at each seam. It scores the endpoints without constructing the entire interpolated timeline.

Preview the transition yourself. **Use This Selection** applies only the proposed range and keeps your speed and output choices. Changing settings can clear results. **Cancel Analysis** stops a read-only scan at a processing checkpoint.

## Compare output

![Compare Output with the source and a 60 fps HEVC sample](images/compare.png)

The ordinary player shows the source. **Compare Output** lets you see the result of encoding a short sample with the same processing settings as an import. Samples stay out of the wallpaper library.

1. Choose the source start time and a sample limit of three or five seconds. Click **Render Sample**.
2. Play both views together, drag the split line, or choose **Side by Side**. Zoom, pan or step through the encoded frames to inspect edges and motion.
3. Change settings and render the same interval again. Choose **Original** or **Previous render** on the left to compare against the new result.
4. Click **Use Settings** to update the draft. You still decide when to add it to the queue.

**Output Presets** saves interpolation, scale and quality together. **Apply to All Videos…** checks every open draft for compatibility before applying these settings. Each video keeps its own name, trim and speed. If two presets have the same name after switching versions, the menu shows their settings to distinguish them.

### Choose resolution and frame rate

**Super resolution** starts off. Its only upscale target is 4K (3840 × 2160). On eligible inputs, use 3× for 720p, 2× for 1080p or 1.5× for 1440p. Native 4K and larger sources keep their dimensions. System playback above 4K is unverified.

The standard Apple editing model generates 4× frames. Smaller targets use one in-memory resize. If the model is missing, choose **Download Apple Model** in the editor. Checking a source and importing do not start a model download. Fast modes use a separate low-latency model on compatible 8-bit sources. Large inputs use overlapping tiles with smoothly blended edges. Seams can still be visible.

**Interpolation** works independently. Choose Off, 60, 120 or 240 fps. When both options are enabled, upscaling runs first. With interpolation off, the clip follows the source frame timing at the selected speed. With interpolation on, Phonto checks for exact repeated pictures and preserves holds. At cuts and abrupt local changes, it can hold an original frame to avoid a distorted transition. A brief high-contrast flash keeps the preceding picture until the actual change. Moving edges with comparable entering and leaving areas remain eligible for interpolation.

Phonto uses the source's bit depth and declared color information when processing 8-bit and 10-bit video. For declared HDR, it checks for 10-bit output and matching color and static HDR fields. Dynamic HDR behavior depends on system support. Inspect the result on your display. The processing options cannot guarantee accurate motion, lossless output or complete HDR fidelity.

### Choose quality and estimate storage

Quality sets a target **average HEVC bitrate**. The estimates below cover one 35-second video. Each new import also keeps a separate [recovery copy](#restore-missing-files).

| Quality | Average target | Approximate size per copy | Available for |
| --- | ---: | ---: | --- |
| Standard | 30 Mbps | 131 MB | All outputs |
| High | 60 Mbps | 263 MB | All outputs |
| Ultra | 120 Mbps | 525 MB | All outputs |
| Extreme | 160 Mbps | 700 MB | 4K at 240 fps, including upscaled clips |

If a change makes the output ineligible for Extreme, the editor switches to Ultra. Higher bitrates can reduce compression loss. Actual rates and sizes vary, especially for short clips.

The editor shows the output dimensions, estimated average frame rate, target bitrate, size of one movie, total with its recovery copy and estimated peak space during import. For variable frame rates the source summary distinguishes nominal cadence from average fps. The queue rechecks the actual selection.

<details>
<summary>How Phonto controls encoding work and memory use</summary>

For eligible 720p, 1080p and 1440p output, Phonto tries a short synthetic pattern to check whether the encoder can produce both required temporal layers. This can avoid repeating expensive processing if offline encoding emits only one layer. Short plain clips skip the check. A dense pattern of fine edges during interpolation keeps the original encoder order.

Each operation reuses its source inspection. On eligible 8-bit SDR input, an original frame can start encoding while the next pictures are being generated. At 1080p, the nine intermediate frames for 24 to 240 fps can fit in one conversion request. HDR, wide-color, full-range and higher or unknown bit depths retain their existing processing order and batch limits.

A bounded queue holds compressed samples for writing. Under memory pressure Phonto can shrink batches and release idle buffers and thumbnails while keeping the selected resolution, precision and quality.

</details>

## Manage the import queue

![A completed import, an active encode and a waiting task](images/queue.png)

- Drag waiting jobs to reorder them. **Pause Queue** lets the current job finish and holds later jobs. An estimate appears once the main encoding pass has stable progress.
- **Cancel Task** can stop a job before its library commit begins. Once a write starts, Phonto waits for it to finish, even if you stop pending tasks or quit.
- Each successful import refreshes the library before the next task begins. If a refresh fails, the saved import remains and the queue pauses. Use **Retry Refresh** or **Retry Refresh and Continue**. You do not need to import the clip again.
- Phonto keeps confirmed unfinished jobs' source paths and settings on this Mac until completion or removal. After an interruption the queue opens paused. **Check and Continue** revalidates the files before resuming.
- **Retry** checks the source and settings again for one failed or cancelled job. Other paused jobs stay paused. If the source has changed, select it again.

Pending imports need the original. Once an import succeeds, preview, playback, renaming and deletion use managed copies. Imported wallpapers have no audio. Volume and speed changes in a library preview affect only that preview.

### Reprocess an existing wallpaper

Phonto identifies a version by its original path and editing parameters. Reimporting the same path and settings skips an existing valid version and preserves its encode. Renaming leaves the version intact. Different selections, speeds or processing choices produce separate versions. Processing details appear separately from the title.

1. Choose **More Actions → Reprocess from Original…** and select the source file again.
2. Check the scene and saved trim. The editor uses defaults for missing processing information. Choose your settings and import.
3. Preview the new version from the queue. Keep both versions, or review **Replace Previous Version…** to transfer the original position, favorite status, collections and linked rules. If the old one is in use, switch away from it first.

## Organize the library

Filter **All Wallpapers** by favorite or collection. Use **More Actions (⋯)** on a card to rename, organize, inspect storage or delete. Removing a collection leaves the wallpapers in place. **Grid** and **Compact List** share the same order. Phonto remembers your choice of view.

To reorder, return to **All Wallpapers** and drag an item or choose **Reorder**. Hold near the top or bottom of the wallpaper area or over its header to scroll. Scrolling can continue slightly beyond the window edge. Bring the pointer back over the library and release at the insertion line. **Save Order** synchronizes the order with System Settings. **Cancel** discards the draft.

### Delete or restore a wallpaper

You can rename a wallpaper while it is in use. To delete it, first choose a different desktop wallpaper and screen saver wherever it is selected. Return to Phonto and refresh.

If presets reference the wallpaper, the confirmation lists each affected rule. Remove the rule or assign a replacement in that dialog. Cancelling saves nothing. Phonto checks removal permissions before saving rule edits. It keeps empty presets, but emptying the current one turns off switching and stops the helper. If deletion definitely fails and the same target is still usable, Phonto tries to restore the reviewed rules. If the outcome is uncertain, the dialog reports which changes were saved.

**Undo Deletion** can restore the most recent deletion while the reviewed state still matches. The next library write, including an automatic selection change, or explicit cleanup can close this window. During the same session Phonto can also restore linked rules if they are unchanged. Switching stays off if it was disabled.

## Set up automatic switching

![A preset with a solar daylight trigger and an evening time rule](images/switching.png)

Open **Automatic Switching** from the sidebar of `/Applications/Phonto.app`. Only the installed manager can control its login item. The separately launched **Phonto Development** copy cannot take it over.

1. Click **+** to create a preset. **Edit** changes its name or rules. **Delete** asks for confirmation.
2. Assign one imported wallpaper to each rule. Choose a daily time, a change to Light or Dark Mode, or a [daylight level](#choose-daylight-and-location). All rules in the chosen preset participate. Remove unwanted rules.
3. Click **Use Preset** beside the name. If switching is off, choose **Use and Enable Automatic Switching**. If macOS requests approval, allow Phonto under **System Settings → General → Login Items & Extensions**, then return to the app.

Using a preset or enabling the master switch selects the wallpaper appropriate now, then waits for future triggers. The latest timed event wins, even if it occurred the previous day. If no timed event is available, Phonto checks the current appearance. Equal times follow the saved rule order. There is no separate activation button for an individual rule.

**Current** marks the single selected preset. Gray means paused or awaiting confirmation that the helper is running. Green means running has been verified. Editing an inactive preset leaves the active one alone. Saving active rules or a relevant location change reevaluates the current selection once. Deleting the current preset stops switching without choosing another preset.

The helper keeps running after you quit the manager while switching is enabled. Disabling switching lets started work finish and stops the helper. A manual wallpaper choice lasts until another trigger or an explicit preset alignment. Presets update supported Desktop/Lock Screen and Screen Saver selections together across displays and Spaces. Phonto declines unsupported selection layouts.

### Choose daylight and location

The **Solar daylight** timeline snaps to 15-minute intervals and marks the chosen time, sunrise, solar noon and sunset. The track shows modeled clear-sky daylight from an offline atmospheric reference. It does not reflect current weather.

Phonto records the Sun's altitude and whether it is rising or falling. It calculates the next matching time locally each day, so the clock time follows the seasons. A day without a matching crossing has no event. Times follow the Mac's time zone. Unavailable location pauses only solar rules.

The location summary and controls are shared across presets. They sit beside the switch and status, stacking in narrow windows. Opening the page requests no location.

- **Auto-update Location** takes effect immediately. Automatic updates run while enabled solar rules need them. A temporary failure keeps the saved preference and latest valid position.
- **Locate** and successful retries update the location immediately. If the helper needs permission again after an update, Phonto shows whether the saved location can still serve daylight rules. Choose **Retry Location Setup** to request access.
- **Enter Manually…** opens coordinate fields with **Save** and **Cancel**. Saving selects a fixed position and disables automatic updates.

### Review a missed switch

The history button shows the latest 20 recorded results. A busy library can delay switching. If the target is missing, a scheduled or explicitly requested switch can restore it from a verified recovery copy. Each occurrence gets a limited recovery attempt. Later edits or a request to disable switching prevent an outdated activation.

If the copy is unavailable, has changed or cannot be restored, Phonto pauses switching and keeps your rules. Fix the wallpaper, then choose **Resume Automatic Switching**. Refreshing or restarting alone will not retry the failed switch.

## Restore missing files

macOS may reclaim files used for playback. Phonto keeps an independent copy of each new import in its own Application Support directory. Choose **Recovery Copies…** to restore missing playback files without re-encoding, renaming, reordering or changing automatic-switching targets.

You can also protect existing healthy imports here. Review the extra storage needed before confirming. Opening the library never copies or restores files automatically.

### Resolve an interrupted operation

Another writer can delay the final import step. An interrupted transaction requires you to inspect and confirm recovery of the latest operation in the app. Do not overwrite the entire system catalog manually. If a catalog contains ambiguous duplicate fields, Phonto allows inspection and blocks changes.

See [Wallpaper inspection, recovery and troubleshooting](DEVELOPMENT.md#6-wallpaper-inspection-recovery-and-troubleshooting) for detailed checks.

### Check catalog compatibility

The wallpaper catalog is a system format that can change after macOS updates. Selection badges report saved configuration. Check actual lock-screen playback, the still frame after unlocking, repeated locking, sleep/wake and restart on your Mac. A preview or automated test cannot establish those results. See [test coverage and limits](DEVELOPMENT.md#4-test-and-acceptance-layers).

If macOS requires a newer catalog, expand the warning for version and reason details. **Repair Compatibility…** previews a supported 1→2 or 2→3 change and waits for your confirmation. It preserves existing wallpaper entries, other providers and system selection. The 2→3 repair covers the mismatch observed on macOS 27.3 beta. Custom catalog sources and unknown versions need inspection. Phonto never chains upgrades or changes the catalog version on opening or refresh.

## Clean up storage or uninstall

![Playback and recovery storage for the example library](images/storage.png)

Cards show the combined size of playback files and recovery copies. **More Actions → Storage Location** separates those sizes, lists playback paths and opens them in Finder. Missing files and unknown sizes are labeled.

**Phonto Native → Storage and Cleanup…** shows playback and recovery storage ranked by size. Review old backups, staging files and confirmed orphaned media before removal. The estimates are logical bytes. Shared disk blocks may reduce the space actually reclaimed.

Successful operations normally clear their temporary backups. The latest deletion keeps its undo evidence until undo expires or you approve cleanup. Interrupted work retains recovery material. Opening the library never cleans historical backups. If cleanup fails, the completed change still stands and you can retry cleanup.

**Uninstall Phonto Native…** removes this user's Phonto wallpapers, app data and running installation. It preserves original videos and other providers' items. Use the installed manager, disable switching, and review the selection, permission and recovery checks. Phonto reports any unfinished work and protects unknown or changed files. If **Ownership needs confirmation** appears, review **Confirm Ownership…** and confirm only if you have not replaced the managed files yourself.

## About the screenshots

The [library](images/library.png) and the views in this guide were captured from Phonto’s SwiftUI and AppKit components in an isolated test host. The landscape artwork and video are synthetic. Library entries, file sizes, processing choices, queue progress and rules use example data. The comparison uses a local HEVC sample from the bundled Rust encoder. For offscreen capture, decoded frames stand in for live video layers. These stills illustrate the controls and do not measure motion quality or system playback.
