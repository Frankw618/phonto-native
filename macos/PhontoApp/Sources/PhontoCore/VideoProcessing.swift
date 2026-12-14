import Foundation

public enum SuperResolution: String, Codable, Sendable, CaseIterable {
    case off
    case oneAndHalf = "quality-1.5x", double = "quality-2x", triple = "quality-3x", quad = "quality-4x"
    case fastOneAndHalf = "fast-1.5x", fastDouble = "fast-2x", fastQuad = "fast-4x"

    public var scale: Double {
        switch self {
        case .off: 1
        case .oneAndHalf, .fastOneAndHalf: 1.5
        case .double, .fastDouble: 2
        case .triple: 3
        case .quad, .fastQuad: 4
        }
    }
    public var factor: String { String(format: "%g×", locale: Locale(identifier: "en_US_POSIX"), scale) }
    public var isFast: Bool { [.fastOneAndHalf, .fastDouble, .fastQuad].contains(self) }

    public var title: String {
        switch self {
        case .off: return L10n.text("ui.editor.interpolation_off")
        case .oneAndHalf, .double, .triple, .quad: return L10n.format("processing.super_resolution", factor)
        case .fastOneAndHalf, .fastDouble, .fastQuad: return L10n.format("processing.super_resolution_fast", factor)
        }
    }
}

public enum EncodingQuality: String, Codable, Sendable, CaseIterable {
    case standard, high, ultra
    public var multiplier: Double {
        switch self { case .standard: 1; case .high: 1.5; case .ultra: 2 }
    }
    public var title: String {
        switch self {
        case .standard: L10n.text("processing.standard")
        case .high: L10n.text("processing.high")
        case .ultra: L10n.text("processing.ultra")
        }
    }
}

public struct SuperResolutionSupport: Decodable, Equatable, Sendable {
    public enum Model: String, Decodable, Sendable {
        case unavailable, downloadRequired = "download_required", downloading, ready
    }
    public let available: [SuperResolution]
    public let model: Model
    public let modelWidth, modelHeight: Int?
    enum CodingKeys: String, CodingKey {
        case available, model, modelWidth = "model_width", modelHeight = "model_height"
    }
    public init(available: [SuperResolution] = [], model: Model = .unavailable, modelWidth: Int? = nil, modelHeight: Int? = nil) {
        self.modelWidth = modelWidth
        self.modelHeight = modelHeight
        self.available = available
        self.model = model
    }
    public var isValid: Bool {
        (modelWidth.map { (1...1920).contains($0) } ?? true) &&
        (modelHeight.map { (1...1080).contains($0) } ?? true) &&
        !available.contains(.off) && Set(available).count == available.count &&
            (model == .ready || available.allSatisfy { $0.isFast })
    }
}

public struct OutputPlan: Decodable, Equatable, Sendable {
    public let width, height, displayWidth, displayHeight, bitrate: Int
    enum CodingKeys: String, CodingKey {
        case width, height, displayWidth = "display_width", displayHeight = "display_height", bitrate = "bitrate_bps"
    }
    public var isValid: Bool { [width, height, displayWidth, displayHeight, bitrate].allSatisfy { $0 > 0 && $0 <= Int32.max } }
}

/// A draft owns a value copy. Confirmation freezes it in the queue for both
/// the probe and install commands. Temporal preparation stays in Rust.
public struct VideoProcessingOptions: Equatable, Sendable, Codable {
    public var interpolateFps: Int?
    public var superResolution: SuperResolution
    public var quality: EncodingQuality
    enum CodingKeys: String, CodingKey {
        case interpolateFps = "interpolate_fps", superResolution = "super_resolution", quality
    }
    public init(interpolateFps: Int? = nil, superResolution: SuperResolution = .off, quality: EncodingQuality = .standard) {
        self.interpolateFps = interpolateFps
        self.superResolution = superResolution
        self.quality = quality
    }
    var cadenceArguments: [String] {
        interpolateFps.map { ["--interpolate-fps", String($0)] } ?? []
    }
    var arguments: [String] {
        var result = cadenceArguments
        if superResolution != .off { result += ["--super-resolution", superResolution.rawValue] }
        if quality != .standard { result += ["--quality", quality.rawValue] }
        return result
    }
    public var enhancements: [String] {
        var parts: [String] = []
        if superResolution != .off { parts.append(superResolution.title) }
        if quality != .standard { parts.append(quality.title) }
        return parts
    }
}

public extension VideoDraft {
    var supportsProcessing: Bool {
        (processing.interpolateFps.map { [120, 240].contains($0) } ?? true) &&
        (processing.superResolution == .off || resolutionSupport.available.contains(processing.superResolution))
    }
    func outputDimensions(for resolution: SuperResolution) -> String {
        String(format: "%.0f × %.0f", locale: Locale(identifier: "en_US_POSIX"), width * resolution.scale, height * resolution.scale)
    }

    var outputSummary: String? { estimatedOutput()?.summary }

    /// The measured mean includes final holds. Keep the encoder's nominal rate
    /// for its quality budget, even when the visible frame count is lower.
    func estimatedOutput(confirmedRate: Double? = nil) -> OutputEstimate? {
        guard edit.isValid(duration: duration), let nominalFps, nominalFps.isFinite, nominalFps > 0,
              width.isFinite, height.isFinite else { return nil }
        let scale = processing.superResolution.scale
        let cadence = processing.interpolateFps.map(Double.init) ?? nominalFps * edit.speed
        let rate = confirmedRate ?? processing.interpolateFps.map(Double.init) ?? (averageFps ?? nominalFps) * edit.speed
        let pixels = (encodedWidth ?? width) * (encodedHeight ?? height) * scale * scale
        let perSecond = max(40_000_000, 160_000_000 * pixels / (3840 * 2160) * max(1, cadence / 240)).rounded() * processing.quality.multiplier
        let bytes = (perSecond * edit.outputDuration / 8).rounded()
        guard let size = UInt64(exactly: bytes), size <= UInt64.max / 3, rate.isFinite, rate > 0 else { return nil }
        let dimensions = outputDimensions(for: processing.superResolution)
        let locale = Locale(identifier: "en_US_POSIX")
        let fps = String(format: "%.2f", locale: locale, rate).replacingOccurrences(of: ".00", with: "")
        let mbps = String(format: "%.1f", locale: locale, perSecond / 1_000_000).replacingOccurrences(of: ".0", with: "")
        let summary = "\(dimensions) · \(fps) fps · \(mbps) Mbps · ≈ \(ManagedStorage.format(size))"
        return OutputEstimate(summary: summary, videoBytes: size)
    }
}

public struct OutputEstimate: Equatable, Sendable {
    public let summary: String
    public let videoBytes: UInt64
    public var retainedBytes: UInt64 { videoBytes * 2 }
    public var peakBytes: UInt64 { videoBytes * 3 }
    public var spaceSummary: String {
        L10n.format("ui.output.space", ManagedStorage.format(retainedBytes), ManagedStorage.format(peakBytes))
    }
}
