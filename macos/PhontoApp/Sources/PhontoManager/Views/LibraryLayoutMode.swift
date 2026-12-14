import PhontoCore

enum LibraryLayoutMode: String, CaseIterable {
    case grid
    case list

    static let preferenceKey = "libraryLayoutMode"

    var title: String {
        switch self {
        case .grid: L10n.text("ui.library.layout_grid")
        case .list: L10n.text("ui.library.layout_list")
        }
    }

    var systemImage: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }
}
