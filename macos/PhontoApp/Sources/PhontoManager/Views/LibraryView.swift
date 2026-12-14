import SwiftUI
import PhontoCore

struct LibraryView: View {
    @Bindable var store: AppStore
    @Binding var layoutMode: LibraryLayoutMode

    init(store: AppStore, layoutMode: Binding<LibraryLayoutMode> = .constant(.grid)) {
        self.store = store
        _layoutMode = layoutMode
    }

    var body: some View {
        GeometryReader { viewport in
            contents.frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.isReordering { reorderBar }
            if store.libraryRefreshFailure == nil && !store.catalogCompatibility.permitsActivation { catalogCompatibilityBar }
            HStack {
                if !store.isReordering { LibraryFilterMenu(store: store) }
                if store.libraryFilter == .all {
                    Text(L10n.text("ui.library.introduction")).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Text(L10n.plural("ui.library.count", store.filteredItems.count)).foregroundStyle(.secondary).fixedSize()
            }.frame(minHeight: 22)
                .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 12)
            if store.resourcesNeedAttention && !store.isReordering { resourceRecoveryBar }
            if store.filteredItems.isEmpty {
                ContentUnavailableView {
                    Label(store.search.isEmpty && store.libraryFilter == .all ? L10n.text("ui.library.empty") : L10n.text("ui.library.no_matches"), systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(store.search.isEmpty && store.libraryFilter == .all ? L10n.text("ui.library.empty_description") : L10n.text("ui.library.no_matches_description"))
                } actions: {
                    if store.libraryFilter != .all {
                        Button(L10n.text("organize.all")) { store.libraryFilter = .all; store.search = "" }
                    } else if store.search.isEmpty { Button(L10n.text("ui.library.add_video_menu")) { store.pickVideos() }.buttonStyle(.borderedProminent) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { NativeWallpaperLibrary(store: store, mode: layoutMode) }
            if let notice = store.notice {
                HStack {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.text("ui.common.close")) { store.notice = nil }.buttonStyle(.link)
                }.padding()
            }
        }
    }

    private var reorderBar: some View {
        HStack(spacing: 12) {
            Label(L10n.text("ui.library.reorder_description"), systemImage: "arrow.up.arrow.down")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if store.operationActive { ProgressView().controlSize(.small) }
            Button(L10n.text("ui.common.cancel")) { store.cancelReorder() }.disabled(store.operationActive || store.quitPending)
            Button(L10n.text("ui.library.save_order")) { store.confirmReorder() }
                .buttonStyle(.borderedProminent).disabled(!store.canSaveReorder)
        }.padding(.horizontal, 24).padding(.vertical, 12).background(.tint.opacity(0.08))
    }

    private var catalogCompatibilityBar: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Label(store.catalogCompatibility.userMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(L10n.text("ui.common.details")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.format("catalog.local_version", catalogVersion(store.catalogCompatibility.localVersion)))
                        Text(L10n.format("catalog.system_version", catalogVersion(store.catalogCompatibility.systemVersion)))
                        if let detail = store.catalogCompatibility.detail {
                            Text(verbatim: detail).fixedSize(horizontal: false, vertical: true)
                        }
                    }.font(.caption).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).accessibilityIdentifier("library-catalog-details")
            }
            Spacer(minLength: 8)
            if store.catalogCompatibility.canUpgrade && store.supportsCatalogUpgrade {
                Button(L10n.text("catalog.repair")) { store.openCatalogUpgrade() }
                    .disabled(!store.canOpenCatalogUpgrade).accessibilityIdentifier("library-upgrade-catalog")
            } else {
                Button(L10n.text("app.refresh")) { store.refresh() }
                    .disabled(store.isReading || store.operationActive || store.maintenancePresented || store.quitPending)
            }
        }.padding(.horizontal, 24).padding(.vertical, 12).background(.orange.opacity(0.08))
            .accessibilityIdentifier("library-catalog-compatibility")
    }

    private func catalogVersion(_ version: UInt64?) -> String {
        version.map(String.init) ?? L10n.text("catalog.version_unknown")
    }

    private var resourceRecoveryBar: some View {
        HStack(alignment: .center, spacing: 16) {
            Label {
                Text(store.missingResourceCount > 0
                    ? L10n.plural("resources.missing_count", store.missingResourceCount)
                    : store.unprotectedResourceCount > 0
                    ? L10n.plural("resources.unprotected_count", store.unprotectedResourceCount)
                    : L10n.text("resources.review_needed"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: store.missingResourceCount > 0 ? "exclamationmark.triangle" : "shield")
            }
            Spacer(minLength: 8)
            Button(L10n.text(store.missingResourceCount > 0 ? "resources.restore_menu" : "resources.protect_menu")) {
                store.openResourceMaintenance()
            }.disabled(!store.canOpenResourceMaintenance)
                .accessibilityIdentifier("library-recover-resources")
        }.padding(.horizontal, 24).padding(.vertical, 12)
            .background(.secondary.opacity(0.07))
    }
}

struct LibraryPreviewView: View {
    let item: WallpaperItem
    @Environment(\.dismiss) private var dismiss
    @State private var preview = PreviewController()
    var body: some View {
        VStack(spacing: 16) {
            HStack { Text(item.name).font(.title2).fontWeight(.semibold).lineLimit(2); Spacer(); Button(L10n.text("ui.common.done")) { dismiss() }.keyboardShortcut(.defaultAction) }
                .fixedSize(horizontal: false, vertical: true)
            RatioPreviewFrame(videoSize: preview.presentationSize ?? CGSize(width: 16, height: 9), maximumHeight: 460) {
                NativeVideoPreview(player: preview.player)
            }
            HStack {
                Text(L10n.format("ui.preview.speed", preview.playbackSpeed)).monospacedDigit()
                Text(L10n.text("ui.preview.speed_description"))
                Spacer()
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(minWidth: 560, idealWidth: 800, maxWidth: 1040)
            .onAppear { if let path = item.videoPath { preview.load(URL(fileURLWithPath: path)) } }
            .onDisappear { preview.stop() }
    }
}
