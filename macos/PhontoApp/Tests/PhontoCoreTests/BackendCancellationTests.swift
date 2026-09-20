import Foundation
import Testing
@testable import PhontoCore

private actor CompletionFlag {
    var finished = false
    func mark() { finished = true }
}

private func fileAppears(_ url: URL) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !FileManager.default.fileExists(atPath: url.path) {
        guard ContinuousClock.now < deadline else { throw BackendFailure(code: "test_timeout", message: "Helper did not start") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test(.timeLimit(.minutes(1))) func cancellationWaitsForHelperExitAndRetainsAuthoritativeOutcome() async throws {
    for mode in ["success", "failure", "malformed"] {
        try await withHelper("""
        shift # The first argument is the explicit backend command.
        touch "$1"
        printf '%s\\n' '{"version":1,"type":"progress","stage":"committing"}'
        while [ ! -f "$2" ]; do sleep 0.01; done
        if [ "$4" = failure ]; then
          printf '%s\\n' '{"version":1,"type":"error","code":"encoding_failed","message":"fixture failure"}'
        else
          printf '%s\\n' '{"version":1,"type":"result","command":"install","status":"imported","asset_id":"a"}'
        fi
        if [ "$4" = malformed ]; then printf 'invalid\\n'; fi
        touch "$3"
        if [ "$4" = failure ]; then exit 1; fi
        """) { client in
            let directory = client.executable.deletingLastPathComponent()
            let started = directory.appendingPathComponent("started"), release = directory.appendingPathComponent("release"), exited = directory.appendingPathComponent("exited")
            let completed = CompletionFlag()
            let task = Task {
                let result: Result<BackendEvent, Error>
                do { result = .success(try await client.run([BackendCommand.install.executableArgument, started.path, release.path, exited.path, mode], expectedCommand: "install")) }
                catch { result = .failure(error) }
                await completed.mark()
                return result
            }
            // Always unblock the helper even when a test assertion fails.
            defer { try? Data().write(to: release) }
            try await fileAppears(started)
            task.cancel()
            try await Task.sleep(for: .milliseconds(100))
            #expect(await completed.finished == false)
            #expect(!FileManager.default.fileExists(atPath: exited.path))
            try Data().write(to: release)
            let outcome = await task.value
            #expect(FileManager.default.fileExists(atPath: exited.path))
            switch outcome {
            case .success(let result): #expect(mode == "success" && result.status == "imported")
            case .failure(let error):
                #expect((error as? BackendFailure)?.code == (mode == "failure" ? "encoding_failed" : "protocol_error"))
                #expect(mode != "success")
            }
        }
    }
}

@Test func mismatchedCommandCannotLaunchHelper() async throws {
    try await withHelper("touch \"$(dirname \"$0\")/unexpected-launch\"") { client in
        do {
            _ = try await client.run([BackendCommand.remove.executableArgument, "id"], expectedCommand: "install")
            Issue.record("Mismatched command accepted")
        } catch let error as BackendFailure { #expect(error.code == "protocol_error") }
        #expect(!FileManager.default.fileExists(atPath: client.executable.deletingLastPathComponent().appendingPathComponent("unexpected-launch").path))
    }
}
