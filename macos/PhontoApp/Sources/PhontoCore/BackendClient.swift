import Foundation

/// Independent from AsyncStream cancellation: only natural process exit plus
/// drained stdout/stderr resolves this barrier. Cancellation never kills a writer.
private final class ProcessCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<BackendEvent, BackendFailure>?
    private var waiters: [CheckedContinuation<Result<BackendEvent, BackendFailure>, Never>] = []
    func wait() async -> Result<BackendEvent, BackendFailure> {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome { lock.unlock(); continuation.resume(returning: outcome) }
            else { waiters.append(continuation); lock.unlock() }
        }
    }
    func resolve(_ result: Result<BackendEvent, BackendFailure>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let pending = waiters; waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: result) }
    }
}

private final class ProcessCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stderr = Data()
    private var terminal: BackendEvent?
    private var failure: BackendFailure?
    func appendError(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        // Keep the diagnostic tail, where an unexpected helper failure is reported.
        stderr.append(data)
        if stderr.count > 65536 { stderr.removeFirst(stderr.count - 65536) }
    }
    func reject(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        if failure == nil { failure = BackendFailure(code: "protocol_error", message: message) }
    }
    func receive(_ event: BackendEvent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil else {
            failure = BackendFailure(code: "protocol_error", message: "The helper emitted an event after its terminal response.")
            return false
        }
        if event.type == "progress" { return true }
        terminal = event
        return false
    }
    func result(exit: Int32, command: BackendCommand, arguments: [String]) -> Result<BackendEvent, BackendFailure> {
        lock.lock(); defer { lock.unlock() }
        let diagnostics = stderr.isEmpty ? nil : String(decoding: stderr, as: UTF8.self)
        if let failure {
            return .failure(BackendFailure(code: failure.code, message: failure.message, backupID: failure.backupID,
                                           detail: failure.detail, diagnostics: diagnostics,
                                           detailKey: failure.detailKey, detailArguments: failure.detailArguments))
        }
        if let terminal, terminal.type == "error" {
            guard exit != 0, let code = terminal.code, !code.isEmpty, let message = terminal.message, !message.isEmpty else {
                return .failure(BackendFailure(code: "protocol_error", message: "The helper returned an incomplete error response.", diagnostics: diagnostics))
            }
            return .failure(BackendFailure(code: code, message: message, backupID: terminal.backupID,
                                           detail: terminal.detail, diagnostics: diagnostics,
                                           detailKey: terminal.detailKey, detailArguments: terminal.detailArguments))
        }
        guard exit == 0, let terminal else {
            return .failure(BackendFailure(code: "protocol_error", message: "The helper did not return a valid result (exit code \(exit)).\n\(diagnostics ?? "")", diagnostics: diagnostics))
        }
        do { return .success(try terminal.validated(for: command, arguments: arguments)) }
        catch { return .failure(error as? BackendFailure ?? BackendFailure(code: "protocol_error", message: error.localizedDescription)) }
    }
}

public protocol WallpaperBackend: Sendable {
    func run(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent
}

public extension WallpaperBackend {
    func run(_ arguments: [String], expectedCommand: String) async throws -> BackendEvent {
        try await run(arguments, expectedCommand: expectedCommand, progress: { _ in })
    }
}

public struct BackendClient: WallpaperBackend {
    public let executable: URL
    public init(executable: URL) { self.executable = executable }

    public static func embedded(in bundle: Bundle = .main) -> BackendClient {
        BackendClient(executable: bundle.bundleURL.appendingPathComponent("Contents/Helpers/phonto"))
    }

    public func run(_ arguments: [String], expectedCommand: String,
                    progress: @escaping @Sendable (BackendEvent) async -> Void = { _ in }) async throws -> BackendEvent {
        try Task.checkCancellation() // A request cancelled before launch does no work.
        guard let command = BackendCommand(rawValue: expectedCommand) else {
            throw BackendFailure(code: "protocol_error", message: "Unknown wallpaper command.")
        }
        try command.validateRequest(arguments)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw BackendFailure(code: "helper_missing", message: "Bundled wallpaper helper not found: \(executable.path)")
        }
        let updates = AsyncStream.makeStream(of: BackendEvent.self, bufferingPolicy: .bufferingNewest(32))
        let completion = ProcessCompletion()
        startProcess(arguments, command: command, progress: updates.continuation, completion: completion)
        // Progress is disposable. A cancelled consumer can stop observing it, but
        // the authoritative result remains owned by the process completion barrier.
        for await event in updates.stream { await progress(event) }
        return try await completion.wait().get()
    }

    private func startProcess(_ arguments: [String], command: BackendCommand,
                              progress: AsyncStream<BackendEvent>.Continuation, completion: ProcessCompletion) {
        let executable = self.executable
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            let outPipe = Pipe(), errPipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = FileHandle.nullDevice
            let capture = ProcessCapture(), group = DispatchGroup()
            do { try process.run() }
            catch {
                completion.resolve(.failure(BackendFailure(code: "helper_missing", message: "Could not launch the wallpaper helper: \(error.localizedDescription)")))
                progress.finish()
                return
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var buffer = Data(), invalid = false
                func consume(_ line: Data) {
                    guard !line.isEmpty, !invalid else { return }
                    do {
                        let event = try BackendEvent.decode(line)
                        if capture.receive(event) { progress.yield(event) }
                    } catch { invalid = true; capture.reject(error.localizedDescription) }
                }
                while true {
                    let chunk = outPipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    if invalid { continue } // Drain even when parsing failed or caller cancelled.
                    buffer.append(chunk)
                    if buffer.count > 16 * 1024 * 1024 {
                        invalid = true; capture.reject("The helper response exceeds the size limit."); buffer.removeAll(); continue
                    }
                    while let newline = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline)
                        consume(line)
                    }
                }
                if !buffer.isEmpty { consume(buffer) }
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                while true {
                    let chunk = errPipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    capture.appendError(chunk)
                }
            }
            process.waitUntilExit()
            group.wait()
            completion.resolve(capture.result(exit: process.terminationStatus, command: command, arguments: arguments))
            progress.finish()
        }
    }
}
