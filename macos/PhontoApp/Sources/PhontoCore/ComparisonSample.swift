import Foundation
import Darwin

/// The editor chooses a track-relative start and a length in output seconds.
/// Trimming, speed and source identity use the same values as import.
public struct ComparisonRequest: Equatable, Sendable {
    public let url: URL
    public let sourceToken: String
    public let edit: ClipEdit
    public let trackStart: Double
    public let options: VideoProcessingOptions

    public init?(draft: VideoDraft, start: Double, seconds: Double) {
        guard let token = draft.sourceToken, UUID(uuidString: token) != nil, draft.url.isFileURL,
              draft.supportsProcessing, draft.edit.isValid(duration: draft.duration), start.isFinite,
              seconds.isFinite, (0.1...5).contains(seconds), draft.trackStart.isFinite else { return nil }
        let span = min(draft.edit.end - draft.edit.start, seconds * draft.edit.speed)
        let lower = max(draft.edit.start, min(start, draft.edit.end - span))
        url = draft.url
        sourceToken = token
        trackStart = draft.trackStart
        edit = ClipEdit(start: lower, end: min(draft.edit.end, lower + span), speed: draft.edit.speed)
        options = draft.processing
    }
}

/// A one-owner ticket. Never accept an arbitrary path from helper output.
/// Cleanup checks both inode identities and never recursively removes a directory.
public final class ComparisonSample: Sendable {
    public let request: ComparisonRequest
    public let url: URL
    public let times: [Double]
    public let duration: Double
    public let plan: OutputPlan
    private let directory: Int32
    private let movieInode: ino_t
    private let directoryInode: ino_t

    // Foundation can prefer the Darwin user-temp directory over the inherited
    // TMPDIR. Pin a single resolved root on both sides of the handoff.
    static var temporaryRoot: URL {
        if let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        }
        return FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    }

    init(request: ComparisonRequest, ticket: UUID, event: BackendEvent,
         root: URL = ComparisonSample.temporaryRoot) throws {
        let name = ticket.uuidString.lowercased()
        guard event.previewID == name, let frames = event.previewTimes, let duration = event.outputDurationSeconds,
              let output = event.output, !frames.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let folder = root.appendingPathComponent("phonto-sample-" + name, isDirectory: true)
        let fd = open(folder.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        var dir = stat(), file = stat()
        guard fstat(fd, &dir) == 0, dir.st_uid == getuid(), dir.st_mode & 0o077 == 0,
              fstatat(fd, "new-video.mov", &file, AT_SYMLINK_NOFOLLOW) == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_size > 0, file.st_nlink == 1 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        self.request = request
        self.url = folder.appendingPathComponent("new-video.mov")
        self.times = frames; self.duration = duration; plan = output
        directory = fd; movieInode = file.st_ino; directoryInode = dir.st_ino
    }

    deinit {
        defer { close(directory) }
        var file = stat(), dir = stat()
        let parent = url.deletingLastPathComponent().path
        guard fstatat(directory, "new-video.mov", &file, AT_SYMLINK_NOFOLLOW) == 0,
              file.st_ino == movieInode, file.st_mode & S_IFMT == S_IFREG,
              lstat(parent, &dir) == 0, dir.st_ino == directoryInode, dir.st_mode & S_IFMT == S_IFDIR else { return }
        if unlinkat(directory, "new-video.mov", 0) == 0 { _ = rmdir(parent) }
    }
}
