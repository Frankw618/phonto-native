import AppKit
import SwiftUI
import ServiceManagement
import PhontoCore

struct AutomationView: View {
    @Bindable var model: AutomationViewModel
    @Bindable var library: AppStore
    var loadOnAppear = true
    @State private var showsHistory = false

    private var activePreset: AutomationPreset? {
        model.document.presets.first { $0.id == model.document.activePresetID }
    }

    var body: some View {
        let nextDescriptions = model.nextDescriptions()
        let itemsByID = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0) })
        // A single scroll region includes setup, status and presets. Library
        // errors above this page can consume most of the compact split view.
        ScrollView {
            VStack(spacing: 0) {
                header
                Divider()
                if library.libraryRefreshFailure == nil && !library.catalogCompatibility.permitsActivation {
                    HStack {
                        Label(library.catalogCompatibility.userMessage, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                        Spacer()
                        if library.catalogCompatibility.canUpgrade {
                            Button(L10n.text("catalog.repair")) { library.openCatalogUpgrade() }
                                .disabled(!library.canOpenCatalogUpgrade || model.busy || model.hasPresentedEditor)
                        }
                    }.padding(.horizontal, 24).padding(.vertical, 12)
                }
                if let failure = model.failure, model.locationEditor == nil {
                    ErrorBanner(error: failure, isExpanded: $model.detailsExpanded, dismiss: { model.failure = nil })
                }
                if model.document.globalEnabled, let message = model.runtime?.failureMessage {
                    ErrorBanner(error: BackendFailure(code: "automation_error", message: message),
                                isExpanded: $model.runtimeDetailsExpanded)
                }
                if let notice = model.notice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24).padding(.top, 12)
                }
                if model.document.presets.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.text("automation.preset_empty_title"), systemImage: "rectangle.stack")
                    } description: {
                        Text(L10n.text("automation.overview_empty_help"))
                    } actions: {
                        Button(L10n.text("automation.preset_new")) { model.beginPresetCreation() }
                            .disabled(!model.loaded || model.busy || model.hasPresentedEditor)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(model.document.presets) { preset in
                            VStack(alignment: .leading, spacing: 24) {
                                AutomationPresetSection(preset: preset, model: model, library: library,
                                    itemsByID: itemsByID, thumbnailGeneration: library.thumbnailGeneration,
                                    nextDescriptions: nextDescriptions)
                                if preset.id != model.document.presets.last?.id { Divider() }
                            }
                        }
                    }.padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $model.presetEditor) { draft in
            AutomationPresetEditor(draft: draft, items: library.items,
                                   thumbnailGeneration: library.thumbnailGeneration, solarLocation: model.resolvedLocationSnapshot,
                                   failure: model.failure,
                                   busy: model.busy,
                                   turnsOffWhenEmpty: model.document.globalEnabled && model.document.activePresetID == draft.id,
                                   save: { model.savePresetDraft($0) },
                                   cancel: model.dismissPresetEditor,
                                   dirtyChanged: { model.hasUnsavedPresetChanges = $0 })
        }
        .onChange(of: model.runtime?.alignment) { _, state in
            guard state?.phase.isTerminal == true else { return }
            Task { await model.refreshLibraryIfNeeded(library) }
        }
        .onChange(of: model.runtime?.recentResults) { _, _ in
            Task { await model.refreshLibraryIfNeeded(library) }
        }
        .alert(L10n.text("automation.preset_delete_title"), isPresented: Binding(
            get: { model.deletePresetCandidate != nil },
            set: { if !$0 { model.deletePresetCandidate = nil } })) {
            Button(L10n.text("ui.common.cancel"), role: .cancel) { model.deletePresetCandidate = nil }
            Button(L10n.text("ui.common.delete"), role: .destructive) {
                if let preset = model.deletePresetCandidate { model.deletePreset(preset) }
            }
        } message: {
            if let preset = model.deletePresetCandidate {
                Text(L10n.format(preset.id == model.document.activePresetID
                                 ? "automation.preset_delete_active_description" : "automation.preset_delete_description",
                                 model.displayName(for: preset)))
            }
        }
        .task {
            guard loadOnAppear else { return }
            model.refresh()
            model.requestLibraryRefresh()
            await model.refreshLibraryIfNeeded(library)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
                model.refreshStatus()
                await model.refreshLibraryIfNeeded(library)
            }
        }
    }

    private var header: some View {
        AutomationHeaderLayout {
            serviceControls
            locationControls
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
    }

    private var serviceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(L10n.text("automation.title"), isOn: Binding(
                    get: { model.document.globalEnabled }, set: { model.setEnabled($0) }))
                    .toggleStyle(.switch)
                    .disabled(model.busy || model.hasPresentedEditor || library.operationActive || library.maintenancePresented ||
                        (!model.document.globalEnabled && (!model.loaded || !library.mayMutate ||
                            !library.supportsActivation || model.enableBlocker(library: library) != nil)))
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 12) {
                Text(serviceDescription).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { showsHistory = true } label: { Image(systemName: "clock.arrow.circlepath") }
                    .buttonStyle(.borderless).accessibilityLabel(L10n.text("history.title")).help(L10n.text("history.title"))
            }
            .sheet(isPresented: $showsHistory) {
                SwitchingHistory(model: model, library: library)
            }
            if let state = model.runtime?.locationState,
               let warning = AutomationViewModel.locationWarning(document: model.document, state: state) {
                Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if model.document.globalEnabled, let recovery = model.runtime?.resourceRecovery {
                if recovery.phase == .paused {
                    Button(L10n.text("automation.resource_resume")) { model.resumeResourceRecovery() }
                        .disabled(model.busy || model.hasPresentedEditor || library.operationActive ||
                            library.maintenancePresented || library.quitPending || !library.supportsActivation || !library.catalogCompatibility.permitsActivation)
                }
                if let message = recovery.message {
                    DisclosureGroup(L10n.text("ui.common.details")) {
                        Text(message).font(.caption).textSelection(.enabled)
                    }.font(.caption).foregroundStyle(.orange)
                }
            }
            if let description = model.alignmentDescription {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(description).font(.callout)
                        .foregroundStyle(model.currentAlignment?.phase == .failed || model.currentAlignment?.phase == .uncertain
                                         ? Color.orange : Color.secondary)
                    if model.offersAlignmentRetry {
                        Button(L10n.text("automation.alignment_retry")) { model.retryAlignment() }
                            .disabled(model.busy || !library.supportsActivation || !library.catalogCompatibility.permitsActivation || library.maintenancePresented)
                    }
                }
                if let message = model.currentAlignment?.message {
                    DisclosureGroup(L10n.text("ui.common.details")) {
                        Text(message).font(.caption).textSelection(.enabled)
                    }.font(.caption)
                }
            }
            if let alignment = model.currentAlignment,
               alignment.phase == .applied || alignment.phase == .unchanged,
               let message = alignment.message {
                DisclosureGroup(L10n.text("automation.refresh_warning")) {
                    Text(message).font(.caption).textSelection(.enabled)
                }.font(.callout).foregroundStyle(.orange)
            }
            if model.serviceState == .requiresApproval {
                Button(L10n.text("automation.open_login_items")) { SMAppService.openSystemSettingsLoginItems() }
            }
            if !model.document.globalEnabled, [.enabled, .requiresApproval].contains(model.serviceState) {
                Button(L10n.text("automation.stop_retry")) { model.setEnabled(false) }
                    .disabled(model.busy || library.operationActive)
            }
            if model.offersBackgroundRetry {
                Button(L10n.text("automation.start_retry")) { model.retryBackgroundService() }
                    .disabled(model.busy || !library.mayMutate || !library.supportsActivation || !library.catalogCompatibility.permitsActivation ||
                              model.enableBlocker(library: library) != nil)
            }
            if !library.supportsActivation, !library.isReading, library.libraryRefreshFailure == nil, library.catalogCompatibility.permitsActivation {
                Label(L10n.text("automation.unsupported"), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var locationControls: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.loaded {
                AutomationLocationEditor(state: model.locationFormState,
                    failure: model.locationEditor != nil ? model.failure : nil,
                    busy: model.busy || library.operationActive || library.isReading || library.maintenancePresented || library.quitPending,
                    isEditing: model.locationEditor != nil,
                    authorizationBusy: model.locationAuthorizationActive,
                    authorizationDescription: model.locationSetupDescription,
                    liveLocation: model.resolvedLocationSnapshot,
                    liveLocationSource: model.locationSourceDescription,
                    locationState: model.runtime?.locationState,
                    backgroundExpected: AutomationLocationPolicy.needsAutomaticLocation(model.document),
                    beginEditing: model.beginLocationEditing,
                    save: model.saveLocationDraft, cancel: model.dismissLocationEditor,
                    dirtyChanged: { model.hasUnsavedLocationChanges = $0 },
                    setAutomatic: { enabled in
                        if enabled { model.authorizeLocation(library: library) }
                        else { model.disableAutomaticLocation() }
                    }, locate: { model.locate() },
                    retrySetup: { model.authorizeLocation(library: library) },
                    cancelRequest: model.cancelLocationAuthorization)
                    .id(model.locationFormID)
            }
        }
    }

    private var serviceDescription: String {
        if model.document.globalEnabled && !library.catalogCompatibility.permitsActivation { return L10n.text("catalog.automation_blocked") }
        if model.locationAuthorizationActive { return model.locationSetupDescription }
        if model.launchPhase == .recovering { return L10n.text("automation.status_recovering") }
        if model.launchPhase == .starting { return L10n.text("automation.status_starting") }
        if library.isReading && !model.document.globalEnabled { return L10n.text("automation.loading") }
        if model.serviceState == .requiresApproval { return L10n.text("automation.service_approval") }
        if !model.document.globalEnabled {
            return switch model.serviceState {
            case .notRegistered, .notFound:
                if library.catalogCompatibility.permitsActivation, let reason = model.enableBlocker(library: library) { reason }
                else { L10n.text("automation.status_off") }
            case .enabled, .requiresApproval: L10n.text("automation.service_stopping")
            case .unknown: L10n.text("automation.service_unavailable")
            }
        }
        if let recovery = model.runtime?.resourceRecovery {
            return L10n.text(recovery.phase == .paused ? "automation.resource_paused" : "automation.resource_restoring")
        }
        if model.runtime?.failureMessage != nil { return L10n.text("automation.error") }
        if model.agentUnavailable { return L10n.text("automation.service_start_failed") }
        return switch model.serviceState {
        case .enabled:
            if !model.agentRunning { L10n.text("automation.status_starting") }
            else if activePreset == nil { L10n.text("automation.service_no_active_preset") }
            else if activePreset?.rules.isEmpty != false { L10n.text("automation.preset_no_rules") }
            else if model.waitingForLocation { L10n.text("automation.status_location_wait") }
            else { L10n.text("automation.status_on") }
        case .requiresApproval: L10n.text("automation.service_approval")
        case .notRegistered: L10n.text("automation.service_not_registered")
        case .notFound, .unknown: L10n.text("automation.service_unavailable")
        }
    }
}

