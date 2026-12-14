import AppKit
import Observation
import SwiftUI
import Testing
import PhontoCore
@testable import PhontoManager

private func timelineLocation(_ zone: String = "America/Los_Angeles") -> AutomationLocation {
    AutomationLocation(latitude: 32.88, longitude: -117.23, timeZoneIdentifier: zone)
}

private func timelineDate(_ year: Int = 2026, _ month: Int = 7, _ day: Int = 15,
                          zone: String = "America/Los_Angeles") -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
}

struct SolarTimelineDayTests {
    @Test func fractionalSolarPositionsPreserveDaylightAndQuarterHourSelection() throws {
        let day = try #require(SolarTimelineDay(on: timelineDate(), location: timelineLocation()))
        #expect(day.position(at: 0).altitudeDegrees < 0)
        #expect(day.position(at: Double(day.lastSlot) / 2).altitudeDegrees > 40)
        #expect(day.position(at: Double(day.lastSlot)).altitudeDegrees < 0)
        #expect(day.position(at: 30) == day.ticks[30].position)
        let fractional = day.position(at: 30.25).altitudeDegrees
        let lower = day.ticks[30].position.altitudeDegrees
        let upper = day.ticks[31].position.altitudeDegrees
        #expect((min(lower, upper)...max(lower, upper)).contains(fractional))
        #expect(day.snappedSlot(30.25) == 30,
                "Exact crossing summaries must not change the quarter-hour editing policy")
    }

    @Test func preformattedQuarterHoursMatchFractionalTimeFormattingInBothLanguages() throws {
        for language in ["en-US", "zh-Hans"] {
            let locale = Locale(identifier: language)
            let day = try #require(SolarTimelineDay(on: timelineDate(2026, 11, 1), location: timelineLocation(), locale: locale))
            for index in 0..<day.lastSlot {
                let cached = day.timeDescription(at: Double(index), locale: locale)
                let exact = day.timeDescription(at: Double(index) + 0.00001, locale: locale)
                #expect(cached == exact)
            }
        }
    }

    @Test func normalDayHasEveryQuarterHourAndSharedAstronomicalMarkers() throws {
        let day = try #require(SolarTimelineDay(on: timelineDate(), location: timelineLocation()))
        #expect(day.lastSlot == 96 && day.ticks.count == 97)
        #expect(day.ticks.first?.label == "00:00" && day.ticks.last?.label == "24:00")
        #expect(day.ticks[1].label == "00:15" && day.ticks[2].label == "00:30" && day.ticks[3].label == "00:45")
        #expect(day.ticks[4].label == "01:00")
        for pair in zip(day.ticks, day.ticks.dropFirst()) {
            #expect(pair.1.date.timeIntervalSince(pair.0.date) == 900)
        }
        for marker in [try #require(day.sunrise), try #require(day.noon), try #require(day.sunset)] {
            let slot = day.slot(for: marker)
            #expect(slot > 0 && slot < Double(day.lastSlot))
            #expect(abs(day.date(at: slot).timeIntervalSince(marker)) < 0.001)
        }
        #expect(day.snappedSlot(-2) == 0 && day.snappedSlot(1000) == 96)
        #expect(day.snappedSlot(12.49) == 12 && day.snappedSlot(12.5) == 13)
        #expect(day.snappedSlot(.nan) == 0 && day.snappedSlot(.infinity) == 0)
        #expect(SolarTimelineDay(on: timelineDate(), location: timelineLocation("Invalid/Zone")) == nil)
    }

    @Test func daylightSavingDaysKeepDistinctInstantsForMissingAndRepeatedHours() throws {
        let spring = try #require(SolarTimelineDay(on: timelineDate(2026, 3, 8), location: timelineLocation()))
        let fall = try #require(SolarTimelineDay(on: timelineDate(2026, 11, 1), location: timelineLocation()))
        #expect(spring.lastSlot == 92 && fall.lastSlot == 100)
        #expect(spring.ticks.filter { $0.hour == 2 }.isEmpty)
        let repeated = fall.ticks.filter { $0.label == "01:00" }
        #expect(repeated.count == 2)
        #expect(repeated[1].date.timeIntervalSince(repeated[0].date) == 3600)
        #expect(fall.slot(for: repeated[1].date) - fall.slot(for: repeated[0].date) == 4)
        let locale = Locale(identifier: "en_US")
        #expect(fall.timeDescription(at: fall.slot(for: repeated[0].date), locale: locale)
                != fall.timeDescription(at: fall.slot(for: repeated[1].date), locale: locale))
        #expect(fall.timeDescription(at: Double(fall.lastSlot), locale: locale) == "24:00")
        for day in [spring, fall] {
            #expect(Set(day.ticks.map(\.date)).count == day.ticks.count)
            #expect(day.ticks.last?.date == day.interval.end && day.ticks.last?.label == "24:00")
        }
        let zone = "Australia/Lord_Howe"
        let halfHour = try #require(SolarTimelineDay(on: timelineDate(2026, 4, 5, zone: zone),
            location: AutomationLocation(latitude: -31.55, longitude: 159.08, timeZoneIdentifier: zone)))
        #expect(halfHour.lastSlot == 98)
        #expect(halfHour.ticks.filter { $0.label == "01:30" }.count == 2)
    }
}

