import Foundation
import Testing
@testable import VibeUsage

struct CLIProcessRunnerTests {
    /// How long the children of the timing tests would run on their own. Those
    /// tests check the outcome itself (the signal that ended the child, a
    /// descendant still alive), which no slow machine can fake, and allow half
    /// of this for the run: a CI machine that stalls for a few seconds (#208)
    /// stays far inside, while a runner that waited for the child, its
    /// descendant or its output would take the full time.
    private static let childSeconds = 30
    private static let promptLimit = Duration.seconds(childSeconds / 2)

    private func run(_ script: String, timeout: TimeInterval = 5) async throws -> CLIProcessRunner.Output {
        try await CLIProcessRunner.run(
            executable: "/bin/sh", arguments: ["-c", script],
            environment: ["PATH": "/usr/bin:/bin"], timeout: timeout
        )
    }

    @Test
    func capturesOutputLargerThanBothPipeBuffersWithoutDeadlocking() async throws {
        let output = try await run("""
        head -c 262144 /dev/zero
        head -c 262144 /dev/zero >&2
        printf 'sync finished'
        """)
        #expect(output.exitCode == 0)
        #expect(!output.timedOut)
        #expect(output.stdout.utf8.count == 262144 + "sync finished".utf8.count)
        #expect(output.stderr.utf8.count == 262144)
    }

    @Test
    func normalBunResolutionOnStderrDoesNotFailSuccessfulSync() async throws {
        let output = try await run("""
        printf 'Resolving dependencies\nSaved lockfile\n' >&2
        printf '同步完成'
        """)
        let result = await SyncEngine().interpret(output)
        guard case .success(let message) = result else {
            Issue.record("Successful exit was treated as a sync failure")
            return
        }
        #expect(message == "同步完成")
    }

    @Test
    func timeoutIsReportedEvenWhenProcessIgnoresTermination() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        // Allow the shell time to install the trap on a busy CI runner.
        // `exec` preserves the ignored SIGTERM disposition in sleep.
        let output = try await run(
            "trap '' TERM; printf 'Resolving dependencies' >&2; exec sleep \(Self.childSeconds)",
            timeout: 5
        )
        #expect(output.timedOut)
        #expect(output.stderr == "Resolving dependencies")
        #expect(output.terminatedBySignal)
        #expect(output.exitCode == SIGKILL)
        #expect(clock.now - start < Self.promptLimit)
        let result = await SyncEngine().interpret(output)
        guard case .failure(.timeout) = result else {
            Issue.record("Deadline was reported as Bun dependency failure")
            return
        }
    }

    @Test
    func descendantKeepingOutputOpenDoesNotDelayCompletion() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        // The background sleep inherits stdout and stderr and holds them open;
        // its pid goes to stderr.
        let output = try await run("sleep \(Self.childSeconds) & printf '%s' $! >&2; printf done")
        let elapsed = clock.now - start
        let descendant = pid_t(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        // The run returned while the descendant still held the output open.
        let descendantAlive = descendant.map { $0 > 1 && kill($0, 0) == 0 } ?? false
        if descendantAlive, let descendant { kill(descendant, SIGKILL) }
        #expect(output.exitCode == 0)
        #expect(output.stdout == "done")
        #expect(descendantAlive)
        #expect(elapsed < Self.promptLimit)
    }

    @Test
    func failureKeepsActualStdoutErrorAlongsideLauncherStderr() async throws {
        let output = try await run("printf 'actual sync error'; printf 'Saved lockfile' >&2; exit 1")
        let result = await SyncEngine().interpret(output)
        guard case .failure(.processFailure(let message)) = result else {
            Issue.record("Nonzero exit was not reported")
            return
        }
        #expect(message.contains("actual sync error"))
        #expect(message.contains("Saved lockfile"))
    }

    @Test
    func invalidExecutableFailsWithoutHanging() async {
        do {
            _ = try await CLIProcessRunner.run(
                executable: "/does-not-exist/vibe-usage", arguments: [],
                environment: [:], timeout: 0.1
            )
            Issue.record("Missing executable unexpectedly succeeded")
        } catch { }
    }

    // MARK: - Cursor sign-in: stdin and streamed stdout

    @Test
    func standardInputReachesTheChildAndEndsWithEOF() async throws {
        let secret = Data(#"{"accessToken":"fake.token.value"}"#.utf8)
        let output = try await CLIProcessRunner.run(
            executable: "/bin/sh", arguments: ["-c", "cat; printf '|eof'"],
            environment: ["PATH": "/usr/bin:/bin"], timeout: 5, standardInput: secret
        )
        #expect(output.exitCode == 0)
        #expect(output.stdout == #"{"accessToken":"fake.token.value"}|eof"#)
    }

    @Test
    func streamedStdoutArrivesLineByLineAndIsNotKept() async throws {
        let lines = LineRecorder()
        let output = try await CLIProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'one\\n'; sleep 0.2; printf 'two\\nthree'"],
            environment: ["PATH": "/usr/bin:/bin"], timeout: 5,
            onStdoutLine: { lines.append($0); return true }
        )
        #expect(output.exitCode == 0)
        #expect(lines.all == ["one", "two", "three"])
        #expect(output.stdout.isEmpty)
    }

    @Test
    func aStreamedLineCanStopTheChild() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let lines = LineRecorder()
        let output = try await CLIProcessRunner.run(
            executable: "/bin/sh",
            // `exec` so stopping the shell ends the sleep too, leaving no orphan on the pipe.
            arguments: ["-c", "printf 'open\\n'; exec sleep \(Self.childSeconds)"],
            environment: ["PATH": "/usr/bin:/bin"], timeout: TimeInterval(Self.childSeconds * 2),
            onStdoutLine: { lines.append($0); return false }
        )
        #expect(!output.timedOut)
        // Stopped, not finished: left alone the sleep exits normally after its time.
        #expect(output.terminatedBySignal)
        #expect(lines.all == ["open"])
        #expect(clock.now - start < Self.promptLimit)
    }
}

private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func append(_ line: String) { lock.withLock { lines.append(line) } }
}
