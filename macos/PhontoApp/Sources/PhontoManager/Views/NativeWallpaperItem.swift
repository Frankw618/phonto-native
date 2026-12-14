import AppKit
import PhontoCore

enum NativeWallpaperAction: Int {
    case preview, rename, delete, storage, confirmOwnership, settings, resources, favorite, collections, reprocess
}

/// Reusable native collection content. No hosting view or SwiftUI state is
/// created per wallpaper; the collection owns identity, selection and dragging.
@MainActor final class NativeWallpaperItem: NSCollectionViewItem {
    static let gridHeight: CGFloat = 344
    static let listHeight: CGFloat = 80

    override func loadView() { view = NativeWallpaperItemView() }

    override var isSelected: Bool {
        didSet {
            if isViewLoaded { (view as? NativeWallpaperItemView)?.setCollectionSelected(isSelected) }
        }
    }

    var wallpaperID: String? { isViewLoaded ? (view as? NativeWallpaperItemView)?.wallpaperID : nil }

    #if DEBUG
    /// Lets mounted-view regressions await the existing request, without a timer or shared cache counters.
    var thumbnailLoadingTask: Task<Void, Never>? {
        isViewLoaded ? (view as? NativeWallpaperItemView)?.thumbnailLoadingTask : nil
    }
    #endif

    func configure(item: WallpaperItem, mode: LibraryLayoutMode, canMutate: Bool,
                   thumbnailGeneration: UUID, canMaintainResources: Bool = false,
                   catalogCompatibility: CatalogCompatibility = .unknown,
                   favorite: Bool = false, onAction: @escaping (NativeWallpaperAction, String, NSView) -> Void) {
        guard let content = view as? NativeWallpaperItemView else { return }
        content.configure(item: item, mode: mode, canMutate: canMutate,
            thumbnailGeneration: thumbnailGeneration, canMaintainResources: canMaintainResources,
            catalogCompatibility: catalogCompatibility, favorite: favorite, onAction: onAction)
        content.setCollectionSelected(isSelected)
    }

    func cancelThumbnail() {
        if isViewLoaded { (view as? NativeWallpaperItemView)?.cancelThumbnail() }
    }

    /// A retained item may reappear without passing through the reuse queue.
    func resumeThumbnail() {
        if isViewLoaded { (view as? NativeWallpaperItemView)?.resumeThumbnail() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if isViewLoaded { (view as? NativeWallpaperItemView)?.reset() }
    }
}

@MainActor private final class PassiveWallpaperLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor private final class PassiveWallpaperSymbolView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// An NSImageView that fills its stable frame without intercepting collection
/// gestures. The image is already decoded by LibraryThumbnailCache.
@MainActor private final class PassiveWallpaperImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let destination = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                 width: size.width, height: size.height)
        image.draw(in: destination, from: NSRect(origin: .zero, size: image.size),
            operation: .sourceOver, fraction: 1, respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high])
    }
}

@MainActor private final class NativeWallpaperItemView: NSView {
    private struct MenuCommand {
        let configurationID: UUID
        let action: NativeWallpaperAction
    }

    private let thumbnail = PassiveWallpaperImageView()
    private let placeholder = PassiveWallpaperSymbolView()
    private let title = PassiveWallpaperLabel(labelWithString: "")
    private let processing = PassiveWallpaperLabel(labelWithString: "")
    private let size = PassiveWallpaperLabel(labelWithString: "")
    private let status = PassiveWallpaperLabel(labelWithString: "")
    private let statusIcon = PassiveWallpaperSymbolView()
    private let favoriteBadge = PassiveWallpaperSymbolView()
    private var isFavorite = false
    private let preview = NSButton(title: "", target: nil, action: nil)
    private let storage = NSButton(title: "", target: nil, action: nil)
    private let more = NSButton(title: "", target: nil, action: nil)
    private var item: WallpaperItem?
    private var mode: LibraryLayoutMode = .grid
    private var canMutate = false
    private var canMaintainResources = false
    private var catalogCompatibility = CatalogCompatibility.unknown
    private var generation = LibraryThumbnailCache.defaultGeneration
    private var configurationID = UUID()
    private var onAction: ((NativeWallpaperAction, String, NSView) -> Void)?
    private var selectedInCollection = false
    private var thumbnailTask: Task<Void, Never>?
    private var displayedThumbnail: CGImage?
    private var thumbnailRequest = UUID()
    private var requestedKey: LibraryThumbnailCache.Key?
    private var loadedKey: LibraryThumbnailCache.Key?
    private var thumbnailsEnabled = false

