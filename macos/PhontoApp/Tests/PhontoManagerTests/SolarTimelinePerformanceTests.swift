import AppKit
import Foundation
import Testing
import PhontoCore
@testable import PhontoManager

@MainActor @Test func solarTimelineRefreshAndResizeReuseTheColorScaleWithoutEmittingDraftEdits() throws {
    LayoutTestSupport.prepareApplication()
    let location = AutomationLocation(latitude: 40, longitude: -105, timeZoneIdentifier: "America/Denver")
    let day = try #require(SolarTimelineDay(on: Date(timeIntervalSince1970: 1_780_000_000), location: location))
    let view = SolarTimelineNativeView(frame: CGRect(x: 0, y: 0, width: 652, height: NativeSolarTimeline.height))
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false; window.contentView = view
    defer { LayoutTestSupport.unmount(window) }
    var edits = 0
    let changed: (Double, Bool) -> Void = { _, _ in edits += 1 }
    view.update(day: day, value: 36, enabled: true, changed: changed)
    view.layoutSubtreeIfNeeded()
    let cell = try #require(view.slider.cell as? SolarTimelineSliderCell)
    let gradient = try #require(cell.gradient)
    let slider = view.slider
    for width: CGFloat in [652, 780, 652] {
        view.setFrameSize(CGSize(width: width, height: NativeSolarTimeline.height))
        for value in [36.0, 36, 40, 40, 36] {
            view.update(day: day, value: value, enabled: true, changed: changed)
            view.layoutSubtreeIfNeeded()
            #expect(view.slider === slider)
            #expect(cell.gradient === gradient,
                    "Value refreshes and resizing must reuse the immutable day's color scale")
        }
    }
    #expect(edits == 0, "Representable refreshes cannot write a draft or request persistence")
}

@MainActor @Test func solarTimelineNativeUpdatePerformanceDiagnostic() throws {
    guard let directory = ProcessInfo.processInfo.environment["PHONTO_UI_SNAPSHOT_DIRECTORY"],
          let stage = ProcessInfo.processInfo.environment["PHONTO_SOLAR_PERFORMANCE_STAGE"] else { return }
    LayoutTestSupport.prepareApplication()
    let location = AutomationLocation(latitude: 40, longitude: -105, timeZoneIdentifier: "America/Denver")
    let day = try #require(SolarTimelineDay(on: Date(timeIntervalSince1970: 1_780_000_000), location: location))
    let view = SolarTimelineNativeView(frame: CGRect(x: 0, y: 0, width: 780, height: NativeSolarTimeline.height))
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false; window.contentView = view
    defer { LayoutTestSupport.unmount(window) }
    var edits = 0
    let changed: (Double, Bool) -> Void = { _, _ in edits += 1 }
    view.update(day: day, value: 36, enabled: true, changed: changed)
    view.layoutSubtreeIfNeeded()
    for _ in 0..<100 { view.update(day: day, value: 36, enabled: true, changed: changed) }
    var results: [String: Double] = [:]
    for stepped in [false, true] {
        var samples: [Double] = []
        for _ in 0..<5 {
            let duration = ContinuousClock().measure {
                for index in 0..<1000 {
                    view.update(day: day, value: stepped ? Double(index % day.ticks.count) : 36,
                                enabled: true, changed: changed)
                }
            }
            let parts = duration.components
            samples.append((Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000)
        }
        results[stepped ? "stepped_update_microseconds_median" : "unchanged_update_microseconds_median"] = samples.sorted()[2]
    }
    #expect(edits == 0, "Representable refreshes must never commit a rule")
    let output = URL(fileURLWithPath: directory).appendingPathComponent("solar-native-performance-\(stage).json")
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: ["stage": stage, "samples_per_case": 5,
        "updates_per_sample": 1000, "metrics": results,
        "control_height": Double(NativeSolarTimeline.height),
        "scope": "Synchronous colored-timeline update cost; no landscape rendering, displayed FPS or power measurement"],
        options: [.prettyPrinted, .sortedKeys]).write(to: output)
    print("Solar native update diagnostics: \(results)")
}
