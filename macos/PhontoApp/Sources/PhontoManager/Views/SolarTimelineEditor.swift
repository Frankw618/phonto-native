import SwiftUI
import PhontoCore

/// Only this subtree observes scrubbing. The preset receives one final selection
/// per native drag (or keyboard/accessibility action), never animation frames.
struct SolarTimelineEditor: View {
    let day: SolarTimelineDay?
    let selection: SolarTimelineSelection
    let commit: (SolarTimelineSelection) -> Void
    @State private var slot: Double?
    @State private var hasCrossing = true
    @State private var scrubbing = false
    @State private var lastCommitted: SolarTimelineSelection?
    @State private var resolvedDay: DateInterval?
    @State private var resolvedLocation: AutomationLocation?

    private struct ResolutionKey: Equatable {
        let day: DateInterval?
        let location: AutomationLocation?
        let selection: SolarTimelineSelection
    }

    var body: some View {
        Group {
            if let day {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(day.dateDescription).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(selectedTime(day)).monospacedDigit().font(.headline)
                    }
                    NativeSolarTimeline(day: day, value: slot ?? 0) { value, finished in
                        scrub(value, finished: finished, day: day)
                    }.frame(height: NativeSolarTimeline.height)
                    if day.sunrise == nil || day.sunset == nil {
                        Text(L10n.text("solar.missing_events")).font(.caption).foregroundStyle(.secondary)
                    }
                    if !SolarSkyStyle.referenceAvailable {
                        Text(L10n.text("solar.colors_unavailable")).font(.caption).foregroundStyle(.secondary)
                    }
                    let position = selectedPosition(day)
                    Text(SolarTimelineSelection(degrees: position.altitudeDegrees, direction: position.direction).summary)
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Label(L10n.text("solar.location_required"), systemImage: "location")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
            }
        }
        .task(id: ResolutionKey(day: day?.interval, location: day?.location, selection: selection)) {
            guard let day else { slot = nil; return }
            // A completed drag already displays its exact chosen sample. Do
            // not move it back to a numerically refined crossing after commit.
            if slot != nil, selection == lastCommitted, resolvedDay == day.interval, resolvedLocation == day.location { return }
            resolvedDay = day.interval; resolvedLocation = day.location
            lastCommitted = nil
            let selected = selection
            let date = await Task.detached(priority: .userInitiated) {
                SolarPositionCalculator().crossing(altitudeDegrees: selected.degrees, direction: selected.direction,
                    on: day.interval.start, location: day.location)
            }.value
            guard !Task.isCancelled, !scrubbing else { return }
            hasCrossing = date != nil
            if let date { slot = day.slot(for: date) }
            else { slot = nil }
        }
    }

    private func scrub(_ value: Double, finished: Bool, day: SolarTimelineDay) {
        let index = day.snappedSlot(value)
        scrubbing = !finished
        if slot != Double(index) { slot = Double(index) }
        hasCrossing = true
        if finished {
            let position = day.ticks[index].position
            let updated = SolarTimelineSelection(degrees: position.altitudeDegrees, direction: position.direction)
            lastCommitted = updated
            if updated != selection { commit(updated) }
        }
    }

    private func selectedPosition(_ day: SolarTimelineDay) -> SolarPosition {
        if let slot { return day.position(at: slot) }
        return SolarPosition(altitudeDegrees: selection.degrees,
            azimuthDegrees: selection.direction == .rising ? 90 : 270, direction: selection.direction)
    }

    private func selectedTime(_ day: SolarTimelineDay) -> String {
        guard hasCrossing, let slot else { return L10n.text("solar.no_crossing") }
        return day.timeDescription(at: slot, locale: AppLanguage.current.locale)
    }

}

