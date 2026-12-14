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
        for mode in ["raw", "typed", "unknown"] {
            do {
                let arguments = [BackendCommand.remove.executableArgument, "id"]
                if mode == "typed" { _ = try await client.run(arguments, command: .install) }
                else { _ = try await client.run(arguments, expectedCommand: mode == "raw" ? "install" : "unknown") }
                Issue.record("An invalid command was accepted")
            } catch let error as BackendFailure { #expect(error.code == "protocol_error") }
        }
        #expect(!FileManager.default.fileExists(atPath: client.executable.deletingLastPathComponent().appendingPathComponent("unexpected-launch").path))
    }
}

@Test(.timeLimit(.minutes(1))) func onlyAnalysisReceivesCooperativeCancellationAndStillDrains() async throws {
    for command in [BackendCommand.diagnose, .loopAnalysis] {
        try await withHelper("""
        test "$PHONTO_ANALYSIS_CONTROL" = "stdin-v1" || exit 1
        echo "$$" > "$2"
        read -r unused || true
        touch "$3"
        printf '%s\\n' '{"version":1,"type":"error","code":"invalid_input","message":"Cancelled"}'
        exit 1
        """) { client in
            let root = client.executable.deletingLastPathComponent()
            let start = root.appendingPathComponent("analysis-started")
            let done = root.appendingPathComponent("analysis-drained")
            let task = Task {
                try await client.run([command.executableArgument, start.path, done.path], command: command)
            }
            defer { task.cancel() }
            try await fileAppears(start)
            try await Task.sleep(for: .milliseconds(30))
            let value = try String(contentsOf: start, encoding: .utf8)
            let pid = try #require(Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)))
            #expect(ReadOnlyChildren.shared.containsLiveProcess(pid))
            #expect(!FileManager.default.fileExists(atPath: done.path))
            task.cancel()
            do { _ = try await task.value; Issue.record("Cancelled analysis returned success") }
            catch is CancellationError {}
            #expect(FileManager.default.fileExists(atPath: done.path))
            #expect(!ReadOnlyChildren.shared.containsLiveProcess(pid))
        }
    }
}

@Test(.timeLimit(.minutes(1))) func cancelledPinnedImportReturnsTheRealTerminalStatusOnEitherSideOfAdmission() async throws {
    for accepted in [true, false] {
        try await withHelper("""
        test "$PHONTO_PREPARATION_CONTROL" = "stdin-v1" || exit 1
        touch "$2"
        read -r unused || true
        touch "$3"
        if [ "$4" = "yes" ]; then
          printf '%s\\n' '{"version":1,"type":"result","command":"install","status":"imported","asset_id":"abc"}'
        else
          printf '%s\\n' '{"version":1,"type":"error","code":"cancelled","message":"Cancelled before commit"}'
          exit 1
        fi
        """) { client in
            let dir = client.executable.deletingLastPathComponent()
            let started = dir.appendingPathComponent("started")
            let ended = dir.appendingPathComponent("ended")
            let work = Task {
                try await client.run([BackendCommand.install.executableArgument, started.path, ended.path, accepted ? "yes" : "no",
                                      "--expected-variant", "abc", "--source-token", "fixture"], command: .install)
            }
            try await fileAppears(started)
            work.cancel()
            do {
                let value = try await work.value
                #expect(accepted && value.status == "imported")
            } catch let failure as BackendFailure { #expect(!accepted && failure.code == "cancelled") }
            #expect(FileManager.default.fileExists(atPath: ended.path))
        }
    }
}
