# Library reordering preparation

> Historical investigation, superseded by the native collection implementation. The proposals, source descriptions and open questions below describe the research date, not the current app. Current behavior belongs to [Library ordering](../ARCHITECTURE.md#library-ordering); maintained checks belong to [Library layout and edge-scroll acceptance](../DEVELOPMENT.md#library-layout-and-edge-scroll-acceptance).

Research date: October 17, 2026 (America/Los_Angeles).

Status at the time of research: source and API investigation only. The implementation, installed app, real wallpaper library, and release metadata had not been changed by this work. No app was launched, no mouse-drag experiment was performed, and no build or test was run. Recommendations and proposed acceptance criteria below are not verified runtime behavior.

Source baseline: Git HEAD `3d696e492ceafd5248f699b5be2f4f001d2a57ed`, with substantial pre-existing uncommitted work. The source findings describe the current working-tree files, not an assertion that the installed bundle was built from exactly these bytes. Existing edits were preserved.

## Recommended direction

Retain the current grid as the default browsing layout and add a compact, one-wallpaper-per-row layout. Both should use the same draft order, validated internal drag payload, canonical insertion destination, and continuous edge-autoscroll controller. Preserve the existing Save Order / Cancel workflow and the Rust transaction boundary.

First prototype the macOS 26-compatible SwiftUI approach: existing typed drag sessions, `ScrollPosition`, and scroll geometry, with a small session-scoped periodic driver. Use an AppKit bridge only if that prototype demonstrates a concrete limitation. Do not raise the deployment target or add dependencies for this feature. The new system `reorderable` API is a promising macOS 27 option, but adopting it alone would drop the current macOS 26 support.

## What is causing the reported display

The current surface is a `ScrollView` containing an adaptive `LazyVGrid`; there is no alternative list layout. Every card independently tracks its drop state and draws a line on either its leading or trailing edge, depending on whether the pointer is in the left or right half. The existing 20-point column gap separates those two possible lines. See `LibraryView.swift` (superseded source reference) and `ReorderDropTarget` (superseded source reference).

Those two visual locations can mean exactly the same order. For adjacent cards A and B, dropping after A is translated to dropping before the next non-dragged item, while dropping before B directly names B. Therefore the line at A's right edge and the line at B's left edge can both represent “before B.” They are separate hit regions and drawings, not two distinct ordering operations. The screenshot symptom is consistent with this code; it does not by itself demonstrate an incorrect saved order. See `ReorderTypedDrop.receive` (superseded source reference).

The current marker also appears for destinations that leave the order unchanged, including parts of the dragged card and its original slot. The model rejects a self-target and avoids assigning an unchanged array, but the marker does not ask the model whether the destination would change anything. See `AppStore.moveReorderItem` (superseded source reference).

There is no project-owned edge-autoscroll driver, bound `ScrollPosition`, or scroll-geometry handling on this library scroll view. Its leading and trailing whitespace targets are part of the scrolling content, not fixed edge zones. This establishes the missing app logic, but does not claim that SwiftUI provides no incidental scrolling in any OS configuration. The user's reported inability to traverse the library in one drag remains a runtime symptom to reproduce.

## Proposed interaction design

- Add a native segmented grid/list view switch near the library controls, with localized labels, help text, and accessibility names. Default to grid and persist only the selected presentation preference. Do not create a new settings screen.
- Use approximately 76–84-point compact rows with a 96 × 54 thumbnail, a prominent name, processing and size on a secondary line, and status, preview, and an action menu toward the trailing side. These dimensions are initial design values, not a fixed contract. Keep warnings about missing resources, ownership, and current selection visible or clearly accessible; compactness must not hide blocking states.
- Reuse the same item model and commands in both layouts. Selecting list view must not copy the library, submit an order, or modify the wallpaper catalog.
- Preserve the active reorder draft and the top visible item ID when switching layouts. Disable layout switching during the physical drag so the active target and coordinate system cannot disappear beneath the pointer. If typed delivery is still pending after release, allow switching only when the accepted drop intent has already been captured independently of the old layout; otherwise keep the control disabled until delivery resolves.
- Keep the existing reorder banner and explicit Save Order / Cancel. Update “Drag cards” wording to work in both layouts. Normal imports continue to append unless a separate behavior change is requested.
- Show one insertion cue per logical destination. In list view use a full row-boundary horizontal line. In grid view use a centered inter-card line for same-row boundaries. For a row transition, the proposed canonical cue is at the leading edge of the next non-dragged item's row; a hit at the previous row's tail maps to that same cue. The `end` destination uses the final row's trailing edge. Verify these choices with partial rows and changing column counts; never alternate between two drawings for the same logical destination.
- Use a smaller drag preview containing the thumbnail and name rather than the entire card and its buttons. Dim the source while retaining its space. Hide or neutralize the marker for an unchanged destination, rather than implying a new placement.
- As an optional follow-up, consider menu actions such as Move to Beginning / Move to End for keyboard and accessibility users. They should update the same unsaved draft and are not a substitute for the requested drag behavior.

Apple's [drag-and-drop HIG](https://sosumi.ai/design/human-interface-guidelines/drag-and-drop) supports a clear cue for one destination at a time, alternate ways to accomplish drag operations, and scrolling within a destination while stopping when the drag leaves it. The row dimensions, persistence choice, and preview content above are product recommendations rather than Apple requirements.

## Shared insertion model

Represent a destination as `before(itemID)` or `end`, rather than a card edge or mutable array index. Resolve the target against the complete draft after excluding the dragged ID, then calculate the prospective result. This gives grid and list layouts one ordering language and lets them recognize equivalent hit regions and no-op moves.

The same pure resolver should serve hover feedback, drop validation, accessible move commands, and the final model operation. A separate geometry layer maps pointer position to that destination. The view must not draw one result during hover and independently derive a different result at drop time.

The final typed action must not read only the live hover state: the native source can end and clear visual state before asynchronous payload delivery completes. Preserve an immutable drop intent/geometry revision keyed to the session, or derive the intent from the accepted destination and its supplied drop session. Validate it against the current complete draft; reject a missing source or a vanished explicit target rather than silently interpreting it as `end`.

Keep stable item IDs. Recompute destinations when the draft, viewport, item frames, or scroll position changes. Resolve the exact drop against a current geometry snapshot. Clear a target if its item disappears; do not reuse an old numeric index after reconciliation.

Include the spaces between cards/rows and the leading/trailing whitespace in hit testing. A visible line in a gap is insufficient if releasing directly over that gap rejects the drop. Cover gaps with deliberately partitioned item hit regions or dedicated non-overlapping targets, and verify the native destination routing; a drawing-only overlay must keep hit testing disabled.

Keep physical drag state separate from typed-transfer authorization. For example, a lightweight presentation coordinator can own the current native session ID, last pointer location, viewport geometry, canonical destination, and autoscroll task. `AppStore` continues to own the draft and accepted payload token. It is important that ending an animation or scrolling task does not prematurely revoke a typed drop that is already in flight.

## Current constraints to preserve

- `AppStore` owns an ID-only reorder draft, pauses filtering during reordering, and gates conflicting queue/import operations. Save is the only point that invokes the backend; cancel discards the draft. See `AppStore.swift` (superseded source reference) and [ordering architecture](../ARCHITECTURE.md#library-ordering).
- Source payload generation can happen during layout and accessibility prefetch. It must remain free of draft creation and side effects. Only an actual native session activates drag authority. See `offeredReorderDrag` (superseded source reference).
- The public-data-subtype `Transferable`, single-item check, and session token reject external text/files, stale payloads, and cross-app reorder attempts. The compact layout must use the same authorization path. See [ReorderDragSupport.swift](../../macos/PhontoApp/Sources/PhontoManager/Views/ReorderDragSupport.swift).
- Session state is owned by the stable library, not a lazy card that may unmount. A native `.ended(.move)` can arrive before the typed action. Stop autoscroll and clear visual hover immediately when the physical session ends, while retaining only the existing pending typed authorization until its consumer or cancellation/replacement handles it. See `ReorderDragSessions` (superseded source reference).
- The architecture explicitly records that separate whitespace targets avoid interception by a parent `ScrollView` destination. Do not solve pointer tracking by casually adding a competing full-surface accepting `dropDestination`. Start by observing the stable source session; if a consolidated destination is proposed, it must replace competing routing deliberately and pass real drag acceptance. See [ARCHITECTURE.md](../ARCHITECTURE.md#library-ordering).
- Preserve Save failure, committed-save/reload-failure, save-and-quit, queue resumption, and refresh reconciliation behavior. No Rust protocol, media resource, system selection, or category ownership change is needed for the proposed presentation work.
- Refresh remains available during reorder mode. Beginning a library read makes drops temporarily ineligible, and reconciliation can remove existing IDs or append new ones. Stop the scroll driver and invalidate its candidate when a read/save starts; recompute from fresh draft and geometry afterward, even when the dragged ID survives. See `toolbar refresh` (superseded source reference) and `draft reconciliation` (superseded source reference).

## API evidence and implementation options

### Toolchain and availability

The package declares macOS 26.0 in `Package.swift` (superseded source reference). During this investigation, sourcing the read-only selection portion of [common.sh](../../script/lib/common.sh) and querying the selected tools reported:

| Component | Observed value |
| --- | --- |
| Selected Xcode | `/Applications/Xcode.app/Contents/Developer` |
| Xcode | 27.1, build 27A9275 |
| Selected macOS SDK | 27.0 |
| Swift | 6.4, swiftlang-6.4.0.34.1 |
| Rust | 1.99.0, b940084d7 |
| Cargo | 1.99.0, 5f94df478 |

These are a dated observation, not instructions to pin or upgrade tools. No global `xcode-select` setting was changed. Availability was also inspected in the selected SDK's `SwiftUI.swiftinterface`; that interface is authoritative for compiling this checkout. In particular, a documentation example used a drag phase pattern that differs from the installed signature, so implementation should follow the installed API rather than copy the sample verbatim.

| Approach | Verified API / limits | Assessment for this work |
| --- | --- | --- |
| `List` with `ForEach.onMove` | `onMove` is available on macOS 10.15+ and delivers source offsets and a destination offset relative to the underlying collection. | Viable native compact-list prototype. It does not solve grid interaction and would introduce a second event/ordering adapter. Do not assume its layout or autoscroll meets the full requirement without mounting it and dragging. |
| Existing typed SwiftUI sessions plus `ScrollView` | macOS 26+ drag/drop sessions expose local location and phases; `onDragSessionUpdated` and `onDropSessionUpdated` are available on macOS 26. | Best starting point for preserving the tested payload/session boundary and sharing behavior across both layouts. No need to migrate backward to `DropDelegate`. |
| `ScrollPosition` and `onScrollGeometryChange` | macOS 15+; `scrollTo(y:)` controls a pixel position and clamps to content size; geometry exposes offset, insets, container size, and visible rect. | Fits the current deployment target. Requires a session-scoped periodic driver and native drag testing; the APIs alone are not an autoscroll feature. |
| `reorderable` and `reorderContainer` | macOS 27+ in current Apple documentation and installed SDK. Supports lists, stacks, grids and custom layouts, with a system placeholder and ID-based move difference delivered at the end. | Promising optional macOS 27 path, but not a sole macOS 26 implementation. Adding an availability split now means testing and maintaining two behaviors. Do not silently raise the minimum OS. |
| Narrow AppKit scroll/drag bridge | `NSDraggingDestination` provides periodic dragging updates even when the pointer is stationary; `NSView.autoscroll(with:)` supports repeated calls for continued scrolling. | Fallback for a demonstrated SwiftUI capability gap. Keep it limited to scrolling and pointer/lifecycle delivery, with SwiftUI/AppStore retaining ordering ownership. |

Primary references: [onMove](https://sosumi.ai/documentation/swiftui/dynamicviewcontent/onmove(perform:)), [DragSession](https://sosumi.ai/documentation/swiftui/dragsession), [DropSession](https://sosumi.ai/documentation/swiftui/dropsession), [onDragSessionUpdated](https://sosumi.ai/documentation/swiftui/view/ondragsessionupdated(_:)), [onDropSessionUpdated](https://sosumi.ai/documentation/swiftui/view/ondropsessionupdated(_:)), [scrollTo(y:)](https://sosumi.ai/documentation/swiftui/scrollposition/scrollto(y:)), [scroll geometry](https://sosumi.ai/documentation/swiftui/view/onscrollgeometrychange(for:of:action:)), [reorderable](https://sosumi.ai/documentation/swiftui/dynamicviewcontent/reorderable()), and [reorderContainer](https://sosumi.ai/documentation/swiftui/view/reordercontainer(for:isenabled:move:)).

Apple's [reordering overview](https://sosumi.ai/documentation/swiftui/reordering-items-in-lists-stacks-grids-and-custom-layouts) and [WWDC26 code-along](https://sosumi.ai/videos/play/wwdc2026/271) describe placeholder movement and container-local reordering. Neither fetched source explicitly guarantees the stationary-pointer edge-autoscroll behavior required here. Treat that behavior as an acceptance gate even if trying the macOS 27 API.

### Continuous edge autoscroll

Define the hot zones at the top and bottom of the library's visible scroll viewport, not at the whole window edge, reorder banner, toolbar, sidebar, or document-content edge. A preliminary zone depth of 40–56 points with a short initial dwell is reasonable for a prototype; tune it by actual pointer use, rather than making it a fixed requirement.

While an authorized physical drag remains inside a hot zone, drive scrolling from elapsed time and distance into the zone. Begin gently and increase the bounded speed near the edge. Continue while the pointer is stationary; moving away, leaving the viewport, reaching the content boundary, ending/cancelling the session, changing pages, or unmounting must stop it. A timer or task must belong to one native session ID so old callbacks cannot restart a subsequent drag.

For the SwiftUI prototype:

1. Bind one `ScrollPosition` to the actual library scroll view and observe a small equatable geometry snapshot containing only the needed values.
2. Observe drag location at the stable library boundary already receiving source session callbacks. Explicitly verify which local coordinate space the location uses there. Convert item frames and pointer position into one named viewport space; do not compare card-local `x/y` directly with window-global bounds.
3. Keep the periodic tick independent of new pointer-movement callbacks. Compute the next offset from the most recent actual scroll geometry and elapsed time, clamp to valid content limits, and avoid enqueuing overlapping animated scroll-to operations.
4. After scrolling, recompute the canonical target under the same stationary pointer from newly visible item frames. Scrolling without target recomputation produces a misleading line or a drop into the previous position.
5. Keep tick state and geometry updates out of broad application invalidation paths. The native drag loop must be tested to establish that the chosen timer/task continues running during drag tracking.

SwiftUI documents [drag location](https://sosumi.ai/documentation/swiftui/dragsession/location) and [drop location](https://sosumi.ai/documentation/swiftui/dropsession/location) as local coordinates. [ScrollGeometry](https://sosumi.ai/documentation/swiftui/scrollgeometry) supplies the actual visible area and offset. [onScrollGeometryChange](https://sosumi.ai/documentation/swiftui/view/onscrollgeometrychange(for:of:action:)) specifically advises limiting state changes because scroll geometry updates frequently. These APIs support the proposed ingredients; the timing, hit testing, and coordinate conversion still need a real prototype.

### AppKit fallback boundary

If the SwiftUI prototype cannot continuously scroll during native tracking or cannot deliver coherent pointer geometry, use a small `NSViewRepresentable`/coordinator for the missing capability. Avoid replacing the entire library with `NSCollectionView` or `NSTableView` merely to obtain a timer.

[wantsPeriodicDraggingUpdates](https://sosumi.ai/documentation/appkit/nsdraggingdestination/wantsperiodicdraggingupdates()) documents updates even when the pointer and modifiers do not change. [NSView.autoscroll(with:)](https://sosumi.ai/documentation/appkit/nsview/autoscroll(with:)) documents repeated calls for continuous scrolling, but its trigger is an event outside the clip view; it is not a direct implementation of an inside-edge hot zone. For a custom interior zone, a coordinator may need explicit clip scrolling with constrained bounds rather than assuming `autoscroll` matches the desired UX.

AppKit's [draggingLocation](https://sosumi.ai/documentation/appkit/nsdragginginfo/dragginglocation) is in the destination window's base coordinates, and `autoscroll(with:)` expects that same base system. Convert it through the owning view and account for flipped coordinates. Use the visible clip bounds rather than screen bounds. The [scroll(to:)](https://sosumi.ai/documentation/appkit/nsclipview/scroll(to:)) API changes the clip origin; keep scroller reflection and content bounds coherent if using it directly.

Do not register an accepting transparent AppKit overlay over the SwiftUI cards without proving routing: it can steal typed destinations and normal button input. An observation-only scroll bridge should not accept payloads. If an AppKit destination becomes necessary, it must intentionally own and forward the same validated drop contract, not weaken it to “the pasteboard advertises our type.” Use [draggingEnded](https://sosumi.ai/documentation/appkit/nsdraggingdestination/draggingended(_:)) plus source-session end handling for cleanup, including a drag ending in another destination. Never globally poll unrelated pointer activity after the authorized session ends.

## Implementation sequence and acceptance gates

1. Extract the pure canonical destination/result calculation. Add meaningful tests for equivalent edges, self/no-op destinations, first/last positions, removal before insertion, disappeared IDs, and row transitions. Preserve all existing typed-payload ordering tests.
2. Create an isolated synthetic library prototype with the actual SwiftUI scroll and drag hierarchy, sufficient content for several screens, and a backend stub that rejects all real I/O. Establish stationary-pointer scrolling, source unmounting, final target accuracy, and cancellation before choosing the final scroll implementation.
3. Add the compact row component and persisted grid/list presentation choice, reusing the same item actions. Preserve the draft and viewport anchor across a non-drag layout switch; check long English/Chinese names, processing annotations, all resource/ownership states, minimum and wide window sizes, and keyboard/VoiceOver operation.
4. Move visual feedback to the shared canonical destination and add the compact drag preview. Ensure only one marker exists, including gaps and first/last boundaries. Confirm ordinary buttons remain hittable.
5. Integrate edge autoscroll in both layouts using the proven prototype route. Confirm one continuous drag can move the newest last item to the first position, and reverse the journey. Stop immediately after Escape, mouse release, destination exit, page change, session replacement, refresh/save start, and view teardown. Test a stationary pointer at both edges, resize and different grid column counts, trackpad input, short content that cannot scroll, arrival at the absolute bounds, and an immediate next drag. Assert that hovering, scrolling, and changing layout make no backend calls.
6. Run the focused reorder/model/layout/typed-transfer checks and required repository checks for the implemented scope. Then perform authorized native mouse-drag acceptance. Synthetic/logic tests do not prove actual drag registration or interaction quality. A real Save Order requires a separate authorized dry-run and System Settings observation, following [Ordering acceptance](../DEVELOPMENT.md#ordering-acceptance).

Expected production touch points are `LibraryView.swift`, `ReorderDragSupport.swift`, a compact row component, a small view-presentation model/coordinator, shared insertion logic, toolbar/localization resources, and focused tests. `AppStore` should need only narrow adapters if canonical move calculation is extracted; the Rust reorder transaction and version 1 JSON protocol should not change.

Existing starting tests are [ReorderLayoutTests.swift](../../macos/PhontoApp/Tests/PhontoManagerTests/ReorderLayoutTests.swift), [NativeReorderPayloadTests.swift](../../macos/PhontoApp/Tests/PhontoManagerTests/NativeReorderPayloadTests.swift), and reorder cases in [AppStoreTests.swift](../../macos/PhontoApp/Tests/PhontoManagerTests/AppStoreTests.swift). They already protect layout bounds, accessibility prefetch, transfer authorization, and callback-order cases. They are evidence of existing coverage, not evidence that the proposed UX has passed.

## Open prototype questions

- Does the stable SwiftUI source-session observer deliver pointer coordinates consistently while the original lazy card is offscreen, and what conversion is required at its attachment point?
- Does the chosen periodic driver execute smoothly throughout macOS native drag tracking, with accurate geometry updates and target recomputation for a stationary pointer?
- Can marker drawing span the chosen canonical gap without becoming a hit-test surface or stale after grid reflow?
- Is the compact row's density sufficient at the minimum window size while retaining actionable warning states and native controls?
- Is an AppKit fallback actually necessary? Decide from the isolated interaction prototype, not from API-name assumptions.

No runtime conclusion on those questions is claimed by this preparatory investigation.
