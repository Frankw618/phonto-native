import AppKit
import SwiftUI
import PhontoCore

/// Native tracking, snapping, keyboard handling and accessibility remain owned
/// by NSSlider. Only its scale/markers and tick appearance are specialized.
struct NativeSolarTimeline: NSViewRepresentable {
    static let height: CGFloat = 82
    let day: SolarTimelineDay
    let value: Double
    let changed: (Double, Bool) -> Void

    func makeNSView(context: Context) -> SolarTimelineNativeView { SolarTimelineNativeView() }

    func updateNSView(_ view: SolarTimelineNativeView, context: Context) {
        view.update(day: day, value: value, enabled: context.environment.isEnabled, changed: changed)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SolarTimelineNativeView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 652, height: Self.height)
    }
}

@MainActor final class SolarTimelineNativeView: NSView {
    let slider = SolarTimelineSlider()
    private(set) var day: SolarTimelineDay?
    private var changed: ((Double, Bool) -> Void)?
    private var lastAccessibilityValue: Double?
    private var lastActionValue: Double?
    private var markerWidth: CGFloat = -1
    private var markers: [Marker] = []
    private(set) var markerFrames: [CGRect] = []
    private let displayLocale = AppLanguage.current.locale
    private let axisAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
    private struct Marker {
        let date: Date
        let label: NSAttributedString
        let color: NSColor
        let size: CGSize
    }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        slider.cell = SolarTimelineSliderCell()
        slider.isContinuous = true
        slider.minValue = 0
        slider.tickMarkPosition = .below
        // A saved rule's recalculated time can lie between ticks. Native mouse
        // tracking enables snapping for its duration; target/actions also snap
        // keyboard and accessibility edits before they reach the draft.
        slider.allowsTickMarkValuesOnly = false
        slider.altIncrementValue = 1
        slider.target = self; slider.action = #selector(sliderChanged)
        slider.started = { [weak self] in self?.lastActionValue = nil }
        slider.finished = { [weak self] in self?.finishTracking() }
        slider.setAccessibilityLabel(L10n.text("solar.timeline"))
        slider.setAccessibilityHelp(L10n.text("solar.timeline_help"))
        addSubview(slider)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(day: SolarTimelineDay, value: Double, enabled: Bool, changed: @escaping (Double, Bool) -> Void) {
        self.changed = changed
        if self.day?.interval != day.interval || self.day?.location != day.location {
            self.day = day
            slider.maxValue = Double(day.lastSlot)
            slider.numberOfTickMarks = day.ticks.count
            (slider.cell as? SolarTimelineSliderCell)?.ticks = day.ticks
            (slider.cell as? SolarTimelineSliderCell)?.gradient = SolarSkyStyle.referenceAvailable ? NSGradient(colors: day.ticks.map {
                NSColor(SolarSkyStyle.horizonColor(atAltitude: $0.position.altitudeDegrees).color)
            }) : nil
            prepareMarkers(day)
            lastAccessibilityValue = nil
            markerWidth = -1
            needsLayout = true
            needsDisplay = true
        }
        if !slider.trackingPointer, slider.doubleValue != value { slider.doubleValue = value }
        if slider.isEnabled != enabled { slider.isEnabled = enabled }
        updateValueDescription()
    }

    override func layout() {
        super.layout()
        let frame = CGRect(x: 0, y: 22, width: bounds.width, height: 34)
        if slider.frame != frame { slider.frame = frame }
        if markerWidth != bounds.width {
            markerWidth = bounds.width
            markerFrames = SolarTimelineMarkerLayout.frames(
                anchors: markers.map { xPosition(for: $0.date) }, sizes: markers.map(\.size), width: bounds.width)
            needsDisplay = true
        }
    }

    @objc private func sliderChanged() {
        guard let day else { return }
        let snapped = Double(day.snappedSlot(slider.doubleValue))
        if slider.doubleValue != snapped { slider.doubleValue = snapped }
        if slider.trackingPointer, lastActionValue == snapped { return }
        lastActionValue = snapped
        updateValueDescription()
        changed?(snapped, !slider.trackingPointer)
    }

    private func finishTracking() {
        guard let day else { return }
        changed?(Double(day.snappedSlot(slider.doubleValue)), true)
        lastActionValue = nil
    }

    private func updateValueDescription() {
        guard let day else { return }
        guard lastAccessibilityValue != slider.doubleValue else { return }
        lastAccessibilityValue = slider.doubleValue
        slider.setAccessibilityValueDescription(day.timeDescription(at: slider.doubleValue, locale: displayLocale))
    }

