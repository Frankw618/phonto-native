import Foundation

/// One place in the system wallpaper store that still references an entry.
/// `slot` is `desktop` (the wallpaper, which the lock screen animates too),
/// `screen_saver` (the idle screen saver) or `unknown`.
public struct SelectionContext: Codable, Sendable, Equatable {
    public let slot: String
    public let scope: String
    public init(slot: String, scope: String) { self.slot = slot; self.scope = scope }
}

public struct WallpaperItem: Codable, Identifiable, Sendable, Equatable {
    /// Shared eligibility for rule selection and replacement. Presentation
    /// features consume this domain fact without depending on another view model.
    public var hasPlayableMedia: Bool {
        resourceState == "ready" && videoPath != nil && storage?.videoBytes != 0
    }

    public var isReadyForActivation: Bool {
        hasPlayableMedia && storage?.thumbnailBytes != 0 && !ownershipChanged &&
            protectionState != "unsafe" && deleteBlockReason != "unsafe_entry"
    }

    public var isAvailableAsAutomationTarget: Bool {
        isReadyForActivation || (resourceState == "missing" && !ownershipChanged && videoPath != nil &&
            canRepair && protectionState == "protected" && deleteBlockReason != "unsafe_entry")
    }
    public let id: String
    public let name: String
    public let thumbnailPath: String?
    public let videoPath: String?
    public let resourceState: String
    public let selection: String
    public let selectionContexts: [SelectionContext]
    public let canDelete: Bool
    public let deleteBlockReason: String?
    public let canRename: Bool
    public let renameBlockReason: String?
    public let preferredOrder: Int64?
    public let processing: ProcessingMetadata?
    public let storage: ManagedStorage?
    public let protectionState: String?
    public let canRepair: Bool
    public let durableBytes: UInt64?
    /// The managed files no longer match Phonto's ownership record; deletion
    /// stays refused until the person confirms ownership explicitly.
    public let ownershipChanged: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, selection
        case thumbnailPath = "thumbnail_path", videoPath = "video_path"
        case resourceState = "resource_state", canDelete = "can_delete"
        case selectionContexts = "selection_contexts"
        case deleteBlockReason = "delete_block_reason"
        case canRename = "can_rename", renameBlockReason = "rename_block_reason"
        case preferredOrder = "preferred_order"
        case processing, storage
        case protectionState = "protection_state", canRepair = "can_repair", durableBytes = "durable_bytes"
        case ownershipChanged = "ownership_changed"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        thumbnailPath = try values.decodeIfPresent(String.self, forKey: .thumbnailPath)
        videoPath = try values.decodeIfPresent(String.self, forKey: .videoPath)
        resourceState = try values.decode(String.self, forKey: .resourceState)
        selection = try values.decode(String.self, forKey: .selection)
        // Older embedded helpers report only whether an entry is selected.
        selectionContexts = try values.decodeIfPresent([SelectionContext].self, forKey: .selectionContexts) ?? []
        canDelete = try values.decode(Bool.self, forKey: .canDelete)
        deleteBlockReason = try values.decodeIfPresent(String.self, forKey: .deleteBlockReason)
        // Older embedded helpers do not advertise rename support; never infer it
        // from deletion or current wallpaper selection.
        canRename = try values.decodeIfPresent(Bool.self, forKey: .canRename) ?? false
        renameBlockReason = try values.decodeIfPresent(String.self, forKey: .renameBlockReason)
        preferredOrder = try values.decodeIfPresent(Int64.self, forKey: .preferredOrder)
        // Auxiliary badges must not make an otherwise usable legacy library
        // disappear. Unknown/malformed metadata is left undisplayed.
        processing = (try? values.decodeIfPresent(ProcessingMetadata.self, forKey: .processing))
            .flatMap { $0.isValid ? $0 : nil }
        // An absent field is a supported older helper. A malformed byte count
        // must fail decoding instead of presenting a misleading delete estimate.
        storage = try values.decodeIfPresent(ManagedStorage.self, forKey: .storage)
        protectionState = try values.decodeIfPresent(String.self, forKey: .protectionState)
        canRepair = try values.decodeIfPresent(Bool.self, forKey: .canRepair) ?? false
        durableBytes = try values.decodeIfPresent(UInt64.self, forKey: .durableBytes)
        if let storage, let durableBytes,
           storage.totalBytes.addingReportingOverflow(durableBytes).overflow ||
           storage.reclaimableBytes.addingReportingOverflow(durableBytes).overflow {
            throw DecodingError.dataCorruptedError(forKey: .durableBytes, in: values,
                debugDescription: "Combined playback and recovery-copy sizes exceed the supported byte count.")
        }
        // Older helpers never report drift; they refuse the deletion itself.
        ownershipChanged = try values.decodeIfPresent(Bool.self, forKey: .ownershipChanged) ?? false
    }

    private var usesDesktop: Bool { selectionContexts.contains { $0.slot == "desktop" } }
    private var usesScreenSaver: Bool { selectionContexts.contains { $0.slot == "screen_saver" } }

    /// Badge text naming every slot that still references the entry; nil when
    /// the entry is not selected. An unknown placement keeps the generic label.
    public var usageLabel: String? {
        guard selection == "selected" else { return nil }
        switch (usesDesktop, usesScreenSaver) {
        case (true, true): return L10n.text("usage.desktop_saver")
        case (true, false): return L10n.text("usage.desktop_lock")
        case (false, true): return L10n.text("usage.saver")
        case (false, false): return L10n.text("usage.selected")
        }
    }

    /// Which System Settings pane frees the entry for deletion.
    public var usageGuidance: String {
        if usesDesktop { return L10n.text("usage.change_wallpaper") }
        if usesScreenSaver { return L10n.text("usage.change_saver") }
        return L10n.text("usage.change_both")
    }
}

