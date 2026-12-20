import SwiftUI
import PhontoCore
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var store: AppStore
    @Bindable var automation: AutomationViewModel
    var loadAutomationOnAppear: Bool
    @State private var dropTarget = false
    @AppStorage(LibraryLayoutMode.preferenceKey) private var libraryLayoutMode: LibraryLayoutMode = .grid

    init(store: AppStore, automation: AutomationViewModel = AutomationViewModel(), loadAutomationOnAppear: Bool = true) {
        self.store = store; self.automation = automation; self.loadAutomationOnAppear = loadAutomationOnAppear
    }

    // Keep both failures visible while giving the user one bounded details
    // area at a time, even when a completed write is followed by a read error.
    private var detailLimit: CGFloat { store.failure != nil && store.libraryRefreshFailure != nil ? 74 : 120 }
    private var refreshDetails: Binding<Bool> {
        Binding(get: { store.refreshDetailsExpanded }, set: { expanded in
            if expanded { store.failureDetailsExpanded = false }
            store.refreshDetailsExpanded = expanded
        })
    }
    private var operationDetails: Binding<Bool> {
        Binding(get: { store.failureDetailsExpanded && !store.refreshDetailsExpanded }, set: { expanded in
            if expanded { store.refreshDetailsExpanded = false }
            store.failureDetailsExpanded = expanded
        })
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $store.page) {
                Label(L10n.text("ui.library.title"), systemImage: "photo.on.rectangle.angled").tag(LibraryPage.wallpapers)
                Label(L10n.text("ui.queue.title"), systemImage: "tray.and.arrow.down").badge(store.queue.pendingCount).tag(LibraryPage.queue)
                    .disabled(store.isReordering)
                Label(L10n.text("automation.title"), systemImage: "clock.arrow.circlepath").tag(LibraryPage.automation)
                    .disabled(store.isReordering)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            VStack(spacing: 0) {
                if store.page == .wallpapers, !store.isReordering, let warning = automation.libraryLocationWarning {
                    HStack(spacing: 12) {
                        // A fixed vertical size turns the split view's zero-width
                        // measurement into a minimum height of one line per character.
                        Label(warning, systemImage: "location.slash").font(.callout)
                        Spacer(minLength: 8)
                        Button(L10n.text("automation.review_location")) { store.page = .automation }
                    }.padding(.horizontal, 20).padding(.vertical, 10).background(.orange.opacity(0.09))
                }
                if let refreshError = store.libraryRefreshFailure {
                    VStack(alignment: .leading, spacing: 0) {
                        // Keep the mutation gate until an actual successful read.
                        ErrorBanner(error: refreshError, isExpanded: refreshDetails, detailLimit: detailLimit)
                        Button(!store.isReordering && store.queue.pendingCount > 0 ? L10n.text("ui.library.retry_resume") : L10n.text("ui.library.retry")) {
                            if store.isReordering { store.refresh() } else { store.resumeQueue() }
                        }
                            .disabled(store.operationActive || store.isReading || store.quitPending)
                            .padding(.horizontal, 16).padding(.bottom, 12)
                    }.fixedSize(horizontal: false, vertical: true)
                }
                if let failure = store.failure {
                    ErrorBanner(error: failure, isExpanded: operationDetails, dismiss: { store.dismissFailure() }, detailLimit: detailLimit)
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
                            Button(L10n.text("maintenance.uninstall_menu")) { store.openMaintenance(uninstall: true) }
                                .disabled(!store.canOpenMaintenance || !automation.canManageServices)
                        }
                        if store.libraryRefreshFailure == nil { Button(L10n.text("ui.library.recheck")) { store.refresh() } }
                    }.padding().background(.orange.opacity(0.09))
                }
                if let undoID = store.undoDeletionID, store.page == .wallpapers {
                    HStack {
                        Text(L10n.text("deletion.undo_hint")).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.text("deletion.undo")) { store.confirmUndoID = undoID }
                            .disabled(!store.mayMutate || automation.busy || automation.hasPresentedEditor)
                    }.padding(.horizontal, 20).padding(.vertical, 8)
                    .alert(L10n.text("deletion.undo"), isPresented: Binding(get: { store.confirmUndoID == undoID },
                        set: { if !$0 { store.confirmUndoID = nil } })) {
                        Button(L10n.text("ui.common.cancel"), role: .cancel) {}
                        Button(L10n.text("deletion.undo")) { store.undoDeletion(undoID, automation: automation) }
                    } message: {
                        Text(L10n.text(store.deletionUndo?.before == nil ? "deletion.undo_files" : "deletion.undo_both"))
                    }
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
                case .wallpapers: LibraryView(store: store, layoutMode: $libraryLayoutMode)
                case .queue: QueueView(store: store)
                case .automation:
                    if automation.canManageServices {
                        AutomationView(model: automation, library: store, loadOnAppear: loadAutomationOnAppear)
                    } else {
                        ContentUnavailableView {
                            Label(L10n.text("automation.title"), systemImage: "clock.arrow.circlepath")
                        } description: {
                            Text(L10n.text("automation.install_required"))
                        }
                    }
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
                if store.page == .automation {
                    ToolbarItem(placement: .primaryAction) {
                        Button { automation.beginPresetCreation() } label: {
                            Label(L10n.text("automation.preset_new_title"), systemImage: "plus")
                        }
                        .help(L10n.text("automation.preset_new_title"))
                        .disabled(!automation.canManageServices || !automation.loaded || automation.busy || automation.hasPresentedEditor ||
                                  store.quitPending || automation.document.presets.count >= 32)
                    }
                } else {
                    if store.page == .wallpapers {
                        ToolbarItem(id: "library-layout", placement: .primaryAction) {
                            Picker(L10n.text("ui.library.layout"), selection: $libraryLayoutMode) {
                                ForEach(LibraryLayoutMode.allCases, id: \.self) { mode in
                                    Label(mode.title, systemImage: mode.systemImage)
                                        .tag(mode).help(mode.title)
                                }
                            }
                            .pickerStyle(.segmented).labelStyle(.iconOnly)
                            .frame(width: 84)
                            .disabled(store.reorderDrag != nil || store.operationActive || store.isReading)
                            .accessibilityLabel(L10n.text("ui.library.layout"))
                        }
                        ToolbarSpacer(.fixed, placement: .primaryAction)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { store.pickVideos() } label: { Label(L10n.text("ui.common.add_video"), systemImage: "plus") }
                            .accessibilityLabel(L10n.text("ui.common.add_video"))
                            .disabled(!store.canPrepareVideos)
                        if store.page == .wallpapers {
                            Button { store.beginReorder() } label: { Label(L10n.text("ui.library.reorder"), systemImage: "arrow.up.arrow.down") }
                                .disabled(!store.canBeginReorder)
                        }
                        Button { store.refresh() } label: { Label(L10n.text("ui.library.refresh"), systemImage: "arrow.clockwise") }
                            .disabled(store.operationActive || store.isReading || store.maintenancePresented)
                        if store.supportsResourceMaintenance && store.page == .wallpapers {
                            Button { store.openResourceMaintenance() } label: {
                                Label(L10n.text("resources.menu"), systemImage: "arrow.counterclockwise.circle")
                            }
                            .help(L10n.text("resources.menu"))
                            .disabled(!store.canOpenResourceMaintenance || automation.hasPresentedEditor)
                            .accessibilityIdentifier("library-resource-maintenance")
                        }
                    }
                    if store.page == .wallpapers {
                        ToolbarSpacer(.fixed, placement: .primaryAction)
                        ToolbarItem(id: "search", placement: .primaryAction) {
                            TextField(L10n.text("ui.library.search"), text: $store.search)
                                .textFieldStyle(.plain)
                                .padding(.horizontal, 12)
                                .frame(width: 150, height: 28)
                                .disabled(store.isReordering).accessibilityLabel(L10n.text("ui.library.search"))
                        }.sharedBackgroundVisibility(.visible)
                    }
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                    ToolbarItem(id: "settings", placement: .primaryAction) {
                        Button { store.openSystemWallpaper() } label: { Label(L10n.text("ui.library.settings"), systemImage: "gearshape") }
                            .accessibilityLabel(L10n.text("ui.library.settings_accessibility"))
                    }
                }
            }
            .overlay { if dropTarget { RoundedRectangle(cornerRadius: 10).stroke(.tint, lineWidth: 3).padding(8).allowsHitTesting(false) } }
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget) { providers in
                guard store.page != .automation, store.canPrepareVideos else { return false }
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
        .sheet(isPresented: $store.collectionsPresented, onDismiss: { store.collectionItem = nil }) {
            CollectionManager(store: store)
        }
        .sheet(isPresented: $store.editorPresented) { EditorView(store: store) }
        .sheet(item: $store.previewItem) { LibraryPreviewView(item: $0) }
        .sheet(item: $store.renameCandidate) { RenameWallpaperView(store: store, item: $0) }
        .sheet(isPresented: $store.maintenancePresented) {
            if store.maintenanceCatalog { CatalogUpgradeView(store: store) }
            else if store.maintenanceResources { ResourceMaintenanceView(store: store) }
            else { MaintenanceView(store: store) }
        }
        .sheet(item: $store.deleteCandidate, onDismiss: { store.replacementReview = nil }) { item in
            WallpaperDeletionView(item: item, store: store, automation: automation)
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
    var detailLimit: CGFloat = 160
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
                }.frame(maxHeight: detailLimit)
            }.font(.caption)
        }.padding().background(.orange.opacity(0.08))
            .frame(minWidth: 320)
    }
}
