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
    func result(exit: Int32) -> Result<BackendEvent, BackendFailure> {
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
        // Command/argument contracts belong to WallpaperBackend.run for every
        // transport. This capture owns only process and stream integrity.
        return .success(terminal)
    }
}

public protocol WallpaperBackend: Sendable {
    /// Transport hook. Callers use run, which validates requests and terminal
    /// results equally for the bundled helper and injected test transports.
    func performRequest(_ arguments: [String], expectedCommand: String,
             progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent
}

/// Process ownership is established at launch. An unrelated child, a stale PID
/// and a write-capable request can never be classified by a process name alone.
final class ReadOnlyChildren: @unchecked Sendable {
    static let shared = ReadOnlyChildren()
    private let lock = NSLock()
    private var running: [Int32: Process] = [:]

    func track(_ process: Process, command: BackendCommand?) {
        guard let command, [.list, .diagnose, .loopAnalysis, .probe, .check].contains(command) else { return }
        lock.withLock { running[process.processIdentifier] = process }
    }

    func remove(_ process: Process) {
        lock.withLock {
            if running[process.processIdentifier] === process { running[process.processIdentifier] = nil }
        }
    }

    func containsLiveProcess(_ pid: Int32) -> Bool {
        lock.withLock { running[pid]?.isRunning == true }
    }
}

private final class PreparationControl: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var closed = false

    func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            try? pipe.fileHandleForWriting.close()
        }
    }
}

public struct BackendClient: WallpaperBackend {
    public let executable: URL
    public init(executable: URL) { self.executable = executable }

    public static func embedded(in bundle: Bundle = .main) -> BackendClient {
        BackendClient(executable: bundle.bundleURL.appendingPathComponent("Contents/Helpers/phonto"))
    }

    public func performRequest(_ arguments: [String], expectedCommand: String,
                    progress: @escaping @Sendable (BackendEvent) async -> Void) async throws -> BackendEvent {
        try Task.checkCancellation() // A request cancelled before launch does no work.
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw BackendFailure(code: "helper_missing", message: "Bundled wallpaper helper not found: \(executable.path)")
        }
        let updates = AsyncStream.makeStream(of: BackendEvent.self, bufferingPolicy: .bufferingNewest(32))
        let completion = ProcessCompletion()
        let command = BackendCommand(rawValue: expectedCommand)
        let verified = arguments.first == command?.executableArgument ? command : nil
        let controlled = verified == .diagnose || verified == .loopAnalysis || verified == .check ||
            (verified == .install && arguments.contains("--expected-variant") && arguments.contains("--source-token"))
        let control = controlled ? PreparationControl() : nil
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            startProcess(arguments, command: verified, control: control, progress: updates.continuation, completion: completion)
            // Always drain and wait, including for cancelled reads. Only a
            // cooperative preparation receives a cancellation request.
            for await event in updates.stream { await progress(event) }
            let outcome = await completion.wait()
            if control != nil && verified != .install && verified != .check { try Task.checkCancellation() }
            return try outcome.get()
        } onCancel: {
            control?.close()
        }
    }

    private func startProcess(_ arguments: [String], command: BackendCommand?, control: PreparationControl?,
                              progress: AsyncStream<BackendEvent>.Continuation, completion: ProcessCompletion) {
        let executable = self.executable
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            let outPipe = Pipe(), errPipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = outPipe
            process.standardError = errPipe
            if let control {
                process.standardInput = control.pipe
                var environment = ProcessInfo.processInfo.environment
                if command == .check { environment["TMPDIR"] = ComparisonSample.temporaryRoot.path }
                let analysis = command == .diagnose || command == .loopAnalysis
                environment[analysis ? "PHONTO_ANALYSIS_CONTROL" : "PHONTO_PREPARATION_CONTROL"] = "stdin-v1"
                process.environment = environment
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            let capture = ProcessCapture(), group = DispatchGroup()
            do { try process.run() }
            catch {
                completion.resolve(.failure(BackendFailure(code: "helper_missing", message: "Could not launch the wallpaper helper: \(error.localizedDescription)")))
                progress.finish()
                return
            }
            ReadOnlyChildren.shared.track(process, command: command)
            defer { ReadOnlyChildren.shared.remove(process); control?.close() }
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
            completion.resolve(capture.result(exit: process.terminationStatus))
            progress.finish()
        }
    }
}
