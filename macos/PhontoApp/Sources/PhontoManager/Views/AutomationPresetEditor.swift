import SwiftUI
import PhontoCore

struct AutomationPresetEditor: View {
    @State private var draft: AutomationPresetDraft
    @State private var initialDraft: AutomationPresetDraft
    @State private var detailsExpanded = false
    @State private var discardPresented = false
    @State private var solarDay: SolarTimelineDay?
    @State private var referenceDate = Date()
    @FocusState private var nameFocused: Bool
    let items: [WallpaperItem]
    let thumbnailGeneration: UUID
    let solarLocation: AutomationLocation?
    let failure: BackendFailure?
    let busy: Bool
    let turnsOffWhenEmpty: Bool
    let save: (AutomationPresetDraft) -> Void
    let cancel: () -> Void
    let dirtyChanged: (Bool) -> Void

    init(draft: AutomationPresetDraft, items: [WallpaperItem] = [],
         thumbnailGeneration: UUID = LibraryThumbnailCache.defaultGeneration, solarLocation: AutomationLocation? = nil,
         failure: BackendFailure? = nil,
         busy: Bool = false, turnsOffWhenEmpty: Bool = false,
         save: @escaping (AutomationPresetDraft) -> Void, cancel: @escaping () -> Void,
         dirtyChanged: @escaping (Bool) -> Void = { _ in }) {
        // The sheet owns this one-time snapshot until its preset save succeeds.
        _draft = State(initialValue: draft)
        _initialDraft = State(initialValue: draft)
        self.items = items; self.failure = failure; self.busy = busy; self.turnsOffWhenEmpty = turnsOffWhenEmpty
        self.thumbnailGeneration = thumbnailGeneration
        self.solarLocation = solarLocation
        self.save = save; self.cancel = cancel; self.dirtyChanged = dirtyChanged
    }

    private var isDirty: Bool { draft != initialDraft }
    private var hasSolarRules: Bool { draft.rules.contains { $0.kind == .solar } }

    private var canSave: Bool {
        guard !busy, draft.isValid else { return false }
        return draft.rules.allSatisfy { rule in
            items.contains { $0.id == rule.targetID && $0.isAvailableAsAutomationTarget }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 16)
            Divider()
            if draft.rules.isEmpty, turnsOffWhenEmpty {
                Text(L10n.text("deletion.disables_automation"))
                    .font(.callout).foregroundStyle(.orange)
                    .padding(.horizontal, 24).padding(.top, 12)
            }
            if let failure {
                ErrorBanner(error: failure, isExpanded: $detailsExpanded)
                    .padding(.horizontal, 24).padding(.top, 12)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    LabeledContent(L10n.text("automation.preset_name")) {
                        TextField(L10n.text("automation.preset_name"), text: $draft.name)
                            .labelsHidden().textFieldStyle(.roundedBorder).focused($nameFocused)
                    }.disabled(busy)
                    rulesSection
                }.padding(24)
            }
            Divider()
            HStack(spacing: 12) {
                Spacer()
                Button(L10n.text("ui.common.cancel"), action: requestCancel)
                    .keyboardShortcut(.cancelAction).disabled(busy)
                Button(L10n.text("automation.save")) { save(draft) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }.padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(minWidth: 700, idealWidth: 900, maxWidth: 1200,
               minHeight: 560, idealHeight: 720, maxHeight: 900)
        .interactiveDismissDisabled(isDirty || busy)
        .alert(L10n.text("automation.discard_title"), isPresented: $discardPresented) {
            Button(L10n.text("automation.keep_editing"), role: .cancel) {}
            Button(L10n.text("automation.discard"), role: .destructive, action: cancel)
        } message: { Text(L10n.text("automation.discard_description")) }
        .onAppear { nameFocused = true }
        .onDisappear { dirtyChanged(false) }
        .onChange(of: isDirty) { _, dirty in dirtyChanged(dirty) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in referenceDate = Date() }
        .task(id: SolarDayRequest(location: solarLocation, date: referenceDate, needed: hasSolarRules)) {
            guard hasSolarRules, let location = solarLocation else { solarDay = nil; return }
            solarDay = nil
            let date = referenceDate
            let result = await Task.detached(priority: .userInitiated) {
                // Decode the immutable offline reference before the editor is
                // displayed; the rendering path only samples the shared table.
                _ = SolarSkyReference.shared
                _ = SolarSkyStyle.daylightMeanLuminance
                return SolarTimelineDay(on: date, location: location)
            }.value
            guard !Task.isCancelled else { return }
            solarDay = result
        }
    }

    private var rulesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.text("automation.rules_title")).font(.headline)
                Spacer()
                Button(L10n.text("automation.add"), systemImage: "plus") {
                    draft.rules.append(AutomationRuleDraft())
                }.disabled(busy || draft.rules.count >= 128)
            }
            Text(L10n.text("automation.priority_help")).font(.caption).foregroundStyle(.secondary)
            if draft.rules.isEmpty {
                Text(L10n.text("automation.rule_required")).font(.callout).foregroundStyle(.secondary)
            }
            ForEach($draft.rules) { $rule in
                let index = draft.rules.firstIndex { $0.id == rule.id } ?? 0
                VStack(alignment: .leading, spacing: 16) {
                    AutomationRuleDraftEditor(rule: $rule, items: items,
                        thumbnailGeneration: thumbnailGeneration, solarDay: solarDay, position: index + 1,
                        canMoveUp: index > 0, canMoveDown: index + 1 < draft.rules.count,
                        moveUp: { moveRule(rule.id, by: -1) }, moveDown: { moveRule(rule.id, by: 1) },
                        remove: { draft.rules.removeAll { $0.id == rule.id } })
                        .disabled(busy)
                    if index + 1 < draft.rules.count { Divider() }
                }
            }
        }
    }

    private var title: String {
        switch draft.mode {
        case .create: L10n.text("automation.preset_new_title")
        case .edit: L10n.text("automation.preset_edit_title")
        }
    }

    private func moveRule(_ id: UUID, by distance: Int) {
        guard let from = draft.rules.firstIndex(where: { $0.id == id }) else { return }
        let to = from + distance
        guard draft.rules.indices.contains(to) else { return }
        draft.rules.swapAt(from, to)
    }

    private func requestCancel() {
        if isDirty { discardPresented = true } else { cancel() }
    }
}

private struct SolarDayRequest: Equatable {
    let latitude: Double?
    let longitude: Double?
    let timeZone: String?
    let date: Date
    let needed: Bool
    init(location: AutomationLocation?, date: Date, needed: Bool) {
        latitude = location?.latitude; longitude = location?.longitude
        timeZone = location?.timeZoneIdentifier; self.date = date; self.needed = needed
    }
}
