import Foundation
import PhontoCore

/// Only uncompleted, explicitly confirmed imports. Reopening never probes a
/// saved path or starts a writer. Resume goes through a fresh source check.
struct QueueCheckpoint: Codable {
    static let key = "Phonto.pendingImports.v1"
    private static let limit = 2 * 1024 * 1024
    private let version: Int
    private let rows: [Row]

    private struct Row: Codable {
        let path, title, token, variant: String
        let duration, width, height: Double
        let edit: ClipEdit
        let options: VideoProcessingOptions
        let confirmedRate: Double?
        let nominalRate, averageRate, encodedWidth, encodedHeight: Double?
        let previous: String?

        init?(_ job: ImportJob) {
            guard job.status == .waiting || job.status == .running,
                  let identity = job.draft.sourceToken else { return nil }
            let draft = job.draft
            previous = draft.priorWallpaperID
            path = draft.url.path; title = draft.displayName; token = identity; variant = job.variantID
            duration = draft.duration; width = draft.width; height = draft.height
            edit = draft.edit; options = draft.processing; confirmedRate = job.confirmedRate
            nominalRate = draft.nominalFps; averageRate = draft.averageFps
            encodedWidth = draft.encodedWidth; encodedHeight = draft.encodedHeight
        }

        func job() throws -> ImportJob {
            guard path.hasPrefix("/"), !path.utf8.contains(0), !title.utf8.contains(0),
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  UUID(uuidString: token) != nil, UUID(uuidString: variant) != nil,
                  edit.isValid(duration: duration), width > 0, height > 0,
                  width <= Double(Int32.max), height <= Double(Int32.max),
                  VideoProcessingOptions.acceptsInterpolation(options.interpolateFps),
                  [confirmedRate, nominalRate, averageRate, encodedWidth, encodedHeight].compactMap({ $0 })
                    .allSatisfy({ $0.isFinite && $0 > 0 && $0 <= Double(Int32.max) }) else { throw CocoaError(.fileReadCorruptFile) }
            var value = VideoDraft(url: URL(fileURLWithPath: path, isDirectory: false), duration: duration, width: width, height: height,
                                   nominalFps: nominalRate, averageFps: averageRate, encodedWidth: encodedWidth,
                                   encodedHeight: encodedHeight, sourceToken: token)
            if let previous, UUID(uuidString: previous) != nil { value.priorWallpaperID = previous }
            value.name = title; value.nameWasEdited = true; value.edit = edit; value.processing = options
            return ImportJob(draft: value, variantID: variant, confirmedRate: confirmedRate)
        }
    }

    static func load(from defaults: UserDefaults) throws -> [ImportJob] {
        guard let data = defaults.data(forKey: key) else { return [] }
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        let snapshot = try PropertyListDecoder().decode(Self.self, from: data)
        guard snapshot.version == 1 else { throw CocoaError(.fileReadUnknown) }
        return try snapshot.rows.map { try $0.job() }
    }

    static func save(_ queue: ImportQueue, in defaults: UserDefaults) throws {
        let pending = queue.jobs.compactMap(Row.init)
        guard !pending.isEmpty else { defaults.removeObject(forKey: key); return }
        let data: Data
        do { data = try PropertyListEncoder().encode(Self(version: 1, rows: pending)) }
        catch { defaults.removeObject(forKey: key); throw error }
        guard data.count <= limit else {
            defaults.removeObject(forKey: key)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        defaults.set(data, forKey: key)
    }
}

extension AppStore {
    func savePendingJobs() {
        guard let preferences else { return }
        do { try QueueCheckpoint.save(queue, in: preferences) }
        catch { notice = L10n.text("queue.checkpoint_unavailable") }
    }

    func pauseQueue() {
        guard queue.pendingCount > 0 else { return }
        queue.paused = true
    }

    func moveWaiting(_ source: IndexSet, to destination: Int) {
        guard !quitPending, source.count == 1, let origin = source.first,
              queue.jobs.indices.contains(origin), (0...queue.jobs.count).contains(destination) else { return }
        let id = queue.jobs[origin].id
        let target = queue.jobs.dropFirst(destination).first { $0.status == .waiting }?.id
        if queue.moveWaiting(id: id, before: target) { savePendingJobs() }
    }

    func cancelImport(_ id: UUID) {
        guard !quitPending, let job = queue.jobs.first(where: { $0.id == id }) else { return }
        if job.status == .waiting {
            queue.cancel(id: id)
            recoveredJobs.remove(id)
            savePendingJobs()
        } else if job.status == .running, !job.committing, cancellingJobID == nil, let importTask {
            cancellingJobID = id
            importTask.cancel()
        }
    }
}