/// Logical sizes on an ownership receipt or observed now; nil means the file
/// was absent. Inode and timestamp identities never leave the helper.
public struct OwnershipEvidence: Decodable, Sendable, Equatable {
    public let videoBytes: UInt64?
    public let thumbnailBytes: UInt64?
    enum CodingKeys: String, CodingKey { case videoBytes = "video_bytes", thumbnailBytes = "thumbnail_bytes" }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        videoBytes = try values.decodeIfPresent(UInt64.self, forKey: .videoBytes)
        thumbnailBytes = try values.decodeIfPresent(UInt64.self, forKey: .thumbnailBytes)
        guard !(videoBytes ?? 0).addingReportingOverflow(thumbnailBytes ?? 0).overflow else {
            throw DecodingError.dataCorruptedError(forKey: .thumbnailBytes, in: values,
                debugDescription: "Ownership resource sizes exceed the supported byte count.")
        }
    }

    /// Decoding rejects overflow before an instance becomes available.
    public var totalBytes: UInt64 { (videoBytes ?? 0) + (thumbnailBytes ?? 0) }
}

public struct BackendCapabilities: Decodable, Sendable, Equatable {
    public let activationV1: Bool
    public let resourceMaintenanceV1: Bool
    public let catalogUpgradeV1: Bool
    enum CodingKeys: String, CodingKey {
        case activationV1 = "activation_v1", resourceMaintenanceV1 = "resource_maintenance_v1"
        case catalogUpgradeV1 = "catalog_upgrade_v1"
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        activationV1 = try values.decodeIfPresent(Bool.self, forKey: .activationV1) ?? false
        resourceMaintenanceV1 = try values.decodeIfPresent(Bool.self, forKey: .resourceMaintenanceV1) ?? false
        catalogUpgradeV1 = try values.decodeIfPresent(Bool.self, forKey: .catalogUpgradeV1) ?? false
    }
}

public enum HDRFormat: String, Sendable, Codable {
    case pq, hlg
    case metadata = "static"
    public var title: String {
        switch self {
        case .pq: "HDR · PQ"
        case .hlg: "HDR · HLG"
        case .metadata: "HDR"
        }
    }
}

