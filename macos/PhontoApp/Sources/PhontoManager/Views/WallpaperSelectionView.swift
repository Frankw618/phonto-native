import SwiftUI
import PhontoCore

/// One target-selection interaction for preset editing and linked-wallpaper
/// replacement. Callers supply eligible candidates and own the selected ID.
struct WallpaperSelectionView: View {
    @Binding var selectedID: String
    let items: [WallpaperItem]
    var thumbnailGeneration: UUID = LibraryThumbnailCache.defaultGeneration
    @State private var pickerPresented = false

    var body: some View {
        let item = items.first { $0.id == selectedID }
        HStack(spacing: 12) {
            ManagedWallpaperThumbnail(path: item?.thumbnailPath, generation: thumbnailGeneration,
                                      maximumPointSize: 64).frame(width: 64, height: 40)
                .clipShape(.rect(cornerRadius: 4)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item?.name ?? L10n.text("automation.choose_wallpaper"))
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                if let item, !item.isAvailableAsAutomationTarget {
                    Text(L10n.text("automation.target_invalid")).font(.caption).foregroundStyle(.orange)
                }
            }
            Button(L10n.text("automation.choose_wallpaper")) { pickerPresented = true }
                .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
                    WallpaperPicker(items: items, selectedID: selectedID, thumbnailGeneration: thumbnailGeneration) { id in
                        selectedID = id; pickerPresented = false
                    }
                }
        }
    }
}

private struct WallpaperPicker: View {
    let items: [WallpaperItem]
    let selectedID: String
    let thumbnailGeneration: UUID
    let select: (String) -> Void
    @State private var search = ""

    private var filtered: [WallpaperItem] {
        items.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        let filteredItems = filtered
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("automation.choose_wallpaper")).font(.headline)
            TextField(L10n.text("ui.library.search"), text: $search).textFieldStyle(.roundedBorder)
            if filteredItems.isEmpty {
                ContentUnavailableView {
                    Label(L10n.text(items.isEmpty ? "ui.library.empty" : "ui.library.no_matches"),
                          systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(L10n.text(items.isEmpty ? "automation.import_first" : "ui.library.no_matches_description"))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredItems) { item in
                            Button { select(item.id) } label: {
                                HStack(spacing: 12) {
                                    ManagedWallpaperThumbnail(path: item.thumbnailPath, generation: thumbnailGeneration,
                                                              maximumPointSize: 56).frame(width: 56, height: 36)
                                        .clipShape(.rect(cornerRadius: 4)).accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).lineLimit(2)
                                        if !item.isAvailableAsAutomationTarget {
                                            Text(L10n.text("automation.target_invalid")).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                    if item.id == selectedID {
                                        Image(systemName: "checkmark").accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(!item.isAvailableAsAutomationTarget)
                            .accessibilityLabel(item.name)
                            .accessibilityHint(item.isAvailableAsAutomationTarget ? "" : L10n.text("automation.target_invalid"))
                            .accessibilityAddTraits(item.id == selectedID ? .isSelected : [])
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding(16).frame(width: 440, height: 360)
    }
}
