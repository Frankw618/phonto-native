import SwiftUI
import PhontoCore
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var store: AppStore
    @State private var dropTarget = false

    var body: some View {
        NavigationSplitView {
            List(selection: $store.page) {
                Label(L10n.text("ui.library.title"), systemImage: "photo.on.rectangle.angled").tag(LibraryPage.wallpapers)
                Label(L10n.text("ui.queue.title"), systemImage: "tray.and.arrow.down").badge(store.queue.pendingCount).tag(LibraryPage.queue)
                    .disabled(store.isReordering)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            VStack(spacing: 0) {
                if let refreshError = store.libraryRefreshFailure {
                    VStack(alignment: .leading, spacing: 0) {
                        // Keep the mutation gate until an actual successful read.
                        ErrorBanner(error: refreshError, isExpanded: $store.refreshDetailsExpanded)
                        Button(!store.isReordering && store.queue.pendingCount > 0 ? L10n.text("ui.library.retry_resume") : L10n.text("ui.library.retry")) {
                            if store.isReordering { store.refresh() } else { store.resumeQueue() }
                        }
                            .disabled(store.operationActive || store.isReading || store.quitPending)
                            .padding(.horizontal, 16).padding(.bottom, 12)
                    }.fixedSize(horizontal: false, vertical: true)
                }
                if let failure = store.failure {
                    ErrorBanner(error: failure, isExpanded: $store.failureDetailsExpanded, dismiss: { store.dismissFailure() })
                }
                if store.backendState != "ready", store.libraryRefreshFailure == nil || store.backendState == "recovery_required" {
                    HStack {
                        Label(store.backendState == "maintenance_required" ? L10n.text("maintenance.required") : store.backendState == "recovery_required" ? L10n.text("ui.library.recovery_required") : L10n.text("ui.library.unavailable"), systemImage: "exclamationmark.triangle")
                        Spacer()
                        if store.backendState == "recovery_required", store.backupID != nil {
                            Button(L10n.text("ui.library.restore_last")) { store.prepareRestore() }
                                .disabled(!store.canPrepareRestore)
                                .accessibilityLabel(L10n.text("ui.library.restore_accessibility"))
                        }
                        if store.backupID != nil { Button(L10n.text("ui.library.view_backups")) { store.openBackups() } }
                        if store.backendState == "maintenance_required" {
                            Button(L10n.text("maintenance.menu")) { store.openMaintenance(uninstall: false) }.disabled(!store.canOpenMaintenance)
                            Button(L10n.text("maintenance.uninstall_menu")) { store.openMaintenance(uninstall: true) }.disabled(!store.canOpenMaintenance)
                        }
                        Button(L10n.text("ui.library.recheck")) { store.refresh() }
                    }.padding().background(.orange.opacity(0.09))
                }
                if store.quitPending {
                    Label(L10n.text("ui.library.quit_pending"), systemImage: "hourglass")
                        .padding().frame(maxWidth: .infinity).background(.blue.opacity(0.08))
                }
                if store.isAnalysisFinishing && !store.editorPresented {
                    HStack { ProgressView().controlSize(.small); Text(L10n.text("ui.analysis.video_finishing")); Spacer() }.padding()
                }
                if store.isPreparing && !store.editorPresented {
                    HStack { ProgressView().controlSize(.small); Text(store.preparationText); Spacer() }.padding()
                }
                switch store.page {
                case .wallpapers: LibraryView(store: store)
                case .queue: QueueView(store: store)
                }
            }
            .alert(L10n.text("ui.library.restore_title"), isPresented: Binding(get: { store.restoreCandidate != nil }, set: { if !$0 { store.restoreCandidate = nil } })) {
                Button(L10n.text("ui.common.cancel"), role: .cancel) { store.restoreCandidate = nil }
                Button(L10n.text("ui.library.restore_backup")) { store.confirmRestore() }.disabled(!store.canConfirmRestore)
            } message: {
                Text(L10n.format("ui.library.restore_confirmation", store.restoreCandidate ?? ""))
            }
            .navigationTitle(store.page.title)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { store.pickVideos() } label: { Label(L10n.text("ui.common.add_video"), systemImage: "plus") }
                        .accessibilityLabel(L10n.text("ui.common.add_video"))
                        .disabled(!store.canPrepareVideos)
                    Button { store.beginReorder() } label: { Label(L10n.text("ui.library.reorder"), systemImage: "arrow.up.arrow.down") }
                        .disabled(!store.canBeginReorder)
                    Button { store.refresh() } label: { Label(L10n.text("ui.library.refresh"), systemImage: "arrow.clockwise") }
                        .disabled(store.operationActive || store.isReading || store.maintenancePresented)
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(id: "search", placement: .primaryAction) {
                    TextField(L10n.text("ui.library.search"), text: $store.search)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .frame(width: 150, height: 28)
                        .disabled(store.isReordering).accessibilityLabel(L10n.text("ui.library.search"))
                }.sharedBackgroundVisibility(.visible)
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(id: "settings", placement: .primaryAction) {
                    Button { store.openSystemWallpaper() } label: { Label(L10n.text("ui.library.settings"), systemImage: "gearshape") }
                        .accessibilityLabel(L10n.text("ui.library.settings_accessibility"))
                }
            }
            .overlay { if dropTarget { RoundedRectangle(cornerRadius: 10).stroke(.tint, lineWidth: 3).padding(8).allowsHitTesting(false) } }
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget) { providers in
                guard store.canPrepareVideos else { return false }
                Task {
                    var urls: [URL] = []
                    for provider in providers {
                        let data: Data? = await withCheckedContinuation { continuation in
                            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in continuation.resume(returning: data) }
                        }
                        if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL { urls.append(url) }
                    }
                    store.prepare(urls)
                }
                return true
            }
        }
        .sheet(isPresented: $store.editorPresented) { EditorView(store: store) }
        .sheet(item: $store.previewItem) { LibraryPreviewView(item: $0) }
        .sheet(item: $store.renameCandidate) { RenameWallpaperView(store: store, item: $0) }
        .sheet(isPresented: $store.maintenancePresented) { MaintenanceView(store: store) }
        .alert(L10n.text("ui.library.delete_title"), isPresented: Binding(get: { store.deleteCandidate != nil }, set: { if !$0 { store.deleteCandidate = nil } })) {
            Button(L10n.text("ui.common.cancel"), role: .cancel) { store.deleteCandidate = nil }
            Button(L10n.text("ui.common.delete"), role: .destructive) { if let item = store.deleteCandidate { store.delete(item) } }
        } message: {
            Text(store.deleteCandidate?.deletionConfirmationMessage ?? "")
        }
        .alert(L10n.text("ui.library.adopt_title"), isPresented: Binding(get: { store.adoptCandidate != nil }, set: { if !$0 { store.cancelAdoption() } })) {
            Button(L10n.text("ui.common.cancel"), role: .cancel) { store.cancelAdoption() }
            Button(L10n.text("ui.library.adopt_confirm")) { store.confirmAdoption() }
        } message: {
            Text(store.adoptionConfirmationMessage)
        }
    }
}

struct ErrorBanner: View {
    let error: BackendFailure
    @Binding var isExpanded: Bool
    var dismiss: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Label(error.userMessage, systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Spacer()
                if let dismiss {
                    Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel(L10n.text("ui.error.dismiss"))
                }
            }
            DisclosureGroup(L10n.text("ui.common.details"), isExpanded: $isExpanded) {
                // SwiftUI measures a split-view column's minimum height at zero
                // width, where long text wraps one character per line. A bounded
                // scroll view keeps that measurement from growing the whole pane
                // taller than the window and pushing the lists out of view.
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if let detail = error.localizedDetail { Text(detail).font(.caption).textSelection(.enabled) }
                        Text(error.message).font(.caption).textSelection(.enabled)
                        if let backup = error.backupID { Text(L10n.format("ui.error.backup", backup)).font(.caption).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }.font(.caption)
        }.padding().background(.orange.opacity(0.08))
            .frame(minWidth: 320)
    }
}