/// Keep the same form instance when the window changes between columns and
/// rows, so resizing cannot cancel an in-progress location request or draft.
struct AutomationHeaderLayout: Layout {
    private let columnSpacing: CGFloat = 32
    private let rowSpacing: CGFloat = 16
    private let columnMinimumWidth: CGFloat = 800

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? columnMinimumWidth
        guard subviews.count == 2 else { return .zero }
        let sizes = measuredSizes(width: width, subviews: subviews)
        return CGSize(width: width, height: width >= columnMinimumWidth
                      ? max(sizes.0.height, sizes.1.height)
                      : sizes.0.height + rowSpacing + sizes.1.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let sizes = measuredSizes(width: bounds.width, subviews: subviews)
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: sizes.0.width, height: sizes.0.height))
        let secondOrigin = bounds.width >= columnMinimumWidth
            ? CGPoint(x: bounds.minX + sizes.0.width + columnSpacing, y: bounds.minY)
            : CGPoint(x: bounds.minX, y: bounds.minY + sizes.0.height + rowSpacing)
        subviews[1].place(at: secondOrigin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: sizes.1.width, height: sizes.1.height))
    }

    private func measuredSizes(width: CGFloat, subviews: Subviews) -> (CGSize, CGSize) {
        let firstWidth = width >= columnMinimumWidth ? min(280, width * 0.34) : width
        let secondWidth = width >= columnMinimumWidth ? width - firstWidth - columnSpacing : width
        let first = subviews[0].sizeThatFits(ProposedViewSize(width: firstWidth, height: nil))
        let second = subviews[1].sizeThatFits(ProposedViewSize(width: secondWidth, height: nil))
        return (CGSize(width: firstWidth, height: first.height),
                CGSize(width: secondWidth, height: second.height))
    }
}