public struct BackendEvent: Decodable, Sendable {
    public let hdrFormat: HDRFormat?
    public let version: Int
    public let type: String
    public let command: String?
    public let items: [WallpaperItem]?
    public let backendState: String?
    public let backupID: String?
    public let restoredID: String?
    public let inputPath: String?
    public let durationSeconds: Double?
    public let trackStartSeconds: Double?
    public let displayWidth: Double?
    public let displayHeight: Double?
    public let outputDurationSeconds: Double?
    public let outputFps: Double?
    public let encodedWidth, encodedHeight: Double?
    public let sourceToken: String?
    public let resolutionSupport: SuperResolutionSupport?
    public let output: OutputPlan?
    public let sourceID: String?
    public let variantID: String?
    public let exists: Bool?
    public let frames: Int?
    public let nominalFps: Double?
    public let effectiveFps: Double?
    public let duplicateFrames: Int?
    public let duplicateRatio: Double?
    public let irregularTiming: Bool?
    public let recommendTidy: Bool?
    public let tidy: TidyOutcome?
    public let candidates: [LoopCandidate]?
    public let reason: String?
    public let selectionSeam: Double?
    public let stage: String?
    public let fraction: Double?
    public let status: String?
    public let assetID: String?
    public let code: String?
    public let message: String?
    public let detail: String?
    public let detailKey: String?
    public let detailArguments: [String: String]?
    public let report: MaintenanceReport?
    public let resourceReport: ResourceMaintenanceReport?
    public let catalogCompatibility: CatalogCompatibility?
    public let catalogUpgradeReport: CatalogUpgradeReport?
    public let cleanup: CleanupOutcome?
    public let planToken: String?
    public let changed: Bool?
    public let ownershipRecorded: OwnershipEvidence?
    public let ownershipCurrent: OwnershipEvidence?
    public let capabilities: BackendCapabilities?
    public let activationScope: String?
    public let activationSlots: [String]?
    public let changedNodes: UInt64?
    public let reloadWarning: String?
    public let previewID: String?
    public let previewTimes: [Double]?

