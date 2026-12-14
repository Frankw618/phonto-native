import AppKit
import Foundation
import Testing
import PhontoCore
@testable import PhontoManager

private func nativeWallpaperFixture(id: String = "native-item", name: String = "Synthetic wallpaper",
    thumbnail: URL? = nil, selection: String = "not_selected", ready: Bool = true,
    canDelete: Bool = true, canRename: Bool = true, ownershipChanged: Bool = false,
    processing: Bool = false) throws -> WallpaperItem {
    var values: [String: Any] = [
        "id": id, "name": name, "resource_state": ready ? "ready" : "missing",
        "selection": selection, "can_delete": canDelete, "can_rename": canRename,
        "ownership_changed": ownershipChanged,
        "video_path": "/synthetic-native-item/managed.mov",
        "thumbnail_path": thumbnail?.path as Any? ?? NSNull(),
        "storage": ["video_bytes": 240_000_000, "thumbnail_bytes": 120_000, "reclaimable_bytes": 0]
    ]
    if processing {
        values["processing"] = ["version": 1, "source_duration_seconds": 180.0,
            "edit": ["start_us": 1_250_000, "end_us": 137_250_000, "speed_num": 1,
                "speed_den": 2, "tidy": true, "interpolate_fps": 240]]
    }
    return try JSONDecoder().decode(WallpaperItem.self, from: JSONSerialization.data(withJSONObject: values))
}

@MainActor private func nativeWallpaperControl<T: NSView>(_ item: NativeWallpaperItem,
    _ identifier: String, as type: T.Type) throws -> T {
    try #require(item.view.subviews.first { $0.identifier?.rawValue == identifier } as? T)
}

@MainActor private func nativeWallpaperMenuItem(_ item: NativeWallpaperItem,
    action: NativeWallpaperAction) throws -> NSMenuItem {
    try #require(item.view.menu?.items.first { !$0.isSeparatorItem && $0.tag == action.rawValue })
}

@MainActor private func nativeWallpaperWindow(_ item: NativeWallpaperItem, size: CGSize) -> NSWindow {
    item.view.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: item.view.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = item.view
    // Installing a content view can update the window's fitting dimensions.
    // Apply the intended fixture size after attachment, as a real host does.
    window.setContentSize(size)
    item.view.layoutSubtreeIfNeeded()
    return window
}

@MainActor private func nativeWallpaperPNG(width: Int, height: Int) throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let bytes = try #require(bitmap.bitmapData)
    for index in stride(from: 0, to: bitmap.bytesPerRow * height, by: 4) {
        bytes[index] = 100; bytes[index + 1] = 150; bytes[index + 2] = 200; bytes[index + 3] = 255
    }
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

@MainActor private func nativeWallpaperWaitForImage(_ item: NativeWallpaperItem,
    matching predicate: (NSImage) -> Bool = { _ in true }) async throws -> NSImage {
    let imageView = try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while imageView.image.map(predicate) != true, ContinuousClock.now < deadline {
        item.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
    }
    let image = try #require(imageView.image)
    try #require(predicate(image), "The thumbnail did not reach the requested state before the deadline")
    return image
}