private struct AutomationPresetSection: View {
    let preset: AutomationPreset
    @Bindable var model: AutomationViewModel
    @Bindable var library: AppStore
    let itemsByID: [String: WallpaperItem]
    let thumbnailGeneration: UUID
    let nextDescriptions: [UUID: String]

    private var isCurrent: Bool { preset.id == model.document.activePresetID }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(model.displayName(for: preset)).font(.title3.weight(.semibold)).lineLimit(2)
                            .help(model.displayName(for: preset))
                            .layoutPriority(1)
                        if !isCurrent || !model.document.globalEnabled {
                            Button(L10n.text(model.document.globalEnabled ? "automation.preset_use" : "automation.preset_use_enable")) {
                                model.setCurrentPreset(preset, in: library)
                            }
                            .fixedSize()
                            .disabled(!model.loaded || model.busy || model.hasPresentedEditor ||
                                      !library.mayMutate || !library.supportsActivation ||
                                      model.enableBlocker(library: library, preset: preset) != nil)
                        }
                    }
                    if isCurrent {
                        AutomationCurrentPresetBadge(isEnabled: model.document.globalEnabled,
                                                     isRunning: model.isRunning && library.catalogCompatibility.permitsActivation)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Button(L10n.text("automation.edit")) { model.beginPresetEditing(preset) }
                    Button(L10n.text("ui.common.delete"), role: .destructive) {
                        model.deletePresetCandidate = preset
                    }
                }.fixedSize().disabled(!model.loaded || model.busy || model.hasPresentedEditor)
            }
            if preset.rules.isEmpty {
                Text(L10n.text("automation.preset_no_rules")).font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 14) {
                    ForEach(preset.rules) { rule in
                        AutomationSavedRuleRow(rule: rule, item: itemsByID[rule.targetID],
                            thumbnailGeneration: thumbnailGeneration,
                            nextDescription: isCurrent ? nextDescriptions[rule.id] : nil)
                    }
                }
            }
        }
    }
}