    enum CodingKeys: String, CodingKey {
        case version, type, command, items, exists, frames, stage, fraction, status, code, message, detail, tidy, candidates, reason, report, cleanup, changed
        case planToken = "plan_token", ownershipRecorded = "recorded", ownershipCurrent = "current"
        case nominalFps = "nominal_fps", effectiveFps = "effective_fps", duplicateFrames = "duplicate_frames"
        case duplicateRatio = "duplicate_ratio", irregularTiming = "irregular_timing", recommendTidy = "recommend_tidy"
        case backendState = "backend_state", backupID = "backup_id", inputPath = "input_path", restoredID = "restored_id"
        case durationSeconds = "duration_seconds", displayWidth = "display_width", displayHeight = "display_height"
        case trackStartSeconds = "track_start_seconds", selectionSeam = "selection_seam"
        case encodedWidth = "width", encodedHeight = "height", sourceToken = "source_token"
        case hdrFormat = "hdr_format"
        case resolutionSupport = "super_resolution", output
        case outputDurationSeconds = "output_duration_seconds", outputFps = "output_fps", sourceID = "source_id"
        case variantID = "variant_id", assetID = "asset_id"
        case detailKey = "detail_key", detailArguments = "detail_arguments"
        case capabilities, activationScope = "scope", activationSlots = "slots"
        case changedNodes = "changed_nodes", reloadWarning = "reload_warning", previewID = "preview_id", previewTimes = "preview_times"
        case catalogCompatibility = "catalog_compatibility"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        type = try values.decode(String.self, forKey: .type)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        items = try values.decodeIfPresent([WallpaperItem].self, forKey: .items)
        backendState = try values.decodeIfPresent(String.self, forKey: .backendState)
        backupID = try values.decodeIfPresent(String.self, forKey: .backupID)
        restoredID = try values.decodeIfPresent(String.self, forKey: .restoredID)
        inputPath = try values.decodeIfPresent(String.self, forKey: .inputPath)
        durationSeconds = try values.decodeIfPresent(Double.self, forKey: .durationSeconds)
        trackStartSeconds = try values.decodeIfPresent(Double.self, forKey: .trackStartSeconds)
        displayWidth = try values.decodeIfPresent(Double.self, forKey: .displayWidth)
        displayHeight = try values.decodeIfPresent(Double.self, forKey: .displayHeight)
        hdrFormat = try values.decodeIfPresent(HDRFormat.self, forKey: .hdrFormat)
        previewID = try values.decodeIfPresent(String.self, forKey: .previewID)
        previewTimes = try values.decodeIfPresent([Double].self, forKey: .previewTimes)
        outputDurationSeconds = try values.decodeIfPresent(Double.self, forKey: .outputDurationSeconds)
        outputFps = try values.decodeIfPresent(Double.self, forKey: .outputFps)
        encodedWidth = try values.decodeIfPresent(Double.self, forKey: .encodedWidth)
        encodedHeight = try values.decodeIfPresent(Double.self, forKey: .encodedHeight)
        sourceToken = try values.decodeIfPresent(String.self, forKey: .sourceToken)
        resolutionSupport = try values.decodeIfPresent(SuperResolutionSupport.self, forKey: .resolutionSupport)
        output = try values.decodeIfPresent(OutputPlan.self, forKey: .output)
        sourceID = try values.decodeIfPresent(String.self, forKey: .sourceID)
        variantID = try values.decodeIfPresent(String.self, forKey: .variantID)
        exists = try values.decodeIfPresent(Bool.self, forKey: .exists)
        frames = try values.decodeIfPresent(Int.self, forKey: .frames)
        nominalFps = try values.decodeIfPresent(Double.self, forKey: .nominalFps)
        effectiveFps = try values.decodeIfPresent(Double.self, forKey: .effectiveFps)
        duplicateFrames = try values.decodeIfPresent(Int.self, forKey: .duplicateFrames)
        duplicateRatio = try values.decodeIfPresent(Double.self, forKey: .duplicateRatio)
        irregularTiming = try values.decodeIfPresent(Bool.self, forKey: .irregularTiming)
        recommendTidy = try values.decodeIfPresent(Bool.self, forKey: .recommendTidy)
        tidy = try values.decodeIfPresent(TidyOutcome.self, forKey: .tidy)
        candidates = try values.decodeIfPresent([LoopCandidate].self, forKey: .candidates)
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        selectionSeam = try values.decodeIfPresent(Double.self, forKey: .selectionSeam)
        stage = try values.decodeIfPresent(String.self, forKey: .stage)
        fraction = try values.decodeIfPresent(Double.self, forKey: .fraction)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        assetID = try values.decodeIfPresent(String.self, forKey: .assetID)
        code = try values.decodeIfPresent(String.self, forKey: .code)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        detail = try values.decodeIfPresent(String.self, forKey: .detail)
        detailKey = values.contains(.detailKey) ? try values.decode(String.self, forKey: .detailKey) : nil
        detailArguments = values.contains(.detailArguments) ? try values.decode([String: String].self, forKey: .detailArguments) : nil
        if command == BackendCommand.resources.rawValue {
            resourceReport = try values.decodeIfPresent(ResourceMaintenanceReport.self, forKey: .report)
            report = nil; catalogUpgradeReport = nil
        } else if command == BackendCommand.catalogUpgrade.rawValue {
            catalogUpgradeReport = try values.decodeIfPresent(CatalogUpgradeReport.self, forKey: .report)
            report = nil; resourceReport = nil
        } else {
            report = try values.decodeIfPresent(MaintenanceReport.self, forKey: .report)
            resourceReport = nil; catalogUpgradeReport = nil
        }
        catalogCompatibility = try values.decodeIfPresent(CatalogCompatibility.self, forKey: .catalogCompatibility)
        cleanup = try values.decodeIfPresent(CleanupOutcome.self, forKey: .cleanup)
        planToken = try values.decodeIfPresent(String.self, forKey: .planToken)
        changed = try values.decodeIfPresent(Bool.self, forKey: .changed)
        ownershipRecorded = try values.decodeIfPresent(OwnershipEvidence.self, forKey: .ownershipRecorded)
        ownershipCurrent = try values.decodeIfPresent(OwnershipEvidence.self, forKey: .ownershipCurrent)
        capabilities = try values.decodeIfPresent(BackendCapabilities.self, forKey: .capabilities)
        activationScope = try values.decodeIfPresent(String.self, forKey: .activationScope)
        activationSlots = try values.decodeIfPresent([String].self, forKey: .activationSlots)
        changedNodes = try values.decodeIfPresent(UInt64.self, forKey: .changedNodes)
        reloadWarning = try values.decodeIfPresent(String.self, forKey: .reloadWarning)
    }