@MainActor private final class SolarTimelineFrame { var size = CGSize.zero }

@MainActor @Observable private final class ReloadingSolarDay {
    var day: SolarTimelineDay?
    var selection = SolarTimelineSelection(degrees: -0.833, direction: .falling)
    init(day: SolarTimelineDay) { self.day = day }
}

@MainActor private struct ReloadingSolarFixture: View {
    let state: ReloadingSolarDay
    var body: some View {
        SolarTimelineEditor(day: state.day, selection: state.selection) { state.selection = $0 }
    }
}

@MainActor private func timelineDescendants(_ root: NSView) -> [NSView] {
    [root] + root.subviews.flatMap(timelineDescendants)
}

@MainActor private func settleTimeline(_ host: NSView) async throws {
    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
}

@MainActor private func mountedTimeline(_ host: NSView) throws -> SolarTimelineNativeView {
    try #require(timelineDescendants(host).compactMap { $0 as? SolarTimelineNativeView }.first)
}

@MainActor private func checkTimelineHorizontalBounds(_ host: NSView, width: CGFloat) {
    for control in timelineDescendants(host).compactMap({ $0 as? NSControl })
        where !control.isHiddenOrHasHiddenAncestor && control.bounds.width > 0 && control.bounds.height > 0 {
        let frame = host.convert(control.bounds, from: control)
        #expect(frame.minX >= -1 && frame.maxX <= width + 1)
    }
    for scroll in timelineDescendants(host).compactMap({ $0 as? NSScrollView }) {
        if let document = scroll.documentView {
            #expect(document.frame.width <= scroll.contentView.bounds.width + 1)
        }
    }
}

/// Use an explicit 8-bit context; cacheDisplay may use HDR tone mapping, which
/// obscures the colors in a synthetic visual-review artifact on some displays.
@MainActor private func timelineSnapshot(_ host: NSView, name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["PHONTO_UI_SNAPSHOT_DIRECTORY"] else { return }
    host.layoutSubtreeIfNeeded()
    let scale = host.window?.backingScaleFactor ?? 1
    let width = max(1, Int(ceil(host.bounds.width * scale)))
    let height = max(1, Int(ceil(host.bounds.height * scale)))
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let pixels = try #require(bitmap.bitmapData)
    pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: scale, y: scale)
    context.cgContext.translateBy(x: -host.bounds.minX, y: -host.bounds.minY)
    host.effectiveAppearance.performAsCurrentDrawingAppearance {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(rect: host.bounds).fill()
        host.displayIgnoringOpacity(host.bounds, in: context)
    }
    let destination = URL(fileURLWithPath: directory)
        .appendingPathComponent("\(AppLanguage.current.rawValue)-\(name).png")
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: destination)
}