@Suite(.serialized) @MainActor struct NativeWallpaperItemTests {
    @Test func catalogCompatibilityOverridesSelectedStatusAndRefreshesUnchangedItems() throws {
        LayoutTestSupport.prepareApplication()
        let item = NativeWallpaperItem(), generation = UUID()
        let selected = try nativeWallpaperFixture(selection: "selected")
        let incompatible = try JSONDecoder().decode(CatalogCompatibility.self, from: Data(#"{"state":"upgrade_required","local_version":1,"system_version":2,"can_upgrade":true}"#.utf8))
        item.configure(item: selected, mode: .grid, canMutate: true, thumbnailGeneration: generation,
            catalogCompatibility: incompatible) { _, _, _ in }
        let status = try nativeWallpaperControl(item, "wallpaper-status", as: NSTextField.self)
        #expect(status.stringValue.contains(L10n.text("catalog.card_upgrade")))
        #expect(status.stringValue.contains(L10n.text("usage.selected")))
        #expect(status.textColor == .systemOrange)
        item.configure(item: selected, mode: .grid, canMutate: true, thumbnailGeneration: generation,
            catalogCompatibility: compatibleCatalogFixture()) { _, _, _ in }
        #expect(status.stringValue == L10n.text("usage.selected"))
        #expect(status.textColor != .systemGreen && status.textColor != .systemOrange)
        item.configure(item: selected, mode: .grid, canMutate: true, thumbnailGeneration: generation,
            catalogCompatibility: .unknown) { _, _, _ in }
        #expect(status.stringValue.contains(L10n.text("catalog.card_unverified")))
        #expect(status.textColor == .systemOrange)
    }

    @Test func unchangedResourceRefreshKeepsDisplayedNativeImage() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-native-refresh-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("unchanged.png")
        try nativeWallpaperPNG(width: 600, height: 300).write(to: file)
        let model = try nativeWallpaperFixture(thumbnail: file)
        let item = NativeWallpaperItem()
        item.configure(item: model, mode: .grid, canMutate: true, thumbnailGeneration: UUID()) { _, _, _ in }
        let window = nativeWallpaperWindow(item, size: CGSize(width: 300, height: NativeWallpaperItem.gridHeight))
        defer { window.contentView = nil; window.close() }
        let original = try await nativeWallpaperWaitForImage(item)
        let view = try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self)
        item.configure(item: model, mode: .grid, canMutate: true, thumbnailGeneration: UUID()) { _, _, _ in }
        let refresh = try #require(item.thumbnailLoadingTask)
        #expect(view.image === original, "A metadata-only refresh must not flash an empty thumbnail")
        await refresh.value
        #expect(item.thumbnailLoadingTask == nil)
        #expect(view.image === original, "An unchanged decoded resource must keep its NSImage wrapper")
    }