    public static func decode(_ data: Data) throws -> BackendEvent {
        let value = try JSONDecoder().decode(BackendEvent.self, from: data)
        guard value.version == 1, ["progress", "result", "error"].contains(value.type) else {
            throw BackendFailure(code: "protocol_error", message: "Incompatible helper response version. Rebuild the complete application.")
        }
        if let key = value.detailKey {
            guard value.type == "error", !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.detail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                throw BackendFailure(code: "protocol_error", message: "A localized error requires a key and fallback detail.")
            }
        }
        if let arguments = value.detailArguments {
            guard value.detailKey != nil, arguments.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw BackendFailure(code: "protocol_error", message: "Localized error arguments require a key and nonempty argument names.")
            }
        }
        return value
    }
}

/// What tidying did to an imported clip, as reported by the helper.
public struct TidyOutcome: Decodable, Sendable, Equatable {
    public let droppedFrames: Int
    public let outputFps: Double
    public let outputSeconds: Double
    /// Present when the kept frames were also interpolated to this rate.
    public let interpolatedFps: Int?
    /// Frames the converter generated; 0 means every output frame is an original. Absent from older helpers.
    public let synthesizedFrames: Int?
    enum CodingKeys: String, CodingKey {
        case droppedFrames = "dropped_frames", outputFps = "output_fps", outputSeconds = "output_seconds"
        case interpolatedFps = "interpolated_fps", synthesizedFrames = "synthesized_frames"
    }
    public init(droppedFrames: Int, outputFps: Double, outputSeconds: Double, interpolatedFps: Int? = nil, synthesizedFrames: Int? = nil) {
        self.droppedFrames = droppedFrames; self.outputFps = outputFps; self.outputSeconds = outputSeconds
        self.interpolatedFps = interpolatedFps; self.synthesizedFrames = synthesizedFrames
    }
    public var summary: String {
        if let interpolatedFps {
            switch synthesizedFrames {
            case .some(0): return L10n.format("tidy.passthrough", droppedFrames, interpolatedFps)
            case .some(let count): return L10n.format("tidy.synthesized", droppedFrames, interpolatedFps, count)
            case .none: return L10n.format("tidy.interpolated", droppedFrames, interpolatedFps)
            }
        }
        return L10n.format("tidy.output", droppedFrames, outputFps)
    }
}

/// Read-only frame counts and timing diagnosis of a source.
public struct FrameAnalysis: Sendable, Equatable {
    public let frames: Int
    public let nominalFps: Double
    public let effectiveFps: Double
    public let duplicateFrames: Int
    public let duplicateRatio: Double
    public let irregularTiming: Bool
    public let recommendTidy: Bool