@Suite(.serialized) @MainActor struct SolarTimelineTests {
    @Test func singleRowMarkersKeepBoundsAndSpacingAtCrowdedTimes() {
        let sizes = [CGSize(width: 104, height: 14), CGSize(width: 112, height: 14), CGSize(width: 100, height: 14)]
        for anchors: [CGFloat] in [[5, 8, 12], [320, 321, 322], [620, 640, 648], [160, 326, 510]] {
            let frames = SolarTimelineMarkerLayout.frames(anchors: anchors, sizes: sizes, width: 652)
            #expect(frames.count == anchors.count)
            #expect(frames.allSatisfy { $0.minY == 0 && $0.minX >= 0 && $0.maxX <= 652 })
            for pair in zip(frames, frames.dropFirst()) { #expect(pair.1.minX >= pair.0.maxX + 8) }
        }
        #expect(SolarTimelineMarkerLayout.frames(anchors: [], sizes: [], width: 652).isEmpty)
        #expect(SolarTimelineMarkerLayout.frames(anchors: [326], sizes: [sizes[1]], width: 652).count == 1)
    }

    @Test func temporarilyUnavailableDayRestoresCommittedCrossingWithoutEditingIt() async throws {
        LayoutTestSupport.prepareApplication()
        let day = try #require(SolarTimelineDay(on: timelineDate(), location: timelineLocation()))
        let state = ReloadingSolarDay(day: day)
        let (host, window) = LayoutTestSupport.mount(ReloadingSolarFixture(state: state), size: CGSize(width: 652, height: 560))
        defer { LayoutTestSupport.unmount(window) }
        try await settleTimeline(host)
        let native = try mountedTimeline(host)
        native.slider.doubleValue = 30
        #expect(native.slider.sendAction(native.slider.action, to: native.slider.target))
        try await settleTimeline(host)
        let committed = state.selection
        state.day = nil
        try await settleTimeline(host)
        state.day = day
        try await settleTimeline(host)
        let restored = try mountedTimeline(host)
        #expect(abs(restored.slider.doubleValue - 30) < 0.01)
        #expect(state.selection == committed, "Reloading presentation data must not edit the chosen solar height")
    }

    @Test func nativeSliderTicksAlignWithTheTimeScaleAndDirectActionsSnapAndCommit() throws {
        LayoutTestSupport.prepareApplication()
        for date in [timelineDate(), timelineDate(2026, 11, 1)] {
            let day = try #require(SolarTimelineDay(on: date, location: timelineLocation()))
            let view = SolarTimelineNativeView(frame: CGRect(x: 0, y: 0, width: 652, height: NativeSolarTimeline.height))
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view; window.setContentSize(CGSize(width: 652, height: NativeSolarTimeline.height))
            defer { LayoutTestSupport.unmount(window) }
            var changes: [(value: Double, finished: Bool)] = []
            view.update(day: day, value: 0, enabled: true) { changes.append(($0, $1)) }
            view.layoutSubtreeIfNeeded()
            #expect(view.markerFrames.count == 3 && view.markerFrames.allSatisfy { $0.minY == 0 })
            #expect(changes.isEmpty, "Mounting must not edit a rule")
            #expect(view.slider.numberOfTickMarks == day.ticks.count)
            #expect(!view.slider.allowsTickMarkValuesOnly && view.slider.isContinuous,
                    "Between gestures, a recalculated crossing must retain its unsnapped position")
            view.update(day: day, value: 10.25, enabled: true) { changes.append(($0, $1)) }
            #expect(view.slider.doubleValue == 10.25, "An existing solar crossing must display its exact time, not silently round on opening")
            #expect(changes.isEmpty)
            let cell = try #require(view.slider.cell as? NSSliderCell)
            let knob = view.convert(cell.knobRect(flipped: view.slider.isFlipped), from: view.slider)
            #expect(abs(knob.midX - view.xPosition(for: day.date(at: 10.25))) <= 1,
                    "The native knob must align with the drawn time scale, not just hold the right numeric value")
            var previous: CGFloat = -.infinity
            for (index, tick) in day.ticks.enumerated() {
                let center = view.convert(view.slider.rectOfTickMark(at: index), from: view.slider).midX
                #expect(center > previous)
                #expect(abs(view.xPosition(for: tick.date) - center) < 0.01)
                #expect(center >= 0 && center <= view.bounds.width)
                previous = center
            }
            for requested in [0.1, 1.49, 1.51, Double(day.lastSlot) - 0.1] {
                view.slider.doubleValue = requested
                let delivered = view.slider.sendAction(view.slider.action, to: view.slider.target)
                #expect(delivered)
                let last = try #require(changes.last)
                #expect(last.value == Double(day.snappedSlot(requested)) && last.finished)
                #expect(view.slider.doubleValue == last.value)
                #expect(view.slider.accessibilityValueDescription() == day.timeDescription(at: last.value, locale: AppLanguage.current.locale))
            }
            #expect(changes.count == 4)
            // Native accessibility delivery is covered separately. Real-window
            // keyboard interaction and mouse tracking remain acceptance checks.
        }
    }

    @Test func compactTimelineUsesAvailableWidthWithoutReservingALandscapePanel() async throws {
        LayoutTestSupport.prepareApplication()
        let day = try #require(SolarTimelineDay(on: timelineDate(), location: timelineLocation()))
        let measured = SolarTimelineFrame()
        var commits: [SolarTimelineSelection] = []
        let content = SolarTimelineEditor(day: day,
            selection: SolarTimelineSelection(degrees: -0.833, direction: .falling)) { commits.append($0) }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { measured.size = $0 }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.locale, AppLanguage.current.locale)
        let (host, window) = LayoutTestSupport.mount(content, size: CGSize(width: 652, height: 560))
        defer { LayoutTestSupport.unmount(window) }
        try await settleTimeline(host)
        let native = try mountedTimeline(host)
        var previousWidth: CGFloat = 0
        var initialHeight: CGFloat?
        for width: CGFloat in [652, 760, 900, 1063, 1064, 1152] {
            window.setContentSize(CGSize(width: width, height: 560))
            try await settleTimeline(host)
            let current = try mountedTimeline(host)
            #expect(current === native, "Resizing must preserve the native tracking control")
            #expect(abs(current.bounds.width - min(width, 780)) < 1)
            #expect(abs(current.bounds.height - NativeSolarTimeline.height) < 1)
            #expect(current.bounds.width >= previousWidth - 0.01)
            previousWidth = current.bounds.width
            #expect(abs(measured.size.width - width) < 1)
            checkTimelineHorizontalBounds(host, width: width)
            #expect(measured.size.height > NativeSolarTimeline.height && measured.size.height <= 150,
                    "The editor must contain the timeline and captions without a 164-point landscape reservation")
            if let initialHeight { #expect(abs(measured.size.height - initialHeight) < 1) }
            else { initialHeight = measured.size.height }
            #expect(commits.isEmpty, "Resizing and initial crossing resolution cannot change the draft")
            if [652, 1063, 1064, 1152].contains(width) {
                try timelineSnapshot(host, name: "solar-timeline-standalone-\(Int(width))")
            }
        }
        native.slider.doubleValue = 48.4
        let delivered = native.slider.sendAction(native.slider.action, to: native.slider.target)
        #expect(delivered && commits.count == 1)
        #expect(commits.first?.degrees == day.ticks[48].position.altitudeDegrees)
        #expect(commits.first?.direction == day.ticks[48].position.direction)
    }

    @Test func missingSolarMarkersKeepTheTimelineCompactWithoutAPlaceholderPreview() async throws {
        LayoutTestSupport.prepareApplication()
        let location = AutomationLocation(latitude: 69.65, longitude: 18.95, timeZoneIdentifier: "Europe/Oslo")
        let day = try #require(SolarTimelineDay(on: timelineDate(zone: "Europe/Oslo"), location: location))
        #expect(day.sunrise == nil && day.sunset == nil)
        let measured = SolarTimelineFrame()
        var commits = 0
        let content = SolarTimelineEditor(day: day,
            selection: SolarTimelineSelection(degrees: -0.833, direction: .falling)) { _ in commits += 1 }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { measured.size = $0 }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        let (host, window) = LayoutTestSupport.mount(content, size: CGSize(width: 652, height: 300))
        defer { LayoutTestSupport.unmount(window) }
        try await settleTimeline(host)
        let native = try mountedTimeline(host)
        #expect(abs(native.bounds.width - 652) < 1)
        #expect(measured.size.height > NativeSolarTimeline.height && measured.size.height < 200)
        #expect(commits == 0)
    }

    @Test func nativeAccessibilityEditsSnapAndDeliverOneFinalCommit() throws {
        LayoutTestSupport.prepareApplication()
        let day = try #require(SolarTimelineDay(on: timelineDate(), location: timelineLocation()))
        let view = SolarTimelineNativeView(frame: CGRect(x: 0, y: 0, width: 652, height: NativeSolarTimeline.height))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { LayoutTestSupport.unmount(window) }
        var changes: [(value: Double, finished: Bool)] = []
        view.update(day: day, value: 30, enabled: true) { changes.append(($0, $1)) }
        view.layoutSubtreeIfNeeded()
        // AppKit can return false after dispatching the native action; verify
        // the observable value and final callback rather than its return flag.
        _ = view.slider.accessibilityPerformIncrement()
        #expect(changes.count == 1)
        let incremented = try #require(changes.last)
        #expect(incremented.value > 30 && incremented.value == incremented.value.rounded() && incremented.finished)
        _ = view.slider.accessibilityPerformDecrement()
        #expect(changes.count == 2)
        let decremented = try #require(changes.last)
        #expect(decremented.value < incremented.value && decremented.value == decremented.value.rounded() && decremented.finished)
        #expect(view.slider.accessibilityValueDescription() ==
            day.timeDescription(at: decremented.value, locale: AppLanguage.current.locale))
    }

    @Test func fullPresetEditorFitsMinimumAndWideWindowsWithoutSaving() async throws {
        LayoutTestSupport.prepareApplication()
        let item = try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: [
            "id": "11111111-2222-4333-8444-555555555555", "name": "Synthetic solar wallpaper · 日落后的城市灯光",
            "resource_state": "ready", "selection": "not_selected", "can_delete": true, "can_rename": true
        ]))
        var rule = AutomationRuleDraft()
        rule.kind = .solar; rule.targetID = item.id
        let draft = AutomationPresetDraft(name: "Solar timeline · 一天的光线", mode: .create, rules: [rule])
        for size in [CGSize(width: 700, height: 720), CGSize(width: 1200, height: 720)] {
            var saves = 0, cancellations = 0
            let (host, window) = LayoutTestSupport.mount(AutomationPresetEditor(draft: draft, items: [item],
                solarLocation: timelineLocation(), save: { _ in saves += 1 }, cancel: { cancellations += 1 })
                .environment(\.locale, AppLanguage.current.locale), size: size)
            defer { LayoutTestSupport.unmount(window) }
            window.setContentSize(size)
            try await settleTimeline(host)
            let native = try mountedTimeline(host)
            #expect(native.bounds.width > 600 && native.bounds.width <= 780.01)
            #expect(host.fittingSize.width <= size.width + 1 && host.fittingSize.height <= size.height + 1)
            checkTimelineHorizontalBounds(host, width: size.width)
            #expect(saves == 0 && cancellations == 0)
            native.slider.doubleValue = 48.4
            #expect(native.slider.sendAction(native.slider.action, to: native.slider.target))
            try await settleTimeline(host)
            #expect(native.slider.doubleValue == 48)
            #expect(saves == 0 && cancellations == 0,
                    "Choosing a timeline value edits only the preset draft; persistence waits for explicit Save")
            try timelineSnapshot(host, name: "solar-timeline-full-editor-\(Int(size.width))")
        }
    }
}
