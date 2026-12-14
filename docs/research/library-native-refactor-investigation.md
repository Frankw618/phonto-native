# Native library interaction investigation and hybrid UI recommendation

> Historical investigation and migration record. The dated measurements and implementation follow-up below document that stage, not the latest candidate or its final user acceptance. Current behavior belongs to [Library ordering](../ARCHITECTURE.md#library-ordering); maintained checks belong to [Library layout and edge-scroll acceptance](../DEVELOPMENT.md#library-layout-and-edge-scroll-acceptance).

Date: October 18, 2026 (America/Los_Angeles).

The investigation sections below describe the pre-migration state. The implementation follow-up at the end records the subsequently authorized work and its remaining manual acceptance gate. Frank reported that the insertion cue still disagreed with the pointer, very rapid gesture reversals caused actual position jumps, and dragging above the library into the title/toolbar region did not scroll upward. He explicitly requested GitHub/Reddit/web research and consideration of AppKit, including a mixed SwiftUI/AppKit design.

At the investigation stage, production code and the installed/test app were unchanged; that stage added only isolated synthetic diagnostics and this record. No private wallpaper media was read, no system mouse/trackpad events were posted, and no real wallpaper order was saved.

## Recommendation

Replace the wallpaper browsing/reordering surface with one native `NSCollectionView` inside an owned `NSScrollView`. Keep the SwiftUI application shell, toolbar, navigation, forms, automation editors and existing AVKit bridges. Keep `AppStore` as the owner of the unsaved ID order, mutation gates and Save/Cancel workflow; Rust continues to own catalog transactions.

The reason is a better ownership model for this desktop interaction, not a claim that AppKit is universally faster. Native collection views expose reusable items, explicit layout attributes, proposed insertion index paths, accepted-drop locations and source-end screen coordinates. Those are currently being coordinated manually across SwiftUI geometry, native clip geometry, drag callbacks and asynchronous payload delivery.

Do not keep both the old scrolling/drag engine and a new native engine active. The native module should replace the old library-specific frame projection, marker overlay, scroll hierarchy probing and duplicate lifecycle bookkeeping. Preserve only domain logic that still earns its place, such as stable-ID ordering and backend transaction safeguards.

## Confirmed coordinate defect

The complete `ContentView` hierarchy has different native and SwiftUI content origins. In a 1280-point test window:

| Measurement | Observed value |
| --- | --- |
| Native scroll/clip width | 1280 pt |
| Native `contentInsets.left` | 190 pt |
| SwiftUI content-anchor width | 1090 pt |
| Anchor position inside native document | x = 190 pt |
| First card in named SwiftUI content space | x = 24 pt |
| Same card transformed through the native anchor into clip space | x = 214 pt |

The pointer is normalized to the full native clip, while `LibraryReorderGeometry.project` only subtracts vertical scroll offset and leaves the card x coordinates unchanged. The missing 190-point translation produces the column-sized mismatch seen in the screenshots. The value is a measured sidebar inset, not a constant that should be hardcoded.

The minimized diagnostic mounts the actual sidebar and library at two window sizes and top/middle/bottom scroll positions. It uses the real anchor-to-clip/window/screen transforms, then feeds item-half points through the production snapshot and insertion resolver. It fails both the coordinate comparison and desired insertion assertions. The many reported assertions are repeated manifestations of the same origin mismatch, not dozens of separate defects.

Apple's [contentInsets contract](https://sosumi.ai/documentation/appkit/nsscrollview/contentinsets) explains why a clip view can extend underneath sibling inset areas. The visible wallpaper pane must not be inferred from the entire native clip bounds. A short-term correction would transform both pointer and item geometry through the actual content anchor and use the effective content viewport; it should not guess a sidebar width. A native collection module removes this cross-framework insertion conversion from callers.

Diagnostic source: `LibraryCoordinateDiagnosticsTests.swift` (superseded source reference). Log: `/private/tmp/phonto-library-coordinate-minimized.log`.

## Confirmed top-zone policy mismatch

The third screenshot's pointer is in the title/toolbar band, above the reorder banner and library introduction. Current velocity logic accepts only points inside the clip viewport, including an inner 48-point edge zone. The diagnostic measured:

| Point in the complete window | Native pointer y | Velocity |
| --- | --- | --- |
| Just inside viewport top | 1 pt | Upward |
| Fixed header above viewport | -24 pt | 0 |
| Title region | -138 pt | 0 |

This explains the nonresponse at the shown position. It is a mismatch with the intended window-edge interaction. The top has several fixed regions whereas the bottom does not, so the current policy feels asymmetric.

The inset defect also exposes the visible sidebar as if it were part of the native wallpaper viewport: a real sidebar point at window x = 60 and top-edge y produced upward velocity. The sidebar exclusion diagnostic fails as expected. Correct pane geometry is therefore needed before extending the hot zone.

Recommended behavior: allow upward scrolling in a bounded extension above the wallpaper pane, covering its fixed header/title strip in the same window and horizontal column. Stop outside that column/window. Reuse the same timer, dwell and bounded speed, preserving dwell when crossing from the inner edge to the extension. Keep scrolling eligibility separate from drop eligibility: hovering above the pane must not silently turn into an insertion at the first currently visible item.

Relevant primary implementations and guidance:

- [AppKit `autoscroll(with:)`](https://sosumi.ai/documentation/appkit/nsview/autoscroll(with:)) explicitly discusses scrolling outside a clip view and repeated calls.
- [VS Code list autoscroll source](https://github.com/microsoft/vscode/blob/main/src/vs/base/browser/ui/list/listView.ts) uses a bounded edge-speed model; event scope and lifetime still matter.
- [SortableJS AutoScroll source](https://github.com/SortableJS/Sortable/blob/master/plugins/AutoScroll/AutoScroll.js) treats edge distance as a band crossing the edge.
- [Atlassian overflow scrolling](https://atlassian.design/components/pragmatic-drag-and-drop/optional-packages/auto-scroll/unsafe-overflow-scrolling) defines per-edge extensions and distinguishes scrollability from being a drop target. Its web code is a design reference, not a dependency or a direct macOS implementation.

Diagnostic source: `LibraryEdgeZoneDiagnosticsTests.swift` (superseded source reference). Numeric report: `target/library-coordinate-followup/diagnostic-window-header-edge-zones.json`.

## Rapid position jumps: evidence and remaining uncertainty

Frank clarified that the remaining problem is an actual large position jump/back-jump, rather than only a frozen frame catching up. The previous constructor-count and synchronous-update benchmarks do not establish gesture stability.

A new production-view diagnostic delivers 63 locally constructed `NSEvent` scroll events with verified gesture and momentum phases, including reversals. It runs uniform and varied metadata in grid/list layouts. Events are sent directly to the isolated fixture's scroll view; they are never posted to the system input stream.

The first summary reported no opposite-direction interior steps, but review of the full samples found that this predicate missed zero-delta terminal events with disjoint visible sets. At a terminal step, one grid trace moved from offset 3994 to 24; another moved from 4355 to 25.5. Similar changes appeared in the list. The diagnostic now records large terminal displacement, visible-ID replacement and content-height change separately. A green result from the former, narrower predicate is not evidence of stable scrolling.

This still does not identify the physical trackpad cause. A bounded control comparison was attempted with plain AppKit, minimal SwiftUI with/without a `ScrollPosition` binding, and the production grid. The plain native control entered AppKit's concurrent gesture-monitoring path and waited for real native events. A one-second sample confirmed that wait. Only the isolated helper was terminated; the comparison produced no valid AppKit-versus-SwiftUI conclusion. The unsuitable A/B fixtures were removed from the test target and archived under ignored `target/library-fling-diagnostics/terminal-phase-ab-experiment.swift`.

Therefore neither the synthetic terminal jump nor a content-size estimate change should be presented as proof of a current Apple framework bug. The next prototype needs a real, short fling/reversal acceptance pass, and any performance comparison must use matching content, window geometry and input conditions.

Diagnostic source: `LibraryFlingDiagnosticsTests.swift` (superseded source reference). Initial reports: `target/library-fling-diagnostics/`. Native control stall sample: `/private/tmp/phonto-fling-ab-stall.sample.txt`.

## What the network evidence does and does not support

| Source | Useful evidence | Limit |
| --- | --- | --- |
| [Apple WWDC26: lazy stacks and scrolling](https://sosumi.ai/videos/play/wwdc2026/321) | Offscreen sizes/offsets are estimates; layout corrections should preserve visible relative positions. Absolute offsets and post-appearance size changes need care. | Describes mechanisms; does not diagnose this app. |
| [Apple Grid documentation](https://sosumi.ai/documentation/swiftui/grid) | Eager Grid measures all children; lazy grids trade initial work for less complete layout information. Choose using profiling. | Eager rendering of 41 items does not prove scalability for larger libraries. |
| [Pinned GitHub LazyVStackStutter repro](https://github.com/chrysb/LazyVStackStutter/blob/8b5256ce5edf7e2eaa44d4a001c27d3729b698cb/LazyVStackStutter/Shared/ContentView.swift) | Actual variable-height text repro associated with down-scroll/up-flick stuttering. | 2021 project targeting macOS 11/iOS 14; not current-system proof. |
| [Reddit macOS gallery discussion](https://www.reddit.com/r/swift/comments/1rv6r1n/poor_performance_of_lazyvgrid/) | First-person 3000-image macOS jitter report; author reports improvement with collection view. | Different scale; OS and cause are not controlled, and commenters disagree. |

SwiftUI `scrollTargetLayout` alone is not evidence of snapping; the current library has no paging or `.viewAligned` target behavior. Likewise, caching improved a measured hotspot but did not establish that every remaining motion problem was solved.

## Hybrid module design

SwiftUI and AppKit are UI frameworks, both usable from Swift. An `NSViewControllerRepresentable` can expose one `NativeWallpaperLibrary` to the existing SwiftUI detail pane.

| Owner | Responsibilities |
| --- | --- |
| SwiftUI shell | Navigation, toolbar and view-mode switch, Save/Cancel banner, notices, sheets and automation forms |
| Native library module | Owned scroll/collection views, reusable cells, grid/list layout, pointer-to-item/gap mapping, drag preview/lifecycle, insertion cue and bounded header overflow scrolling |
| Existing models and cache | Stable wallpaper UUIDs, ordered draft, operation gates, preview/rename/delete/storage actions, bounded thumbnail loading and refresh generation |
| Existing backend/AVKit | Catalog transactions/recovery and source-independent resources; native playback/trimming |

The interface should accept item snapshots, layout mode, interaction availability and thumbnail generation, and emit stable-ID move/action intents. Native `IndexPath` values stay inside the module. `AppStore` retains the full-order draft and explicit Save behavior; a native drag never writes the catalog directly.

Relevant AppKit facilities include [item reuse](https://sosumi.ai/documentation/appkit/nscollectionviewelement/prepareforreuse()), [proposed drop index paths](https://sosumi.ai/documentation/appkit/nscollectionviewdelegate/collectionview(_:validatedrop:proposedindexpath:dropoperation:)), [accepted-drop locations](https://sosumi.ai/documentation/appkit/nscollectionviewdelegate/collectionview(_:acceptdrop:indexpath:dropoperation:)), [source-end screen coordinates](https://sosumi.ai/documentation/appkit/nscollectionviewdelegate/collectionview(_:draggingsession:endedat:dragoperation:)), and [inter-item gap attributes](https://sosumi.ai/documentation/appkit/nscollectionviewlayout/layoutattributesforinteritemgap(before:)). These reduce custom coordination; none guarantees the requested toolbar-overflow behavior without an explicit policy.

After successful replacement, remove the old library-specific `LibraryScrollState`, SwiftUI frame-preference/projection hit path, marker overlay, hierarchy-probing bridge, and obsolete drag-transfer compensation. Keep stable-ID ordering and the tested backend safeguards. Do not build a generic UI/plugin abstraction merely to keep both implementations indefinitely.

An eager SwiftUI Grid/custom Layout remains a useful small-library comparison. It would avoid some lazy sizing uncertainty, but still retain custom drag coordination and would need controlled visible-image retention; a cache limit alone does not bound images retained by every eager cell. A whole-application AppKit rewrite has no evidence-supported benefit for the current defects and would unnecessarily reopen working forms, automation drafts and playback integration.

## Validation gates for a native replacement

1. Use full windows with real sidebar/header geometry, including collapsed/resized sidebar and multiple column counts. Test visible pointer positions against the native collection's own item/gap mapping.
2. Compare initial display, rapid scroll/reversal, reusable-cell count, main-thread work and thumbnail/cache residency for 41/50, 200 and 500 synthetic items. Measure real on-screen motion separately from hidden-window update timings.
3. Verify one uninterrupted end-to-start drag, row wraps and final partial rows, header overflow, sidebar/window exclusion, no-op destinations, source disappearance, Escape and immediate next drag.
4. Verify token/identity validation, exact draft order, refresh reconciliation, failed-save retention and committed-save/reload-failure behavior through the same model interface. Preserve explicit Save/Cancel and all non-owned catalog data.
5. Ask Frank for one bounded real-input pass and retain only numeric diagnostics needed to explain any remaining mismatch. Do not mark the interaction complete from fixture results alone.

No production migration has been performed by this investigation.


## Implementation follow-up

The authorized hybrid replacement now owns the collection, cells, exact layout and drag lifecycle in AppKit. SwiftUI retains navigation, toolbar, forms, Save/Cancel and storage popovers. `AppStore` keeps the order draft and Rust keeps all persistent transactions.

The former frame preferences/projection, hierarchy-probing scroll bridge, SwiftUI insertion overlay, offset/anchor feedback state, Transferable delivery compensation and SwiftUI card/row/thumbnail wrappers were removed. Stable-ID ordering moved into `LibraryOrder`; private pasteboard data remains bounded and token-authorized. The replacement owns one drag-only timer and uses native inter-item gap attributes. Full-window tests exposed a minimum-height negotiation issue during migration; the library now bounds its content to the allocated detail pane, while the native scrolling surface accepts that proposal instead of its document's fitting height.

Validation on the reviewed Xcode 27.1 / macOS SDK 27.0 toolchain:

- `script/check.sh --tests-only`: 253 Rust tests passed, one existing ignored; 502 Swift tests passed; localization, documentation, formatting, lint and maintenance fixtures passed.
- A fresh Simplified Chinese process passed 12 native item, library integration and presentation tests, including both layouts for drop/edge/cancellation cases.
- Synthetic 50/200/500-item offset-reversal diagnostics kept document and item geometry stable. All six cases observed nine visible/reused item instances in the 1000-by-700-point fixture. Average synchronous scroll/layout work was approximately 2.9–3.3 ms; this is neither displayed frame rate nor a comparable before/after benchmark.
- Full-window integration checks cover the actual sidebar, nonzero scroll offset, every grid column and gap, native drop event coordinates, foreign/stale payloads, filtered-source expansion, titlebar overflow, bottom scrolling, sidebar/outside exclusion and cancellation without backend writes.

The obsolete diagnostics for the removed bridge and asynchronous transfer implementation were replaced by native layout, item, presentation and integration tests. Historical logs remain local diagnostic records, not active source acceptance tests. Native trackpad momentum and physical drag feedback still require Frank's manual acceptance; no claim is made that a programmatic offset trajectory proves those interactions. The new local optimized build is not automatically launched or installed.
