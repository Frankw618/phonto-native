import SwiftUI
import PhontoCore

/// Logical counts only. Missing sizes stay unknown. Recovery copies are
/// independent of retired transaction snapshots shown by maintenance.
struct LibraryStorageTotals {
    let playback: UInt64?
    let recovery: UInt64?
    let total: UInt64?
    let largest: [WallpaperItem]

    init(_ items: [WallpaperItem]) {
        func sum(_ bytes: (WallpaperItem) -> UInt64?) -> UInt64? {
            var total: UInt64 = 0
            for item in items {
                guard let size = bytes(item) else { return nil }
                let value = total.addingReportingOverflow(size)
                guard !value.overflow else { return nil }
                total = value.partialValue
            }
            return total
        }
        playback = sum { $0.storage?.totalBytes }
        recovery = sum { $0.protectionState == nil ? nil : $0.durableBytes }
        if let playback, let recovery, !playback.addingReportingOverflow(recovery).overflow {
            total = playback + recovery
        } else { total = nil }
        largest = items.filter { $0.totalManagedBytes != nil }.sorted { ($0.totalManagedBytes ?? 0) > ($1.totalManagedBytes ?? 0) }
    }
}

struct StorageBreakdown: View {
    let items: [WallpaperItem]
    @State private var expanded = false
    var body: some View {
        let summary = LibraryStorageTotals(items)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.text("storage.library_total")).font(.headline)
                Spacer()
                Text(format(summary.total)).font(.headline.monospacedDigit())
            }
            HStack {
                Label(L10n.text("storage.playback"), systemImage: "play.rectangle")
                Text(format(summary.playback)).monospacedDigit()
                Spacer()
                Label(L10n.text("storage.copies"), systemImage: "externaldrive")
                Text(format(summary.recovery)).monospacedDigit()
            }.font(.callout).foregroundStyle(.secondary)
            Text(L10n.text("ui.storage.size_description")).font(.caption).foregroundStyle(.secondary)
            if !summary.largest.isEmpty {
                DisclosureGroup(L10n.text("storage.by_size"), isExpanded: $expanded) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(summary.largest) { item in
                            HStack {
                                Text(item.name).lineLimit(1).help(item.name)
                                Spacer()
                                Text(format(item.totalManagedBytes)).monospacedDigit().foregroundStyle(.secondary)
                            }.font(.callout)
                        }
                    }.padding(.top, 6)
                }
            }
        }
    }
    private func format(_ size: UInt64?) -> String {
        size.map(ManagedStorage.format) ?? L10n.text("storage.unknown_total")
    }
}
