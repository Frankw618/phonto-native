import SwiftUI
import PhontoCore

struct ProcessingPresetMenu: View {
    let store: AppStore
    let draft: VideoDraft
    @State private var naming = false
    @State private var name = ""
    @State private var remove: LibraryPreferences.Preset?
    @State private var batch = false
    private var valid: Bool { LibraryPreferences.validName(name, otherNames: store.organization.presets.map(\.name)) }
    var body: some View {
        Menu {
            if store.drafts.count > 1 {
                Button(L10n.text("preset.apply_all")) { batch = true }
                Divider()
            }
            ForEach(store.organization.presets) { preset in
                Button(store.organization.presetTitle(preset)) { store.applyProcessing(preset.processing, to: [draft.id]) }
            }
            if !store.organization.presets.isEmpty { Divider() }
            Button(L10n.text("preset.save")) { name = ""; naming = true }
            if !store.organization.presets.isEmpty {
                Menu(L10n.text("preset.remove")) {
                    ForEach(store.organization.presets) { preset in
                        Button(store.organization.presetTitle(preset)) { remove = preset }
                    }
                }
            }
        } label: {
            Label(L10n.text("preset.title"), systemImage: "slider.horizontal.3")
        }.fixedSize()
        .alert(L10n.text("preset.save"), isPresented: $naming) {
            TextField(L10n.text("preset.name"), text: $name)
            Button(L10n.text("ui.common.cancel"), role: .cancel) {}
            Button(L10n.text("organize.apply")) { store.organization.savePreset(name, processing: draft.processing) }
                .disabled(!valid)
        } message: { Text(L10n.text("preset.description")) }
        .alert(L10n.text("preset.remove"), isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
               presenting: remove) { preset in
            Button(L10n.text("ui.common.cancel"), role: .cancel) {}
            Button(L10n.text("ui.common.delete"), role: .destructive) { store.organization.removePreset(preset.id) }
        } message: { preset in Text(store.organization.presetTitle(preset)) }
        .alert(L10n.text("preset.apply_all"), isPresented: $batch) {
            Button(L10n.text("ui.common.cancel"), role: .cancel) {}
            Button(L10n.text("preset.confirm")) { store.applyProcessing(draft.processing, to: Set(store.drafts.map(\.id))) }
        } message: { Text(L10n.text("preset.batch_detail")) }
    }
}
