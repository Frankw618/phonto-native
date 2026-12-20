import Foundation

/// Optional durable import recipe, independent of titles and source-file paths.
/// It describes requested processing, not a claim about synthesized frame count.
public struct ProcessingMetadata: Codable, Equatable, Sendable {
    public struct Edit: Codable, Equatable, Sendable {
        public let startUs: Int64
        public let endUs: Int64?
        public let speedNum: Int32
        public let speedDen: Int32
        public let tidy: Bool
        public let interpolateFps: Int?
        public let output: VideoProcessingOptions?
        enum CodingKeys: String, CodingKey {
            case startUs = "start_us", endUs = "end_us"
            case speedNum = "speed_num", speedDen = "speed_den"
            case output, tidy, interpolateFps = "interpolate_fps"
        }
    }
    public let version: Int
    public let sourceDurationSeconds: Double
    public let edit: Edit
    enum CodingKeys: String, CodingKey {
        case version, edit, sourceDurationSeconds = "source_duration_seconds"
    }
    public var isValid: Bool {
        let recipeValid = version == 1 ? edit.output == nil :
            version == 2 && edit.output != nil && edit.output != VideoProcessingOptions() && edit.output?.interpolateFps == nil
        guard recipeValid, sourceDurationSeconds.isFinite, sourceDurationSeconds > 0,
              sourceDurationSeconds < 9_000_000_000, edit.startUs >= 0,
              edit.speedNum > 0, edit.speedDen > 0 else { return false }
        let end = edit.endUs.map { Double($0) / 1_000_000 } ?? sourceDurationSeconds
        let start = Double(edit.startUs) / 1_000_000
        return start < end && end <= sourceDurationSeconds + 0.000001 &&
            (0.25...2).contains(Double(edit.speedNum) / Double(edit.speedDen)) &&
            (edit.interpolateFps == nil || edit.tidy) && VideoProcessingOptions.acceptsInterpolation(edit.interpolateFps)
    }
    public var summary: String? {
        guard isValid else { return nil }
        let locale = Locale(identifier: "en_US_POSIX")
        var parts: [String] = []
        if edit.startUs != 0 || edit.endUs != nil {
            let end = edit.endUs.map { Double($0) / 1_000_000 } ?? sourceDurationSeconds
            parts.append(String(format: L10n.text("processing.clip"), locale: locale, Double(edit.startUs) / 1_000_000, end))
        }
        if edit.speedNum != edit.speedDen {
            parts.append(String(format: "%g×", locale: locale, Double(edit.speedNum) / Double(edit.speedDen)))
        }
        if let rate = edit.interpolateFps { parts.append(L10n.format("processing.interpolate", rate)) }
        else if edit.tidy { parts.append(L10n.text("processing.tidy")) }
        parts += edit.output?.enhancements ?? []
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