    @Test func nativeLayoutsKeepFixedFramesAndPassiveDragSurfaces() throws {
        LayoutTestSupport.prepareApplication()
        let item = NativeWallpaperItem(), generation = UUID()
        let long = try nativeWallpaperFixture(name: String(repeating: "Long title 较长壁纸标题 ", count: 8),
            selection: "unknown", ownershipChanged: true, processing: true)
        let sizes: [(LibraryLayoutMode, CGFloat, CGFloat)] = [
            (.grid, 225, NativeWallpaperItem.gridHeight), (.grid, 330, NativeWallpaperItem.gridHeight),
            (.list, 450, NativeWallpaperItem.listHeight), (.list, 1_000, NativeWallpaperItem.listHeight)
        ]
        for (mode, width, height) in sizes {
            item.configure(item: long, mode: mode, canMutate: true, thumbnailGeneration: generation) { _, _, _ in }
            let window = nativeWallpaperWindow(item, size: CGSize(width: width, height: height))
            defer { window.contentView = nil; window.close() }
            item.view.layoutSubtreeIfNeeded()
            let actualHeight = item.view.bounds.height
            #expect(abs(actualHeight - height) < 0.001,
                "Native item height must remain fixed within subpixel precision")
            #expect(!String(describing: type(of: item.view)).contains("Hosting"))
            for child in item.view.subviews where !child.isHidden {
                #expect(child.frame.minX >= 0 && child.frame.maxX <= width)
                #expect(child.frame.minY >= 0 && child.frame.maxY <= height)
            }
            let title = try nativeWallpaperControl(item, "wallpaper-title", as: NSTextField.self)
            let status = try nativeWallpaperControl(item, "wallpaper-status", as: NSTextField.self)
            #expect(title.maximumNumberOfLines == (mode == .grid ? 2 : 1))
            #expect(status.toolTip?.contains(L10n.text("ui.library.ownership_changed")) == true)
            let oldTitleFrame = title.frame
            item.configure(item: try nativeWallpaperFixture(), mode: mode, canMutate: true,
                thumbnailGeneration: generation) { _, _, _ in }
            item.view.layoutSubtreeIfNeeded()
            #expect(title.frame == oldTitleFrame)
            let thumbnail = try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self)
            let placeholder = try nativeWallpaperControl(item, "wallpaper-thumbnail-placeholder", as: NSImageView.self)
            #expect(thumbnail.hitTest(.zero) == nil && placeholder.hitTest(.zero) == nil)
            #expect(!thumbnail.isEditable)
            #expect(thumbnail.frame.height == (mode == .grid ? 150 : 54))
        }
    }

    @Test func nativeActionsPreserveMutationOwnershipAndSelectionGates() throws {
        LayoutTestSupport.prepareApplication()
        let item = NativeWallpaperItem(), generation = UUID()
        var received: [(NativeWallpaperAction, String)] = []
        let selected = try nativeWallpaperFixture(id: "selected", selection: "selected", canDelete: false)
        item.configure(item: selected, mode: .grid, canMutate: true, thumbnailGeneration: generation) { action, id, _ in
            received.append((action, id))
        }
        #expect(try nativeWallpaperMenuItem(item, action: .preview).isEnabled)
        #expect(try nativeWallpaperMenuItem(item, action: .rename).isEnabled)
        let delete = try nativeWallpaperMenuItem(item, action: .delete)
        #expect(!delete.isEnabled)
        if let action = delete.action { NSApp.sendAction(action, to: delete.target, from: delete) }
        #expect(received.isEmpty)
        let settings = try nativeWallpaperMenuItem(item, action: .settings)
        if let action = settings.action { NSApp.sendAction(action, to: settings.target, from: settings) }
        #expect(received.count == 1 && received[0].0 == .settings && received[0].1 == "selected")

        let changed = try nativeWallpaperFixture(id: "ownership", ready: false, ownershipChanged: true)
        item.configure(item: changed, mode: .list, canMutate: false, thumbnailGeneration: generation) { action, id, _ in
            received.append((action, id))
        }
        #expect(!(try nativeWallpaperMenuItem(item, action: .preview)).isEnabled)
        #expect(!(try nativeWallpaperMenuItem(item, action: .rename)).isEnabled)
        #expect(!(try nativeWallpaperMenuItem(item, action: .confirmOwnership)).isEnabled)
        #expect(!(try nativeWallpaperMenuItem(item, action: .delete)).isEnabled)
        #expect(try nativeWallpaperMenuItem(item, action: .storage).isEnabled)
    }

    @Test func staleMenusCannotActOnReconfiguredOrReusedItems() throws {
        LayoutTestSupport.prepareApplication()
        let item = NativeWallpaperItem(), generation = UUID()
        var calls = 0
        item.configure(item: try nativeWallpaperFixture(id: "first"), mode: .grid, canMutate: true,
            thumbnailGeneration: generation) { _, _, _ in calls += 1 }
        let staleRename = try nativeWallpaperMenuItem(item, action: .rename)
        item.configure(item: try nativeWallpaperFixture(id: "second"), mode: .list, canMutate: true,
            thumbnailGeneration: generation) { _, _, _ in calls += 1 }
        if let action = staleRename.action { NSApp.sendAction(action, to: staleRename.target, from: staleRename) }
        #expect(calls == 0)
        let activeRename = try nativeWallpaperMenuItem(item, action: .rename)
        if let action = activeRename.action { NSApp.sendAction(action, to: activeRename.target, from: activeRename) }
        #expect(calls == 1)
        item.prepareForReuse()
        if let action = activeRename.action { NSApp.sendAction(action, to: activeRename.target, from: activeRename) }
        #expect(calls == 1 && item.wallpaperID == nil && item.view.menu == nil)
        #expect(try nativeWallpaperControl(item, "wallpaper-title", as: NSTextField.self).stringValue.isEmpty)
    }

    @Test func thumbnailRefreshPreservesPresentationAndUsesLatestActionCallback() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-native-refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let thumbnailURL = directory.appendingPathComponent("thumbnail.png")
        try nativeWallpaperPNG(width: 480, height: 120).write(to: thumbnailURL)
        let wallpaper = try nativeWallpaperFixture(thumbnail: thumbnailURL, processing: true)
        let item = NativeWallpaperItem()
        var oldCalls = 0
        var latestCalls: [(NativeWallpaperAction, String)] = []
        item.configure(item: wallpaper, mode: .grid, canMutate: true,
            thumbnailGeneration: UUID()) { _, _, _ in oldCalls += 1 }
        let window = nativeWallpaperWindow(item, size: CGSize(width: 300, height: NativeWallpaperItem.gridHeight))
        defer { window.contentView = nil; window.close() }
        let originalImage = try await nativeWallpaperWaitForImage(item)
        #expect(originalImage.size.width > originalImage.size.height)
        let originalMenu = try #require(item.view.menu)
        let rename = try nativeWallpaperMenuItem(item, action: .rename)
        let labels = try ["wallpaper-title", "wallpaper-processing", "wallpaper-size", "wallpaper-status"].map {
            (identifier: $0, label: try nativeWallpaperControl(item, $0, as: NSTextField.self))
        }
        let originalText = labels.map { $0.label.stringValue }
        let originalFrames = labels.map { $0.label.frame }

        // The same managed thumbnail path can hold a refreshed image. Its
        // generation must change the decoded image without rebuilding actions.
        try nativeWallpaperPNG(width: 120, height: 480).write(to: thumbnailURL)
        let refreshedGeneration = UUID()
        item.configure(item: wallpaper, mode: .grid, canMutate: true,
            thumbnailGeneration: refreshedGeneration) { action, id, _ in latestCalls.append((action, id)) }
        // Refresh keeps the old pixels visible during identity inspection. Wait
        // for replacement completion, not merely the presence of any image.
        let refreshedImage = try await nativeWallpaperWaitForImage(item) { $0 !== originalImage }
        #expect(refreshedImage.size.height > refreshedImage.size.width)
        #expect(refreshedImage !== originalImage)
        #expect(item.view.menu === originalMenu)
        #expect(try nativeWallpaperMenuItem(item, action: .rename) === rename)
        for (index, saved) in labels.enumerated() {
            let current = try nativeWallpaperControl(item, saved.identifier, as: NSTextField.self)
            #expect(current === saved.label)
            #expect(current.stringValue == originalText[index] && current.frame == originalFrames[index])
        }
        if let action = rename.action { NSApp.sendAction(action, to: rename.target, from: rename) }
        #expect(oldCalls == 0)
        #expect(latestCalls.count == 1 && latestCalls[0].0 == .rename && latestCalls[0].1 == wallpaper.id)

        // A semantic permission change still replaces the menu token, even
        // when the wallpaper and its thumbnail generation remain identical.
        item.configure(item: wallpaper, mode: .grid, canMutate: false,
            thumbnailGeneration: refreshedGeneration) { action, id, _ in latestCalls.append((action, id)) }
        #expect(item.view.menu !== originalMenu)
        #expect(!(try nativeWallpaperMenuItem(item, action: .rename)).isEnabled)
        if let action = rename.action { NSApp.sendAction(action, to: rename.target, from: rename) }
        #expect(latestCalls.count == 1)
    }

    @Test func asyncNativeThumbnailsFollowCurrentIdentityAndResumeAfterDisplayCancellation() async throws {
        LayoutTestSupport.prepareApplication()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phonto-native-item-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = directory.appendingPathComponent("landscape.png")
        let secondURL = directory.appendingPathComponent("portrait.png")
        try nativeWallpaperPNG(width: 480, height: 120).write(to: firstURL)
        try nativeWallpaperPNG(width: 120, height: 480).write(to: secondURL)
        let first = try nativeWallpaperFixture(id: "first", thumbnail: firstURL)
        let second = try nativeWallpaperFixture(id: "second", thumbnail: secondURL)
        let item = NativeWallpaperItem(), generation = UUID()
        item.configure(item: first, mode: .grid, canMutate: true, thumbnailGeneration: generation) { _, _, _ in }
        let window = nativeWallpaperWindow(item, size: CGSize(width: 300, height: 344))
        defer { window.contentView = nil; window.close() }
        // Both configurations happen before yielding to either image task.
        item.configure(item: second, mode: .grid, canMutate: true, thumbnailGeneration: generation) { _, _, _ in }
        let image = try await nativeWallpaperWaitForImage(item)
        #expect(item.wallpaperID == "second" && image.size.height > image.size.width)
        for _ in 0..<10 {
            item.configure(item: second, mode: .grid, canMutate: true, thumbnailGeneration: generation) { _, _, _ in }
            item.view.needsLayout = true
            item.view.layoutSubtreeIfNeeded()
        }
        #expect(try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self).image === image)
        item.cancelThumbnail()
        #expect(try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self).image == nil)
        item.configure(item: second, mode: .grid, canMutate: true, thumbnailGeneration: generation) { _, _, _ in }
        let resumed = try await nativeWallpaperWaitForImage(item)
        #expect(resumed.size.height > resumed.size.width)
        item.prepareForReuse()
        try await Task.sleep(for: .milliseconds(20))
        #expect(item.wallpaperID == nil)
        #expect(try nativeWallpaperControl(item, "wallpaper-thumbnail", as: NSImageView.self).image == nil)
    }
}
