import SwiftUI
import PhontoCore

struct LibraryFilterMenu: View {
    @Bindable var store: AppStore
    var body: some View {
        Menu {
            Picker(L10n.text("organize.filter"), selection: $store.libraryFilter) {
                Text(L10n.text("organize.all")).tag(LibraryFilter.all)
                Label(L10n.text("organize.favorites"), systemImage: "star").tag(LibraryFilter.favorites)
                ForEach(store.organization.collections) { collection in
                    Label(collection.name, systemImage: "folder").tag(LibraryFilter.collection(collection.id))
                }
            }.pickerStyle(.inline)
            Divider()
            Button(L10n.text("organize.manage")) { store.openCollections() }.disabled(!store.mayMutate)
            Button(L10n.text("maintenance.menu")) { store.openMaintenance(uninstall: false) }
                .disabled(!store.canOpenMaintenance)
        } label: {
            Label(store.collectionName, systemImage: store.libraryFilter == .favorites ? "star.fill" : "folder")
                .lineLimit(1)
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 202)
        .accessibilityLabel(L10n.text("organize.filter"))
    }
}

struct CollectionManager: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = LibraryPreferences()
    @State private var name = ""
    @State private var editingID: UUID?
    @State private var deleting: LibraryPreferences.Collection?
    private var valid: Bool {
        LibraryPreferences.validName(name, otherNames: draft.collections.filter { $0.id != editingID }.map(\.name))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("organize.title")).font(.title2.bold())
            if let item = store.collectionItem {
                Text(item.name).lineLimit(2).font(.headline)
                Toggle(L10n.text("organize.favorites"), isOn: Binding(
                    get: { draft.favorites.contains(item.id) },
                    set: { if $0 != draft.favorites.contains(item.id) { draft.favorite(item.id) } }))
            }
            HStack {
                TextField(L10n.text(editingID == nil ? "organize.new" : "organize.rename"), text: $name)
                    .textFieldStyle(.roundedBorder)
                if editingID != nil {
                    Button(L10n.text("ui.common.cancel")) { name = ""; editingID = nil }
                }
                Button(L10n.text(editingID == nil ? "organize.create" : "organize.save_name")) {
                    if draft.saveCollection(name, id: editingID, including: store.collectionItem?.id) {
                        name = ""; editingID = nil
                    }
                }.disabled(!valid)
            }
            if !name.isEmpty && !valid { Text(L10n.text("organize.invalid")).font(.caption).foregroundStyle(.orange) }
            List {
                ForEach(draft.collections) { group in
                    HStack(spacing: 12) {
                        if let item = store.collectionItem {
                            Toggle(group.name, isOn: Binding(get: { group.members.contains(item.id) },
                                set: { selected in
                                    if selected != group.members.contains(item.id) { draft.toggle(item.id, in: group.id) }
                                })).lineLimit(1)
                        } else { Label(group.name, systemImage: "folder").lineLimit(1) }
                        Spacer()
                        Text(verbatim: "\(store.items.lazy.filter { group.members.contains($0.id) }.count)").foregroundStyle(.secondary)
                        Button { editingID = group.id; name = group.name } label: { Image(systemName: "pencil") }
                            .accessibilityLabel(L10n.text("organize.rename"))
                        Button(role: .destructive) { deleting = group } label: { Image(systemName: "trash") }
                            .accessibilityLabel(L10n.text("organize.remove"))
                    }.padding(.vertical, 5).buttonStyle(.borderless)
                }
            }
            .overlay {
                if draft.collections.isEmpty {
                    ContentUnavailableView(L10n.text("organize.new"), systemImage: "folder.badge.plus",
                                           description: Text(L10n.text("organize.intro")))
                }
            }
            .alert(L10n.text("organize.remove"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                   presenting: deleting) { value in
                Button(L10n.text("ui.common.cancel"), role: .cancel) {}
                Button(L10n.text("ui.common.delete"), role: .destructive) {
                    draft.removeCollection(value.id)
                    if editingID == value.id { name = ""; editingID = nil }
                }
            } message: { value in Text(L10n.format("organize.remove_detail", value.name)) }
            HStack {
                Spacer()
                Button(L10n.text("ui.common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("organize.apply")) {
                    store.organization = draft
                    if case .collection(let id) = store.libraryFilter, !draft.collections.contains(where: { $0.id == id }) {
                        store.libraryFilter = .all
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(editingID != nil || !name.isEmpty)
            }
        }.padding(20).frame(width: 490, height: 430)
        .onAppear { draft = store.organization }
    }
}