    func xPosition(for date: Date) -> CGFloat {
        guard let day, day.lastSlot > 0 else { return 0 }
        let first = convert(slider.rectOfTickMark(at: 0), from: slider).midX
        let last = convert(slider.rectOfTickMark(at: day.lastSlot), from: slider).midX
        return first + (last - first) * day.slot(for: date) / Double(day.lastSlot)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let day else { return }
        for (index, tick) in day.ticks.enumerated() where index == 0 || index == day.lastSlot || (tick.minute == 0 && tick.hour.isMultiple(of: 3)) {
            drawLabel(tick.label, atX: xPosition(for: tick.date), y: 64, attributes: axisAttributes)
        }
        for (marker, frame) in zip(markers, markerFrames) {
            marker.label.draw(in: frame)
            marker.color.withAlphaComponent(0.5).setStroke()
            let anchor = xPosition(for: marker.date)
            let path = NSBezierPath(); path.lineWidth = 1
            path.move(to: CGPoint(x: min(frame.maxX - 2, max(frame.minX + 2, anchor)), y: frame.maxY + 2))
            path.line(to: CGPoint(x: anchor, y: 35)); path.stroke()
        }
    }

    private func prepareMarkers(_ day: SolarTimelineDay) {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = day.location.timeZone!
        let values: [(Date?, String, NSColor)] = [
            (day.sunrise, L10n.text("automation.sunrise"), .systemOrange),
            (day.noon, L10n.text("solar.noon"), .secondaryLabelColor),
            (day.sunset, L10n.text("automation.sunset"), .systemOrange)]
        markers = values.compactMap { date, title, color in
            guard let date else { return nil }
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            let text = title + " " + String(format: "%02d:%02d", parts.hour!, parts.minute!)
            let label = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                                                     .foregroundColor: color])
            return Marker(date: date, label: label, color: color, size: label.size())
        }.sorted { $0.date < $1.date }
    }

    private func drawLabel(_ text: String, atX x: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
        let value = text as NSString, size = value.size(withAttributes: attributes)
        value.draw(at: CGPoint(x: max(0, min(bounds.width - size.width, x - size.width / 2)), y: y), withAttributes: attributes)
    }
}

@MainActor final class SolarTimelineSlider: NSSlider {
    private(set) var trackingPointer = false
    var started: (() -> Void)?
    var finished: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        trackingPointer = true
        started?()
        allowsTickMarkValuesOnly = true
        super.mouseDown(with: event)
        allowsTickMarkValuesOnly = false
        trackingPointer = false
        finished?()
    }
}

/// Labels share a baseline; crowded event names move sideways while their
/// leaders continue to point at the exact astronomical time on the scale.
enum SolarTimelineMarkerLayout {
    static func frames(anchors: [CGFloat], sizes: [CGSize], width: CGFloat) -> [CGRect] {
        guard !anchors.isEmpty, anchors.count == sizes.count else { return [] }
        let gap: CGFloat = 8
        var frames = zip(anchors, sizes).map { anchor, size in
            CGRect(x: max(0, min(width - size.width, anchor - size.width / 2)), y: 0, width: size.width, height: size.height)
        }
        for index in 1..<frames.count {
            frames[index].origin.x = max(frames[index].minX, frames[index - 1].maxX + gap)
        }
        if frames.last!.maxX > width {
            frames[frames.count - 1].origin.x = max(0, width - frames.last!.width)
            for index in stride(from: frames.count - 2, through: 0, by: -1) {
                frames[index].origin.x = max(0, min(frames[index].minX, frames[index + 1].minX - gap - frames[index].width))
            }
        }
        return frames
    }
}

@MainActor final class SolarTimelineSliderCell: NSSliderCell {
    var ticks: [SolarTimelineDay.Tick] = []
    var gradient: NSGradient?

    private var travelRect: NSRect {
        // Modern AppKit's default tick rectangles span the full bar, while
        // the knob center travels inside half a knob at each end. Use the
        // public bar/knob metrics for both the custom scale and its markers.
        barRect(flipped: controlView?.isFlipped ?? false).insetBy(dx: knobThickness / 2, dy: 0)
    }

    override func rectOfTickMark(at index: Int) -> NSRect {
        guard numberOfTickMarks > 1 else { return super.rectOfTickMark(at: index) }
        let track = travelRect
        let x = track.minX + CGFloat(index) / CGFloat(numberOfTickMarks - 1) * track.width
        return CGRect(x: x - 1, y: track.maxY + 3, width: 2, height: 9)
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        guard let gradient else { super.drawBar(inside: rect, flipped: flipped); return }
        let track = CGRect(x: travelRect.minX, y: rect.midY - 3, width: travelRect.width, height: 6)
        gradient.draw(in: NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3), angle: 0)
    }
    override func drawTickMarks() {
        NSColor.secondaryLabelColor.withAlphaComponent(isEnabled ? 0.65 : 0.25).setFill()
        for index in 0..<numberOfTickMarks where ticks.indices.contains(index) {
            let rect = rectOfTickMark(at: index), minute = ticks[index].minute
            if minute == 0 || minute == 30 {
                NSBezierPath(roundedRect: CGRect(x: rect.midX - 0.5, y: rect.minY, width: 1,
                                                height: minute == 0 ? 9 : 5), xRadius: 0.5, yRadius: 0.5).fill()
            } else {
                NSBezierPath(ovalIn: CGRect(x: rect.midX - 1, y: rect.minY + 1, width: 2, height: 2)).fill()
            }
        }
    }
}
