# Library scrolling and drag regression investigation

> This report covers the former SwiftUI library and an intermediate repair. The [AppKit migration](library-native-refactor-investigation.md#implementation-follow-up) superseded both. See [Library ordering](../ARCHITECTURE.md#library-ordering) and [Library layout and edge-scroll acceptance](../DEVELOPMENT.md#library-layout-and-edge-scroll-acceptance) for the current implementation and checks.

Date: October 17, 2026 (America/Los_Angeles).

Rapid scrolling stuttered during ordinary browsing as well as reordering in an optimized local build. The initial investigation added opt-in diagnostics only. It left the application and installation unchanged and used synthetic media without controlling the system pointer.

## Implementation follow-up

The intermediate repair moved thumbnail decoding from view bodies to a bounded, off-main ImageIO cache. It removed gallery state updates on every offset change, isolated marker observation and read pointer and scroll coordinates from the native clip view. A timer bound to the drag session read clip bounds synchronously in common and event-tracking modes. The asynchronous driver preserved forward progress under delayed feedback. Typed completion stopped resampling the mouse after release. The ineffective drag-preview shape restriction was removed.

Sixty focused tests passed, including the original backward-motion diagnostic, native coordinate conversion, SwiftUI anchor discovery, native scrolling after ID anchoring, timer shutdown, cache limits and layout preservation. Repeating the same short scroll with a warm cache in either layout produced zero additional file-backed image constructions and zero ImageIO decodes. Decoding ran off the main thread. The first pass was recorded separately because the list mounted one new thumbnail at a lazy boundary.

For the same 80-step sweep, total synchronous update time fell from 1,384–1,464 ms to 409–420 ms in the grid and from 1,581–1,585 ms to 409–430 ms in the list. These debug measurements cover only the retired SwiftUI implementation. They do not establish displayed frame rate or performance of the later AppKit collection. The local output directory was `target/library-scroll-fixed/`. Physical dragging still required manual verification at this stage.

The remaining sections preserve the pre-fix investigation and reproduction conditions.

## Findings and confidence

| Reported behavior | Evidence | Conclusion |
| --- | --- | --- |
| Fast ordinary scrolling stutters | Mounted production `LibraryView`, generated thumbnails, native scroll trajectories, test-process image-initializer counter | Repeated file-backed image construction is reproduced. It adds measurable synchronous work; it is not the only remaining cost. |
| Pointer and insertion marker disagree | User screenshot; raw source-session location flows directly into a root-space geometry model | The coordinate contract is unverified. A specific source-local origin or flipped Y axis has not been established. |
| Edge scrolling hesitates or reverses | Production controller drives a mounted native SwiftUI scroll view with deliberately delayed feedback and unequal tick intervals | The controller issues backward absolute requests under unchanged direction, and the actual view follows them backward. |

## Ordinary scrolling: reproduced repeated image work

The harness uses 60 generated 1024 x 576 PNG thumbnails, a backend that rejects all calls, and the actual production `LibraryView`. Reorder mode stays off. A process-local `NSImage.initWithContentsOfFile:` wrapper counts only fixture paths and restores the original method on exit. Runs alternate image/no-image order and test both grid and list. No real app window or media is used.

Two runs of the grid's 40-step, 4-point oscillation produced the same result:

- 39 scroll callbacks; zero item-frame preference callbacks.
- 12 unique thumbnail paths; 393 image initializations, including 381 repeats.
- The idle control produced zero image initializations.

This shows that new items entering the viewport or item-frame preference churn are not necessary for the repeated work. The current scroll callback writes `LibraryView` state on every offset and calls geometry/anchor updates even when no drag is active. The card and row bodies construct `NSImage(contentsOfFile:)` synchronously. The initializer existed before this feature; the investigation has not benchmarked the older app, so it does not establish an old-versus-new frame-rate comparison.

| Fast grid sweep, 80 steps | With images | Without images |
| --- | --- | --- |
| Image initializations | 1,632 / 1,643 across 60 paths | 0 |
| Synchronous update total | 1,384–1,464 ms | 933–934 ms |
| Synchronous update p95 | 26.24–28.68 ms | 19.44–19.67 ms |

The list also repeats image construction: its small-scroll runs produced 430/433 initializations across 15 paths. Image creation is an actionable hotspot, but the placeholder-only runs still do substantial work. The separate costs of unconditional geometry projection, order reconstruction, anchor scanning and view invalidation have not been individually profiled.

These are image-object construction counts and synchronous test-update timings, **not** physical disk-read counts, displayed frame times, or actual touchpad FPS. Deferred image decoding and GPU presentation are not fully captured.

Owning code: `LibraryView scroll callback` (superseded source reference), `geometry/anchor updates` (superseded source reference), `card image construction` (superseded source reference), and `WallpaperRow` (superseded source reference).

## Autoscroll: reproduced backward requests

The driver calculates each absolute destination from the last observed offset plus only the latest tick's displacement. If feedback has not arrived, changing tick duration can move the next requested destination backward. Equal intervals repeatedly request the same point and discard elapsed movement.

The diagnostic used the production `LibraryDragPresentation`, the same `ScrollPosition(idType:)` plus `scrollTo(y:)` approach, and an actual native scroll view. It deliberately withheld new geometry feedback from the driver. With a fixed pointer near the bottom, a 32 ms tick followed by a 16 ms tick produced:

| Direction remains fixed | Last feedback | Requested offsets | Actual native offsets |
| --- | --- | --- | --- |
| Down | 1000 | 1022.090, 1011.045 | 1022, 1011 |
| Up | 1000 | 977.910, 988.955 | 978, 989 |

Monotonicity assertions failed in both directions. The controller reversed direction even without a flipped pointer or competing native autoscroll. The experiment injected the delayed feedback and did not capture the original physical event sequence.

The existing `stationaryEdgeTicksUseActualOffsetAndStopAtPhysicalEnd` test used equal intervals and explicitly expected repeated equal targets. That covered token cleanup and clamping but missed uneven scheduling, delayed acknowledgement and actual native motion.

The separate ID-to-point test passed: point requests 1000, 1040, 1080 and 1120 reached those native offsets after an earlier ID scroll. Blaming the `idType` initializer alone is unsupported; Apple explicitly supports identities, offsets and edges in the same [ScrollPosition](https://sosumi.ai/documentation/swiftui/scrollposition).

Owning code: `periodic task` (superseded source reference), `tick calculation` (superseded source reference), and `previous test` (superseded source reference).

## Pointer coordinates: not yet empirically settled

`updateSourceSession` passes raw `session.location` straight into the presentation model. That model expects the pointer, viewport and item frames in library-root coordinates. Apple describes [DragSession.location](https://sosumi.ai/documentation/swiftui/dragsession/location) only as local coordinates, and [onDragSessionUpdated](https://sosumi.ai/documentation/swiftui/view/ondragsessionupdated(_:)) as observing the closest active child drag session. The installed SDK documentation does not add an explicit ancestor-coordinate conversion guarantee.

The screenshot shows the pointer around the third column while the marker is at the first column's leading edge. A source-local location treated as root-local is consistent with that symptom, and would also corrupt edge classification. It remains a hypothesis until compared against an independent pointer reference. Other transform/timing errors must remain possible. `DragSession` has no public initializer, so handcrafted `CGPoint` tests cannot establish native callback semantics.

Do not fix this by adding a guessed sidebar offset or globally negating Y. SwiftUI's LTR coordinate convention and AppKit's unflipped view convention differ, but that fact alone does not identify which coordinates this callback actually returns.

The smallest decisive capture is a passive, non-hit-testing native view probe, active only for an authorized native drag. Simultaneously record raw session location and an independent reference obtained from [NSEvent.mouseLocation](https://sosumi.ai/documentation/appkit/nsevent/mouselocation), [NSWindow.convertPoint(fromScreen:)](https://sosumi.ai/documentation/appkit/nswindow/convertpoint(fromscreen:)), and conversion into the owning probe. Also record viewport/source bounds, actual offset, elapsed time and chosen insertion ordinal. Use numeric data only; omit wallpaper names, paths and tokens. Compare pickup positions in different columns and rows, including source disappearance and the reorder banner appearing.

The screenshot also shows the full dragged card, including metadata and buttons. The proposed `.contentShape(.dragPreview, ...)` restriction has not produced the intended compact preview in this observed case; it must not be reported as visually validated.

## Why the previous checks did not catch these failures

- Mounted layout fixtures intentionally supplied no media paths. They verified bounds, layout switching and draft preservation, but never exercised actual thumbnail loading.
- Pointer tests supplied values already expressed in the assumed root coordinate system. They verified geometry arithmetic after conversion, not the conversion contract itself.
- Driver tests covered lifecycle and bounds but not jittered tick intervals against delayed feedback, nor the commands' effect on a real scroll view.
- Static screenshots and synthetic tests were explicitly separate from native mouse acceptance. The newly reported native failures now define additional required acceptance cases.

## Recommended repair order and acceptance

1. Separate high-frequency scroll/drag bookkeeping from the gallery's rendering state. Ordinary browsing should not run drag hit-testing work, and a small offset change should not reconstruct all visible thumbnail objects.
2. Load/decode bounded-size thumbnails outside view-body execution, with a bounded cache and explicit refresh/replacement invalidation. Re-run the current image-count diagnostic; do not promise caching alone eliminates every hitch.
3. Establish one measured pointer coordinate source in the owning viewport. Keep native session IDs/tokens for authorization and lifecycle, and retain the shared canonical insertion model.
4. Replace the stale-offset control loop. Prefer a narrow native scrolling interface that reads actual clip position when applying each step, or use a carefully acknowledged SwiftUI driver that cannot move against an unchanged direction because of stale feedback. Do not issue a new absolute destination from old feedback every tick. Confirm whether any native autoscroll source also participates before claiming it has been disabled.
5. Repeat the two previously failing diagnostics, then use a physical pointer to check fast browsing, column-to-column alignment, a stationary pointer at each edge, the source scrolling offscreen, and immediate stop on release or Escape. Collect only the numeric evidence needed to explain any remaining failure.

## Historical reproduction commands and artifacts

The following commands document the retired SwiftUI implementation. Those diagnostic suites have been replaced; use the current [native library checks](../DEVELOPMENT.md#library-layout-and-edge-scroll-acceptance) for maintained validation.

Each opt-in diagnostic ran in isolation with production behavior unchanged. The `EXPECT_FIXED` and `REQUIRE_NO_REPEAT` checks failed on the pre-fix implementation. A passing run with those assertions disabled would only characterize the existing behavior.

```sh
/bin/bash -c 'source script/lib/common.sh; PHONTO_LIBRARY_SCROLL_DIAGNOSTICS=1 PHONTO_DIAGNOSTIC_EXPECT_FIXED=1 PHONTO_LAYOUT_OUTPUT_DIRECTORY="$PHONTO_ROOT/target/library-scroll-diagnostics" xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}" --filter LibraryAutoscrollDiagnosticsTests'

/bin/bash -c 'source script/lib/common.sh; PHONTO_SCROLL_DIAGNOSTICS=1 PHONTO_SCROLL_DIAGNOSTIC_REQUIRE_NO_REPEAT=1 xcrun swift test --package-path macos/PhontoApp --scratch-path target/swift-tests --disable-automatic-resolution "${PHONTO_SWIFT_LINK[@]}" --filter LibraryScrollDiagnosticsTests'
```

Before the repair, the first run compiled, passed the ID-to-point case, and failed four requested/native direction assertions. The second compiled and failed four repeated-initialization assertions across the two layouts and two passes. All backend-attempt checks passed.

The retired `LibraryAutoscrollDiagnosticsTests.swift` and `LibraryScrollDiagnosticsTests.swift` produced local reports in `target/library-scroll-diagnostics/` (`ordinary-scroll.json`, `diagnostic-id-to-point-scroll.json`, and `diagnostic-delayed-feedback-{down,up}.json`). The reports and execution logs are local artifacts and are excluded from the source distribution.
