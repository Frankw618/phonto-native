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
    case standard, high, ultra, extreme
    public var targetMbps: Int {
        switch self { case .standard: 30; case .high: 60; case .ultra: 120; case .extreme: 160 }
    }
    public var title: String {
        switch self {
        case .standard: L10n.text("processing.standard")
        case .high: L10n.text("processing.high")
        case .ultra: L10n.text("processing.ultra")
        case .extreme: L10n.text("processing.extreme")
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
    public static let interpolationRates = [60, 120, 240]
    public static func acceptsInterpolation(_ fps: Int?) -> Bool {
        fps.map(interpolationRates.contains) ?? true
    }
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
    /// Use the coded raster, not the presentation transform. Older recipes may
    /// still contain 4× modes, but only 720p, 1080p and 1440p can be upscaled.
    private func is4K(_ mode: SuperResolution) -> Bool {
        guard mode.scale <= 3 else { return false }
        let w = (encodedWidth ?? width) * mode.scale
        let h = (encodedHeight ?? height) * mode.scale
        return (w == 3840 && h == 2160) || (w == 2160 && h == 3840)
    }

    var availableResolutions: [SuperResolution] {
        resolutionSupport.available.filter { $0 != .off && is4K($0) }
    }

    private var normalizedSpeed: Double { (edit.speed * 1_000_000).rounded() / 1_000_000 }

    /// Match OutputPlan's nominal encoder cadence, including Rust's normalized
    /// speed. A final hold can make the measured mean in the summary lower.
    var supportsExtreme: Bool {
        guard is4K(processing.superResolution) else { return false }
        if let rate = processing.interpolateFps { return rate == 240 }
        guard let nominalFps else { return false }
        return abs(nominalFps * normalizedSpeed - 240) <= 240 * Double(Float.ulpOfOne)
    }

    var availableQualities: [EncodingQuality] {
        EncodingQuality.allCases.filter { $0 != .extreme || supportsExtreme }
    }

    /// Only for interactive edits. Applying a saved preset validates the
    /// original selection against every draft before changing any of them.
    mutating func adjustQualityForOutput() {
        if processing.quality == .extreme && !supportsExtreme { processing.quality = .ultra }
    }

    private var validOutput: Bool {
        VideoProcessingOptions.acceptsInterpolation(processing.interpolateFps) &&
        (processing.superResolution == .off || is4K(processing.superResolution)) &&
        (processing.quality != .extreme || supportsExtreme)
    }
    var supportsProcessing: Bool {
        validOutput && (processing.superResolution == .off || resolutionSupport.available.contains(processing.superResolution))
    }
    func outputDimensions(for resolution: SuperResolution) -> String {
        String(format: "%.0f × %.0f", locale: Locale(identifier: "en_US_POSIX"),
               (width * resolution.scale).rounded(), (height * resolution.scale).rounded())
    }

    var outputSummary: String? { estimatedOutput()?.summary }

    /// A restored queue has no live model availability until its next probe.
    func estimatedOutput(confirmedRate: Double? = nil) -> OutputEstimate? {
        guard edit.isValid(duration: duration), width.isFinite, height.isFinite, validOutput,
              let rate = confirmedRate ?? processing.interpolateFps.map(Double.init) ??
                (averageFps ?? nominalFps).map({ $0 * normalizedSpeed }) else { return nil }
        // Mirror NormalizedEdit and the capacity preflight. A full-length end
        // uses the track's exact duration instead of the rounded boundary.
        let startUs = (edit.start * 1_000_000).rounded()
        let endUs = (edit.end * 1_000_000).rounded()
        guard startUs < endUs else { return nil }
        let end = endUs == (duration * 1_000_000).rounded() ? duration : endUs / 1_000_000
        let seconds = (end - startUs / 1_000_000) / normalizedSpeed
        let mbps = processing.quality.targetMbps
        let bytes = (Double(mbps) * 1_000_000 * seconds / 8).rounded(.up)
        guard let size = UInt64(exactly: bytes), size <= UInt64.max / 3, rate.isFinite, rate > 0 else { return nil }
        let dimensions = outputDimensions(for: processing.superResolution)
        let locale = Locale(identifier: "en_US_POSIX")
        let fps = String(format: "%.2f", locale: locale, rate).replacingOccurrences(of: ".00", with: "")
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
