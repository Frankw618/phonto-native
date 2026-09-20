import OSLog
import SwiftUI
import PhontoCore

struct LibraryView: View {
    @Bindable var store: AppStore
    @State private var dragSessions = ReorderDragSessions<DragSession.ID>()
    private let columns = [GridItem(.adaptive(minimum: 225, maximum: 330), spacing: 20, alignment: .top)]
    var body: some View {
        GeometryReader { viewport in
            libraryContents.frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
        .onDragSessionUpdated { session in
            switch session.phase {
            case .initial, .active:
                if dragSessions.begin(session.id, itemIDs: session.draggedItemIDs(for: String.self), store: store) {
                    let dataType = ReorderDragPayload.contentType.conforms(to: .data)
                    reorderDragLogger.notice("Native reorder drag session activated; dataType=\(dataType, privacy: .public)")
                }
            case .ended(let operation):
                let moved = operation == .move
                dragSessions.end(session.id, moved: moved, store: store)
                reorderDragLogger.notice("Native reorder drag session ended; moved=\(moved, privacy: .public)")
            case .dataTransferCompleted:
                dragSessions.transferred(session.id, store: store)
            default: break
            }
        }
        .onDisappear { dragSessions.cancelAll(store: store) }
    }

    private var libraryContents: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.isReordering { reorderBar }
            HStack {
                Text(L10n.text("ui.library.introduction"))
                    .font(.body).foregroundStyle(.secondary)
                Spacer()
                Text(L10n.plural("ui.library.count", store.items.count)).foregroundStyle(.secondary)
            }.frame(minHeight: 22)
                .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 12)
            if store.filteredItems.isEmpty {
                ContentUnavailableView {
                    Label(store.search.isEmpty ? L10n.text("ui.library.empty") : L10n.text("ui.library.no_matches"), systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(store.search.isEmpty ? L10n.text("ui.library.empty_description") : L10n.text("ui.library.no_matches_description"))
                } actions: {
                    if store.search.isEmpty { Button(L10n.text("ui.library.add_video_menu")) { store.pickVideos() }.buttonStyle(.borderedProminent) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Color.clear.frame(height: 8)
                        .contentShape(Rectangle())
                        .modifier(ReorderDropTarget(store: store, target: store.orderedItems.first?.id))
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                        ForEach(store.filteredItems) { item in
                            ReorderableCard(store: store, itemID: item.id, offeredToken: dragSessions.offeredToken) {
                                WallpaperCard(item: item, canMutate: store.mayMutate,
                                          preview: { store.previewItem = item },
                                          delete: { store.deleteCandidate = item },
                                          rename: { store.beginRename(item) },
                                          settings: { store.openSystemWallpaper() },
                                          confirmOwnership: { store.prepareAdoption(item) })
                            }
                        }
                    }.padding(.horizontal, 24).padding(.bottom, 24)
                    Color.clear.frame(height: 60).contentShape(Rectangle())
                        .modifier(ReorderDropTarget(store: store))
                }
            }
            if let notice = store.notice {
                HStack { Text(notice).font(.callout).foregroundStyle(.secondary); Spacer(); Button(L10n.text("ui.common.close")) { store.notice = nil }.buttonStyle(.link) }.padding()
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
}

private struct WallpaperCard: View {
    let item: WallpaperItem
    let canMutate: Bool
    let preview: () -> Void
    let delete: () -> Void
    let rename: () -> Void
    let settings: () -> Void
    let confirmOwnership: () -> Void
    var blocked: Bool { !item.canDelete || item.selection != "not_selected" }
    private var deleteHelp: String {
        if item.ownershipChanged { return L10n.text("ui.library.ownership_help") }
        return blocked ? item.usageGuidance : L10n.text("ui.library.delete_help")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: preview) {
                // Let the grid size the thumbnail; a fill image in a ZStack can
                // report its aspect-derived width and overflow a narrower cell.
                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                    .frame(height: 150)
                    .overlay {
                        if let path = item.thumbnailPath, let image = NSImage(contentsOfFile: path) {
                            Image(nsImage: image).resizable().scaledToFill()
                        } else { Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain).disabled(item.videoPath == nil || item.resourceState != "ready")
                .accessibilityLabel(L10n.format("ui.library.preview_accessibility", item.name))
            Text(item.name).font(.headline).lineLimit(2)
            if let processing = item.processing?.summary {
                Text(processing).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(L10n.format("ui.library.processing_accessibility", processing))
            }
            WallpaperStorageSummary(item: item)
            HStack {
                if let usage = item.usageLabel { Label(usage, systemImage: "checkmark.circle.fill").foregroundStyle(.green).help(item.usageGuidance) }
                else if item.ownershipChanged { Label(L10n.text("ui.library.ownership_changed"), systemImage: "person.crop.circle.badge.questionmark").foregroundStyle(.orange).help(L10n.text("ui.library.ownership_help")) }
                else if item.selection == "unknown" { Label(L10n.text("ui.library.selection_unknown"), systemImage: "questionmark.circle").foregroundStyle(.secondary) }
                else if item.resourceState != "ready" { Label(L10n.text("ui.library.resource_problem"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                else { Text(L10n.text("ui.library.available")).foregroundStyle(.secondary) }
                Spacer()
            }.font(.caption)
            HStack {
                Button(L10n.text("ui.common.preview"), action: preview).disabled(item.videoPath == nil || item.resourceState != "ready")
                    .accessibilityLabel(L10n.format("ui.library.preview_wallpaper_accessibility", item.name))
                Spacer()
                if item.ownershipChanged {
                    Button(L10n.text("ui.library.confirm_ownership"), action: confirmOwnership).buttonStyle(.link).font(.caption)
                        .disabled(!canMutate)
                        .accessibilityLabel(L10n.format("ui.library.adopt_accessibility", item.name))
                } else if blocked {
                    Button(L10n.text("ui.library.go_to_settings"), action: settings).buttonStyle(.link).font(.caption)
                }
                Button(role: .destructive, action: delete) { Image(systemName: "trash") }
                    .disabled(!canMutate || blocked)
                    .help(deleteHelp)
                    .accessibilityLabel(L10n.format("ui.library.delete_accessibility", item.name))
            }
        }.padding(12)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary, lineWidth: 1))
            .contextMenu {
                Button(L10n.text("ui.library.rename_menu"), action: rename)
                    .disabled(!canMutate || !item.canRename)
            }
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