    public init(_ event: BackendEvent) throws {
        try event.validated(for: .diagnose)
        guard let frames = event.frames, let nominal = event.nominalFps, let effective = event.effectiveFps,
              let duplicates = event.duplicateFrames, let ratio = event.duplicateRatio,
              let irregular = event.irregularTiming, let recommend = event.recommendTidy else {
            throw BackendFailure(code: "protocol_error", message: "Incomplete frame analysis result.")
        }
        self.frames = frames; nominalFps = nominal; effectiveFps = effective
        duplicateFrames = duplicates; duplicateRatio = ratio; irregularTiming = irregular; recommendTidy = recommend
    }

    public var summary: String {
        let percent = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), duplicateRatio * 100)
        let timing = L10n.text(irregularTiming ? "frames.irregular" : "frames.regular")
        return L10n.format("frames.summary", frames, duplicateFrames, percent, timing)
    }
}

public struct BackendFailure: Error, LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String
    public let backupID: String?
    /// Reason written for the person using the app, when the helper knows one.
    public let detail: String?
    public let detailKey: String?
    public let detailArguments: [String: String]?
    /// Tail of the helper's diagnostic output; logged, never used as a headline.
    public let diagnostics: String?
    public init(code: String, message: String, backupID: String? = nil, detail: String? = nil, diagnostics: String? = nil,
                detailKey: String? = nil, detailArguments: [String: String]? = nil) {
        self.code = code; self.message = message; self.backupID = backupID
        self.detail = detail; self.diagnostics = diagnostics
        self.detailKey = detailKey; self.detailArguments = detailArguments
    }
    public var localizedDetail: String? {
        localizedDetail(language: .current)
    }
    public func localizedDetail(language: AppLanguage) -> String? {
        L10n.detail(key: detailKey, arguments: detailArguments, fallback: detail, language: language)
    }
    public var errorDescription: String? { message }
    public var pausesQueue: Bool {
        detailKey == "backend.detail.import_space" ||
            ["busy", "catalog_changed", "recovery_required", "maintenance_required", "protocol_error", "helper_missing"].contains(code)
    }
    public var userMessage: String {
        switch code {
        case "cancelled": L10n.text("job.stopped")
        case "invalid_input": L10n.text("error.invalid_input")
        case "invalid_name": L10n.text("error.invalid_name")
        case "library_refresh_failed": L10n.text("error.library_refresh_failed")
        case "clip_too_short": L10n.text("error.clip_too_short")
        case "io_error": L10n.text("error.io_error")
        case "busy": L10n.text("error.busy")
        case "catalog_changed": L10n.text("error.catalog_changed")
        case "catalog_incompatible": L10n.text("error.catalog_incompatible")
        case "recovery_required": L10n.text("error.recovery_required")
        case "maintenance_required": L10n.text("error.maintenance_required")
        case "uninstall_blocked": L10n.text("error.uninstall_blocked")
        case "in_use": L10n.text("error.in_use")
        case "selection_unknown": L10n.text("error.selection_unknown")
        case "encoding_failed": L10n.text("error.encoding_failed")
        case "validation_failed": L10n.text("error.validation_failed")
        case "unsafe_entry": L10n.text("error.unsafe_entry")
        case "helper_missing": L10n.text("error.helper_missing")
        case "protocol_error": L10n.text("error.protocol_error")
        case "not_found": L10n.text("error.not_found")
        case "internal_error": L10n.text("error.internal_error")
        case "backend_unavailable": L10n.text("error.backend_unavailable")
        case "automation_error", "automation_blocked": L10n.text("automation.error")
        case "automation_refresh": L10n.text("automation.refresh_warning")
        default: L10n.text("error.unknown")
        }
    }
}

public struct ClipEdit: Equatable, Sendable, Codable {
    public var start: Double
    public var end: Double
    public var speed: Double
    public init(start: Double = 0, end: Double, speed: Double = 1) {
        self.start = start; self.end = end; self.speed = speed
    }
    public func isValid(duration: Double) -> Bool {
        start.isFinite && end.isFinite && speed.isFinite && duration.isFinite &&
        start >= 0 && end > start && end <= duration + 0.000001 && (0.25...2).contains(speed)
    }
    public var outputDuration: Double { (end - start) / speed }
    /// The selected source range as shown next to the output estimate.
    public var rangeSummary: String {
        String(format: L10n.text("clip.range"), locale: Locale(identifier: "en_US_POSIX"), start, end)
    }
    public static let speeds: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2]
}

