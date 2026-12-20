import AppKit
import PhontoCore
import UniformTypeIdentifiers

struct VersionReplacement: Equatable {
    let original: WallpaperItem
    let replacement: WallpaperItem
    let reviewedOrder: [String]

    func validate(_ items: [WallpaperItem]) throws {
        guard original.id != replacement.id, original.canDelete, !original.ownershipChanged,
              original.selection == "not_selected", replacement.isReadyForActivation,
              items.map(\.id) == reviewedOrder, items.contains(original), items.contains(replacement) else {
            throw BackendFailure(code: "catalog_changed", message: "The replacement or its reviewed library position changed.")
        }
    }

    /// Put the already verified output next to its predecessor before removing
    /// anything. Any failed order write leaves both versions available.
    func positionedOrder() -> [String] {
        var sequence = reviewedOrder.filter { $0 != replacement.id }
        guard let index = sequence.firstIndex(of: original.id) else { return reviewedOrder }
        sequence.insert(replacement.id, at: index + 1)
        return sequence
    }
}

extension VideoDraft {
    mutating func restoreProcessing(from previous: WallpaperItem) throws {
        guard previous.videoPath.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() != url.resolvingSymlinksInPath() }) ?? true else {
            throw BackendFailure(code: "invalid_input", message: "Select the original source, not the deployed wallpaper.",
                                 detailKey: "reprocess.original_required")
        }
        guard let metadata = previous.processing, metadata.isValid else {
            name = previous.name; nameWasEdited = true; priorWallpaperID = previous.id
            nativeTrimMessage = L10n.text("reprocess.no_recipe")
            return
        }
        let recorded = metadata.edit
        let start = Double(recorded.startUs) / 1_000_000
        let end = recorded.endUs.map { Double($0) / 1_000_000 } ?? duration
        let range = ClipEdit(start: start, end: min(end, duration),
                             speed: Double(recorded.speedNum) / Double(recorded.speedDen))
        guard abs(duration - metadata.sourceDurationSeconds) <= 0.01, end <= duration + 0.000001,
              range.isValid(duration: duration) else {
            throw BackendFailure(code: "invalid_input", message: "Source duration does not match the saved recipe.",
                                 detailKey: "reprocess.wrong_length")
        }
        name = previous.name; nameWasEdited = true; priorWallpaperID = previous.id
        edit = range
        processing = recorded.output ?? VideoProcessingOptions()
        processing.interpolateFps = recorded.interpolateFps
        if processing.superResolution != .off && !availableResolutions.contains(processing.superResolution) {
            processing.superResolution = .off
        }
        adjustQualityForOutput()
        if processing.quality != (recorded.output?.quality ?? .standard) {
            nativeTrimMessage = L10n.text("reprocess.quality_unavailable")
        } else if processing.superResolution != (recorded.output?.superResolution ?? .off) {
            nativeTrimMessage = L10n.text("reprocess.scale_unavailable")
        } else if recorded.tidy && recorded.interpolateFps == nil {
            nativeTrimMessage = L10n.text("reprocess.legacy")
        }
    }
}

extension AppStore {
    func chooseOriginal(for item: WallpaperItem) {
        guard canPrepareVideos, mayMutate, !collectionsPresented else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.text("reprocess.title")
        panel.message = L10n.format("reprocess.choose", item.name)
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self, self.items.contains(item), self.mayMutate else { return }
                self.prepare([url], reprocessing: item)
            }
        }
    }

    func reviewReplacement(_ job: ImportJob) {
        guard mayMutate, !editorPresented, job.status == .imported,
              let oldID = job.draft.priorWallpaperID, oldID != job.variantID,
              let original = items.first(where: { $0.id == oldID }),
              let updated = items.first(where: { $0.id == job.variantID }) else { return }
        let review = VersionReplacement(original: original, replacement: updated, reviewedOrder: items.map(\.id))
        do {
            try review.validate(items)
            replacementReview = review
            deleteCandidate = original
        } catch { show(error) }
    }
}