/// Selection and execution are separate: the selected preset remains selected
/// while paused, while green is reserved for verified running status.
struct AutomationCurrentPresetBadge: View {
    let isEnabled: Bool
    let isRunning: Bool

    var body: some View {
        Label(L10n.text("automation.preset_current"),
              systemImage: !isEnabled ? "pause.circle" : isRunning ? "checkmark.circle.fill" : "clock")
            .font(.caption)
            .foregroundStyle(isRunning ? Color.green : Color.secondary)
            .help(isEnabled ? L10n.text("automation.preset_current_help") :
                  L10n.text("automation.preset_current_paused_help"))
            .accessibilityIdentifier("automation-current-preset-badge")
    }
}

private struct AutomationSavedRuleRow: View {
    let rule: AutomationRule
    let item: WallpaperItem?
    let thumbnailGeneration: UUID
    let nextDescription: String?

    private var valid: Bool { item?.isAvailableAsAutomationTarget == true }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ManagedWallpaperThumbnail(path: item?.thumbnailPath, generation: thumbnailGeneration,
                                      maximumPointSize: 80).frame(width: 80, height: 50)
                .clipShape(.rect(cornerRadius: 5)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(item?.name ?? L10n.text("automation.missing_target"))
                    .font(.body.weight(.medium)).lineLimit(2)
                Text(rule.trigger.summary).font(.callout).foregroundStyle(.secondary)
                if !valid {
                    Label(L10n.text("automation.target_invalid"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    if let usage = item?.usageLabel {
                        Label(usage, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    if let next = nextDescription {
                        Text(next).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension AutomationTrigger {
    var summary: String {
        switch self {
        case .appearance(let mode): L10n.text(mode == .dark ? "automation.enter_dark" : "automation.enter_light")
        case .daily(let hour, let minute): L10n.format("automation.daily_summary", String(format: "%02d:%02d", hour, minute))
        case .solarAltitude(let degrees, let direction):
            SolarTimelineSelection(degrees: degrees, direction: direction).summary
        }
    }
}