    override var isFlipped: Bool { true }
    var wallpaperID: String? { item?.id }

    #if DEBUG
    var thumbnailLoadingTask: Task<Void, Never>? { thumbnailTask }
    #endif

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        for field in [title, processing, size, status] {
            field.isSelectable = false
            field.isEditable = false
            field.lineBreakMode = .byTruncatingTail
            field.cell?.truncatesLastVisibleLine = true
            field.cell?.wraps = true
            field.maximumNumberOfLines = 2
        }
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        processing.font = .systemFont(ofSize: 11)
        size.font = .systemFont(ofSize: 11)
        status.font = .systemFont(ofSize: 11)
        processing.textColor = .secondaryLabelColor
        size.textColor = .secondaryLabelColor
        thumbnail.isEditable = false
        thumbnail.imageFrameStyle = .none
        thumbnail.wantsLayer = true
        thumbnail.layer?.masksToBounds = true
        placeholder.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        placeholder.contentTintColor = .secondaryLabelColor
        placeholder.setAccessibilityElement(false)
        statusIcon.setAccessibilityElement(false)
        favoriteBadge.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)
        favoriteBadge.contentTintColor = .systemYellow
        favoriteBadge.wantsLayer = true
        favoriteBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        favoriteBadge.layer?.cornerRadius = 10
        favoriteBadge.setAccessibilityElement(false)
        favoriteBadge.isHidden = true
        preview.title = L10n.text("ui.common.preview")
        preview.bezelStyle = .rounded
        preview.controlSize = .small
        preview.font = .systemFont(ofSize: 12)
        preview.target = self
        preview.action = #selector(previewPressed)
        storage.title = L10n.text("ui.storage.location")
        storage.isBordered = false
        storage.bezelStyle = .inline
        storage.font = .systemFont(ofSize: 11)
        storage.target = self
        storage.action = #selector(storagePressed)
        more.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
        more.imagePosition = .imageOnly
        more.bezelStyle = .rounded
        more.controlSize = .small
        more.target = self
        more.action = #selector(showActions)
        more.toolTip = L10n.text("ui.library.more_actions")
        let children: [(NSView, String)] = [
            (thumbnail, "wallpaper-thumbnail"), (favoriteBadge, "wallpaper-favorite"), (placeholder, "wallpaper-thumbnail-placeholder"),
            (title, "wallpaper-title"), (processing, "wallpaper-processing"), (size, "wallpaper-size"),
            (status, "wallpaper-status"), (statusIcon, "wallpaper-status-icon"),
            (preview, "wallpaper-preview"), (storage, "wallpaper-storage"), (more, "wallpaper-actions")
        ]
        for (child, identifier) in children {
            child.identifier = NSUserInterfaceItemIdentifier(identifier)
            addSubview(child)
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) { return nil }

    func configure(item: WallpaperItem, mode: LibraryLayoutMode, canMutate: Bool,
                   thumbnailGeneration: UUID, canMaintainResources: Bool, catalogCompatibility: CatalogCompatibility,
                   favorite: Bool = false, onAction: @escaping (NativeWallpaperAction, String, NSView) -> Void) {
        let presentationChanged = favorite != isFavorite || self.item != item || self.mode != mode || self.canMutate != canMutate ||
            self.canMaintainResources != canMaintainResources || self.catalogCompatibility != catalogCompatibility
        let identityChanged = self.item?.id != item.id || self.item?.thumbnailPath != item.thumbnailPath
        if identityChanged { cancelThumbnail() }
        self.item = item
        isFavorite = favorite; favoriteBadge.isHidden = !favorite
        self.mode = mode
        self.canMutate = canMutate
        self.canMaintainResources = canMaintainResources
        self.catalogCompatibility = catalogCompatibility
        generation = thumbnailGeneration
        self.onAction = onAction
        thumbnailsEnabled = true
        guard presentationChanged else {
            requestThumbnailIfNeeded()
            return
        }
        configurationID = UUID()
        title.stringValue = item.name
        title.toolTip = item.name
        title.setAccessibilityLabel(item.name)
        title.maximumNumberOfLines = mode == .grid ? 2 : 1
        let processingText = item.processing?.summary ?? ""
        let sizeText = item.formattedManagedSize ?? L10n.text("ui.common.size_unknown")
        processing.stringValue = mode == .grid ? processingText :
            [processingText, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        processing.toolTip = processing.stringValue
        processing.maximumNumberOfLines = mode == .grid ? 2 : 1
        processing.setAccessibilityLabel(processingText.isEmpty ? sizeText :
            L10n.format("ui.library.processing_accessibility", processing.stringValue))
        size.stringValue = sizeText
        size.setAccessibilityLabel(L10n.format("ui.storage.managed_size", sizeText))
        size.isHidden = mode == .list
        storage.isHidden = mode == .list
        storage.isEnabled = true
        storage.setAccessibilityLabel(L10n.format("ui.storage.location_accessibility", item.name))
        preview.isEnabled = isEnabled(.preview)
        preview.setAccessibilityLabel(L10n.format("ui.library.preview_wallpaper_accessibility", item.name))
        more.isEnabled = true
        more.setAccessibilityLabel(L10n.format("ui.library.actions_accessibility", item.name))
        setAccessibilityLabel(item.name)
        updateStatus(item)
        menu = makeMenu()
        needsLayout = true
        updateAppearance()
        requestThumbnailIfNeeded()
    }

    func setCollectionSelected(_ selected: Bool) {
        guard selectedInCollection != selected else { return }
        selectedInCollection = selected
        updateAppearance()
    }

    override func layout() {
        super.layout()
        let oldThumbnailSize = thumbnail.bounds.size
        let innerWidth = max(0, bounds.width - 24)
        if mode == .grid {
            thumbnail.frame = NSRect(x: 12, y: 12, width: innerWidth, height: 150)
            title.frame = NSRect(x: 12, y: 170, width: innerWidth, height: 34)
            processing.frame = NSRect(x: 12, y: 208, width: innerWidth, height: 28)
            let storageWidth = min(innerWidth, ceil(storage.attributedTitle.size().width) + 6)
            size.frame = NSRect(x: 12, y: 240, width: max(0, innerWidth - storageWidth - 8), height: 16)
            storage.frame = NSRect(x: bounds.width - 12 - storageWidth, y: 238, width: storageWidth, height: 20)
            statusIcon.frame = NSRect(x: 12, y: 261, width: 13, height: 13)
            status.frame = NSRect(x: 30, y: 260, width: max(0, innerWidth - 18), height: 30)
            preview.frame = NSRect(x: 12, y: 306, width: 80, height: 26)
            more.frame = NSRect(x: bounds.width - 42, y: 306, width: 30, height: 26)
        } else {
            thumbnail.frame = NSRect(x: 12, y: 13, width: 96, height: 54)
            let trailing: CGFloat = 12 + 30 + 8 + 80
            let textWidth = max(0, bounds.width - 120 - trailing - 12)
            title.frame = NSRect(x: 120, y: 10, width: textWidth, height: 18)
            processing.frame = NSRect(x: 120, y: 31, width: textWidth, height: 15)
            statusIcon.frame = NSRect(x: 120, y: 51, width: 12, height: 12)
            status.frame = NSRect(x: 137, y: 49, width: max(0, textWidth - 17), height: 17)
            preview.frame = NSRect(x: bounds.width - trailing, y: 27, width: 80, height: 26)
            more.frame = NSRect(x: bounds.width - 42, y: 27, width: 30, height: 26)
            size.frame = .zero
            storage.frame = .zero
        }
        favoriteBadge.frame = NSRect(x: thumbnail.frame.maxX - 26, y: thumbnail.frame.minY + 6, width: 20, height: 20)
        placeholder.frame = NSRect(x: thumbnail.frame.midX - 14, y: thumbnail.frame.midY - 14, width: 28, height: 28)
        if oldThumbnailSize != thumbnail.bounds.size { requestThumbnailIfNeeded() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelThumbnail() }
        else { resumeThumbnail() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestThumbnailIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func cancelThumbnail() {
        thumbnailsEnabled = false
        thumbnailTask?.cancel()
        thumbnailTask = nil
        thumbnailRequest = UUID()
        requestedKey = nil
        loadedKey = nil
        displayedThumbnail = nil
        thumbnail.image = nil
        placeholder.isHidden = false
    }

    func resumeThumbnail() {
        guard item != nil else { return }
        thumbnailsEnabled = true
        requestThumbnailIfNeeded()
    }

    func reset() {
        cancelThumbnail()
        item = nil
        onAction = nil
        configurationID = UUID()
        menu = nil
        for field in [title, processing, size, status] {
            field.stringValue = ""; field.toolTip = nil
            field.setAccessibilityLabel(nil); field.setAccessibilityHelp(nil)
        }
        for button in [preview, storage, more] {
            button.isEnabled = false; button.setAccessibilityLabel(nil)
        }
        statusIcon.image = nil
        isFavorite = false; favoriteBadge.isHidden = true
        setAccessibilityLabel(nil)
        setCollectionSelected(false)
    }

    private func requestThumbnailIfNeeded() {
        guard thumbnailsEnabled, let item, let path = item.thumbnailPath,
              let scale = window?.backingScaleFactor, scale.isFinite, scale > 0,
              thumbnail.bounds.width > 0,
              let key = LibraryThumbnailCache.Key(path: path, generation: generation,
                  maximumPixelSize: max(1, Int(ceil(max(thumbnail.bounds.width, thumbnail.bounds.height) * scale)))) else { return }
        guard key != loadedKey && key != requestedKey else { return }
        thumbnailTask?.cancel()
        let request = UUID(), id = item.id
        thumbnailRequest = request
        requestedKey = key
        // A generation change only requests a resource-identity check. Keep the
        // displayed image while that check runs instead of flashing a placeholder.
        if loadedKey?.path != key.path {
            displayedThumbnail = nil
            thumbnail.image = nil
            placeholder.isHidden = false
        }
        thumbnailTask = Task { [weak self] in
            let image = await LibraryThumbnailCache.shared.image(for: key)
            guard !Task.isCancelled, let self, self.thumbnailRequest == request,
                  self.item?.id == id, self.requestedKey == key, self.thumbnailsEnabled else { return }
            self.thumbnailTask = nil
            self.loadedKey = key
            self.requestedKey = nil
            if self.displayedThumbnail !== image {
                self.displayedThumbnail = image
                self.thumbnail.image = image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }
            self.placeholder.isHidden = image != nil
        }
    }

    private func updateStatus(_ item: WallpaperItem) {
        var pieces: [String] = []
        var help: [String] = []
        var icon = "photo"
        var color = NSColor.secondaryLabelColor
        if !catalogCompatibility.permitsActivation {
            pieces.append(L10n.text(catalogCompatibility.state == .upgradeRequired ? "catalog.card_upgrade" : "catalog.card_unverified"))
            help.append(catalogCompatibility.userMessage)
            icon = "exclamationmark.triangle"; color = .systemOrange
        }
        if item.ownershipChanged {
            pieces.append(L10n.text("ui.library.ownership_changed"))
            help.append(L10n.text("ui.library.ownership_help"))
            icon = "person.crop.circle.badge.questionmark"; color = .systemOrange
        } else if !item.isReadyForActivation {
            if item.resourceState == "missing" {
                pieces.append(L10n.text(item.canRepair ? "resources.card_repairable" : "resources.card_missing"))
            } else {
                pieces.append(L10n.text("ui.library.resource_problem"))
            }
            icon = "exclamationmark.triangle"; color = .systemOrange
        }
        if let usage = item.usageLabel {
            pieces.append(usage); help.append(item.usageGuidance)
            if pieces.count == 1 { icon = "checkmark.circle.fill" }
        } else if item.selection == "unknown" {
            pieces.append(L10n.text("ui.library.selection_unknown")); help.append(item.usageGuidance)
            if pieces.count == 1 { icon = "questionmark.circle" }
        } else if pieces.isEmpty { pieces.append(L10n.text("ui.library.available")) }
        status.stringValue = pieces.joined(separator: " · ")
        status.maximumNumberOfLines = mode == .grid ? 2 : 1
        status.textColor = color
        status.toolTip = ([status.stringValue] + help).joined(separator: "\n")
        status.setAccessibilityLabel(status.stringValue)
        status.setAccessibilityHelp(help.joined(separator: "\n"))
        statusIcon.image = NSImage(systemSymbolName: icon, accessibilityDescription: status.stringValue)
        statusIcon.contentTintColor = color
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = mode == .grid ? 14 : 8
            layer?.backgroundColor = (mode == .grid ? NSColor.controlBackgroundColor : NSColor.clear).cgColor
            layer?.borderColor = (selectedInCollection ? NSColor.controlAccentColor :
                (mode == .grid ? NSColor.separatorColor : NSColor.clear)).cgColor
            layer?.borderWidth = selectedInCollection ? 2 : 1
            thumbnail.layer?.cornerRadius = mode == .grid ? 10 : 6
            thumbnail.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            storage.attributedTitle = NSAttributedString(string: L10n.text("ui.storage.location"), attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor
            ])
        }
    }

    private func isEnabled(_ action: NativeWallpaperAction) -> Bool {
        guard let item else { return false }
        switch action {
        case .preview: return item.hasPlayableMedia
        case .favorite, .collections, .reprocess: return canMutate
        case .rename: return canMutate && item.canRename
        case .delete: return canMutate && item.canDelete && item.selection == "not_selected" && !item.ownershipChanged
        case .storage, .settings: return true
        case .confirmOwnership: return canMutate && item.ownershipChanged
        case .resources: return canMaintainResources && item.protectionState != nil
        }
    }

    private func makeMenu() -> NSMenu {
        let result = NSMenu()
        result.autoenablesItems = false
        let name = item?.name ?? ""
        func append(_ action: NativeWallpaperAction, _ title: String, accessibilityLabel: String? = nil) {
            let entry = NSMenuItem(title: title, action: #selector(menuAction), keyEquivalent: "")
            entry.target = self
            entry.tag = action.rawValue
            entry.representedObject = MenuCommand(configurationID: configurationID, action: action)
            entry.isEnabled = isEnabled(action)
            if let accessibilityLabel { entry.setAccessibilityLabel(accessibilityLabel) }
            if action == .delete, let item {
                entry.toolTip = item.ownershipChanged ? L10n.text("ui.library.ownership_help") :
                    (!item.canDelete || item.selection != "not_selected" ? item.usageGuidance : L10n.text("ui.library.delete_help"))
            }
            result.addItem(entry)
        }
        append(.preview, L10n.text("ui.common.preview"),
            accessibilityLabel: L10n.format("ui.library.preview_wallpaper_accessibility", name))
        append(.favorite, L10n.text(isFavorite ? "organize.unfavorite" : "organize.favorite"))
        append(.collections, L10n.text("organize.edit"))
        append(.reprocess, L10n.text("reprocess.title"))
        append(.rename, L10n.text("ui.library.rename_menu"))
        append(.storage, L10n.text("ui.storage.location"),
            accessibilityLabel: L10n.format("ui.storage.location_accessibility", name))
        if item?.protectionState != nil {
            append(.resources, L10n.text("resources.menu"))
        }
        if item?.ownershipChanged == true {
            append(.confirmOwnership, L10n.text("ui.library.confirm_ownership"),
                accessibilityLabel: L10n.format("ui.library.adopt_accessibility", name))
        } else if let item, !item.canDelete || item.selection != "not_selected" {
            append(.settings, L10n.text("ui.library.go_to_settings"))
        }
        result.addItem(.separator())
        append(.delete, L10n.text("ui.common.delete"),
            accessibilityLabel: L10n.format("ui.library.delete_accessibility", name))
        return result
    }

    private func dispatch(_ action: NativeWallpaperAction, anchor: NSView) {
        guard let item, isEnabled(action) else { return }
        onAction?(action, item.id, anchor)
    }

    @objc private func previewPressed(_ sender: NSButton) { dispatch(.preview, anchor: sender) }
    @objc private func storagePressed(_ sender: NSButton) { dispatch(.storage, anchor: sender) }
    @objc private func showActions(_ sender: NSButton) {
        menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 3), in: sender)
    }
    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? MenuCommand,
              command.configurationID == configurationID else { return }
        dispatch(command.action, anchor: more)
    }
}
