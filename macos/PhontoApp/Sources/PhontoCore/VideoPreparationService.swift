import Foundation

/// Immutable, validated video metadata. Times are relative to the video track;
/// trackStart is only the offset needed by AVKit's asset coordinates.
public struct PreparedVideo: Sendable {
    public let duration: Double
    public let displayWidth: Double
    public let displayHeight: Double
    public let trackStart: Double
    public let hdrFormat: HDRFormat?
    /// Sample-based frame rate from the probe; absent from older helpers.
    public let nominalFps: Double?
    public let outputFps: Double?
    public let sourceID: String
    public let variantID: String
    public let entryExists: Bool
    public let encodedWidth, encodedHeight: Double?
    public let sourceToken: String?
    public let resolutionSupport: SuperResolutionSupport
    public let output: OutputPlan?

    init(_ event: BackendEvent) throws {
        try event.validated(for: .probe)
        guard let duration = event.durationSeconds, let width = event.displayWidth, let height = event.displayHeight,
              let start = event.trackStartSeconds, let source = event.sourceID, let variant = event.variantID,
              let exists = event.exists else {
            throw BackendFailure(code: "protocol_error", message: "Incomplete video information.")
        }
        encodedWidth = event.encodedWidth; encodedHeight = event.encodedHeight
        sourceToken = event.sourceToken
        hdrFormat = event.hdrFormat
        outputFps = event.outputFps
        resolutionSupport = event.resolutionSupport ?? .init()
        output = event.output
        self.duration = duration
        displayWidth = width; displayHeight = height; trackStart = start
        nominalFps = event.nominalFps.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        sourceID = source; variantID = variant; entryExists = exists
    }
}

/// Read-only preparation is independent of serial catalog mutations. Future
/// analyses belong at this boundary, not in the player or transaction writer.
public protocol VideoPreparing: Sendable {
    func compare(_ request: ComparisonRequest, progress: @escaping @Sendable (Double) async -> Void) async throws -> ComparisonSample
    func probe(_ url: URL, edit: ClipEdit?, endIsFullLength: Bool, processing: VideoProcessingOptions) async throws -> PreparedVideo
    /// Decodes the whole source once to report repeated frames and cadence.
    func analyze(_ url: URL, progress: @escaping @Sendable (Double) async -> Void) async throws -> FrameAnalysis
    func analyzeLoop(_ url: URL, edit: ClipEdit, interpolateFps: Int?,
                     progress: @escaping @Sendable (Double) async -> Void) async throws -> LoopAnalysis
}

public extension VideoPreparing {
    func compare(_ request: ComparisonRequest, progress: @escaping @Sendable (Double) async -> Void) async throws -> ComparisonSample {
        throw BackendFailure(code: "backend_unavailable", message: "Comparison is unavailable for this source.")
    }
}

public struct VideoPreparationService: VideoPreparing {
    private let backend: any WallpaperBackend
    public init(backend: any WallpaperBackend) { self.backend = backend }

    public func compare(_ request: ComparisonRequest, progress: @escaping @Sendable (Double) async -> Void) async throws -> ComparisonSample {
        let ticket = UUID()
        let response = try await backend.run(BackendArguments.comparison(request, ticket: ticket), command: .check) { event in
            if let fraction = event.fraction { await progress(fraction) }
        }
        let sample = try ComparisonSample(request: request, ticket: ticket, event: response)
        try Task.checkCancellation()
        return sample
    }

    public func probe(_ url: URL, edit: ClipEdit? = nil, endIsFullLength: Bool = false,
                      processing: VideoProcessingOptions = .init()) async throws -> PreparedVideo {
        let args = BackendArguments.probe(url, edit: edit, endIsFullLength: endIsFullLength, processing: processing)
        let response = try await backend.run(args, command: .probe)
        return try PreparedVideo(response)
    }
    public func analyzeLoop(_ url: URL, edit: ClipEdit, interpolateFps: Int?,
                            progress: @escaping @Sendable (Double) async -> Void = { _ in }) async throws -> LoopAnalysis {
        let response = try await backend.run(BackendArguments.analyzeLoop(url, edit: edit,
                                                                        interpolateFps: interpolateFps), command: .loopAnalysis) { event in
            if event.type == "progress", let fraction = event.fraction, fraction.isFinite { await progress(fraction) }
        }
        let analysis = try LoopAnalysis(response)
        guard analysis.candidates.allSatisfy({ $0.startSeconds >= edit.start - 0.000001 && $0.endSeconds <= edit.end + 0.000001 }) else {
            throw BackendFailure(code: "protocol_error", message: "Loop candidate is outside the requested search selection.")
        }
        return analysis
    }
    public func analyze(_ url: URL, progress: @escaping @Sendable (Double) async -> Void = { _ in }) async throws -> FrameAnalysis {
        let response = try await backend.run(BackendArguments.diagnose(url), command: .diagnose) { event in
            if event.type == "progress", let fraction = event.fraction { await progress(fraction) }
        }
        return try FrameAnalysis(response)
    }
}

public extension VideoDraft {
    func checkSource(_ video: PreparedVideo) throws {
        guard sourceToken == video.sourceToken else {
            throw BackendFailure(code: "invalid_input", message: "Video changed since selection.",
                                 detailKey: "backend.detail.source_changed")
        }
    }
}
