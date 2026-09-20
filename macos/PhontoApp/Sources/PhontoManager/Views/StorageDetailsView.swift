import AppKit
import SwiftUI
import PhontoCore

struct WallpaperStorageSummary: View {
    let item: WallpaperItem
    @State private var showsStorage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.storage?.formattedSize ?? L10n.text("ui.common.size_unknown"))
                .accessibilityLabel(L10n.format("ui.storage.managed_size", item.storage?.formattedSize ?? L10n.text("ui.common.size_unknown")))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("ui.storage.location")) { showsStorage = true }
                .buttonStyle(.link)
                .accessibilityLabel(L10n.format("ui.storage.location_accessibility", item.name))
                .popover(isPresented: $showsStorage, arrowEdge: .leading) { StorageDetailsView(item: item) }
        }.font(.caption)
    }
}

/// Paths come only from the helper's checked managed resources. They are shown
/// locally on demand and are never persisted, logged, or derived from a source.
struct StorageDetailsView: View {
    let item: WallpaperItem

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("ui.storage.title")).font(.headline)
            Text(item.name).font(.subheadline).lineLimit(2)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    resource(L10n.text("ui.storage.video"), size: item.storage?.formattedVideoSize, path: item.videoPath)
                    resource(L10n.text("ui.storage.thumbnail"), size: item.storage?.formattedThumbnailSize, path: item.thumbnailPath)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 280)
            Divider()
            Text(L10n.format("ui.storage.total", item.storage?.formattedSize ?? L10n.text("ui.common.size_unknown")))
                .font(.callout).monospacedDigit()
            if item.resourceState == "missing" {
                Text(L10n.text("ui.storage.missing"))
                    .foregroundStyle(.orange).font(.caption)
            }
            Text(L10n.text("ui.storage.size_description"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.padding(20).frame(width: 400)
            .accessibilityIdentifier("wallpaper-storage-details")
    }

    private func resource(_ title: String, size: String?, path: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer(minLength: 8)
                Text(size ?? L10n.text("ui.common.size_unknown")).foregroundStyle(.secondary).monospacedDigit()
            }.font(.callout)
            if let path, item.resourceState != "unsafe" {
                Text(verbatim: path).font(.caption).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.text("ui.storage.reveal")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }.font(.caption)
                    .disabled(item.resourceState != "ready")
                    .accessibilityLabel(L10n.format("ui.storage.reveal_accessibility", title))
            } else {
                Text(L10n.text("ui.storage.unavailable")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

extension WallpaperItem {
    var deletionConfirmationMessage: String {
        guard let storage else {
            return L10n.format("ui.storage.delete_unknown", name)
        }
        let key = storage.reclaimableBytes == 0
            ? "ui.storage.delete_no_reclaim"
            : "ui.storage.delete_reclaim"
        return L10n.format(key, name, storage.formattedSize, storage.formattedReclaimableSize)
    }
}
