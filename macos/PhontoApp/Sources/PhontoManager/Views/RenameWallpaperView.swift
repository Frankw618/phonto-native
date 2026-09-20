import SwiftUI
import PhontoCore

struct RenameWallpaperView: View {
    @Bindable var store: AppStore
    let item: WallpaperItem

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("ui.rename.title")).font(.title2).fontWeight(.semibold)
            Text(L10n.text("ui.rename.description"))
                .foregroundStyle(.secondary)
            TextField(L10n.text("ui.editor.display_name"), text: $store.renameText)
                .textFieldStyle(.roundedBorder).accessibilityLabel(L10n.text("ui.rename.name_accessibility"))
            HStack {
                Spacer()
                Button(L10n.text("ui.common.cancel")) { store.renameCandidate = nil }.keyboardShortcut(.cancelAction)
                Button(L10n.text("ui.rename.save")) { store.confirmRename() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(store.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.mayMutate || !item.canRename)
            }
        }.padding(24).frame(width: 430)
    }
}