public struct VideoDraft: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL
    public let duration: Double
    public let width: Double
    public let height: Double
    public let trackStart: Double
    /// Sample-based frame rate of the source, when the probe reported one.
    public let nominalFps: Double?
    public let averageFps: Double?
    public var name: String
    public var nameWasEdited = false
    /// An optional link for a subsequent, separately confirmed replacement.
    /// This is never an overwrite instruction to the import backend.
    public var priorWallpaperID: String?
    public var hdrFormat: HDRFormat?
    public var nativeTrimMessage: String?
    public var edit: ClipEdit
    public let sourceToken: String?
    public let encodedWidth, encodedHeight: Double?
    public var resolutionSupport: SuperResolutionSupport
    public var processing = VideoProcessingOptions()
    public var frameAnalysis: FrameAnalysis?
    public var frameAnalysisMessage: String?
    public var loopAnalysis: LoopAnalysis?
    public var loopAnalysisMessage: String?
    public var loopAnalysisSettings: LoopSearchSettings?
    public var appliedLoopCandidate: LoopCandidate?
    public var loopSearchSettings: LoopSearchSettings { LoopSearchSettings(edit: edit, interpolateFps: processing.interpolateFps) }
    public var loopAnalysisIsCurrent: Bool {
        guard let settings = loopAnalysisSettings, let analysis = loopAnalysis else { return false }
        if settings == loopSearchSettings { return true }
        guard let appliedLoopCandidate else { return false }
        return settings.edit.speed == edit.speed && settings.interpolateFps == processing.interpolateFps && appliedLoopCandidate.matches(edit) &&
            analysis.candidates.contains(appliedLoopCandidate)
    }
    public var currentLoopSeam: Double? {
        guard loopAnalysisIsCurrent else { return nil }
        return appliedLoopCandidate?.score ?? loopAnalysis?.selectionSeam
    }
    public var isUnedited: Bool { edit.start == 0 && edit.end == duration && edit.speed == 1 }
    public var displayName: String {
        name
    }
    public init(url: URL, duration: Double, width: Double, height: Double, trackStart: Double = 0, nominalFps: Double? = nil,
                averageFps: Double? = nil,
                encodedWidth: Double? = nil, encodedHeight: Double? = nil, sourceToken: String? = nil,
                resolutionSupport: SuperResolutionSupport = .init()) {
        self.encodedWidth = encodedWidth; self.encodedHeight = encodedHeight
        self.sourceToken = sourceToken; self.resolutionSupport = resolutionSupport
        self.url = url; self.duration = duration; self.width = width; self.height = height
        self.trackStart = trackStart; self.nominalFps = nominalFps; self.averageFps = averageFps
        self.name = url.deletingPathExtension().lastPathComponent
        self.edit = ClipEdit(end: duration)
    }
    /// "3,840 × 2,160 · 120 fps"; whole rates lose their decimals, others keep two.
    public var mediaSummary: String {
        let posix = Locale(identifier: "en_US_POSIX"), grouped = Locale(identifier: "en_US")
        let pixels = "\(Int(width).formatted(.number.locale(grouped))) × \(Int(height).formatted(.number.locale(grouped)))"
        guard let nominalFps else { return pixels }
        let rate = abs(nominalFps - nominalFps.rounded()) < 0.005
            ? String(Int(nominalFps.rounded()))
            : String(format: "%.2f", locale: posix, nominalFps)
        if let averageFps, averageFps.isFinite, abs(averageFps - nominalFps) >= 0.05 {
            return L10n.format("ui.output.cadences", pixels, rate, averageFps)
        }
        return "\(pixels) · \(rate) fps"
    }
}
