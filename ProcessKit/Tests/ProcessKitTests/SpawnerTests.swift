import Darwin
import Foundation
import Testing

@testable import ProcessKit

/// Collects PTY output across the private queue in a thread-safe way.
final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var string: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

@Suite("Spawner (integration)", .serialized, .timeLimit(.minutes(1)))
struct SpawnerTests {

    /// A request using `/bin/sh` and a minimal env — fast and free of rc-file noise.
    private func request(_ command: String, interactive: Bool = false) -> SpawnRequest {
        SpawnRequest(
            shellPath: "/bin/sh",
            command: command,
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()],
            interactive: interactive
        )
    }

    /// Spawns and waits for natural exit, returning captured output and status.
    private func run(_ req: SpawnRequest) async throws -> (output: String, status: ProcessExitStatus) {
        let box = OutputBox()
        let process = try Spawner.spawn(req).process
        let status = await withCheckedContinuation { continuation in
            process.start(
                onOutput: { box.append($0) },
                onExit: { continuation.resume(returning: $0) }
            )
        }
        return (box.string, status)
    }

    @Test("echo hello is captured, exit code 0")
    func echoHello() async throws {
        let (output, status) = try await run(request("echo hello"))
        #expect(output.contains("hello"))
        #expect(status == .exited(code: 0))
    }

    @Test("exit 3 reports code 3")
    func exitCode() async throws {
        let (_, status) = try await run(request("exit 3"))
        #expect(status == .exited(code: 3))
    }

    @Test("output without a trailing newline is not lost")
    func noTrailingNewline() async throws {
        let (output, status) = try await run(request("printf 'no-newline-here'"))
        #expect(output.contains("no-newline-here"))
        #expect(status == .exited(code: 0))
    }

    @Test("terminate() kills a sleep within the grace period, via SIGTERM")
    func terminateSleep() async throws {
        let box = OutputBox()
        let process = try Spawner.spawn(request("sleep 30")).process
        let status = await withCheckedContinuation { continuation in
            process.start(
                onOutput: { box.append($0) },
                onExit: { continuation.resume(returning: $0) }
            )
            // Let the shell reach `sleep` before signalling. terminate() is always
            // user-driven and long after spawn in practice, so this mirrors reality
            // (and avoids the pre-exec window where an instant SIGTERM can be lost).
            process.queue.asyncAfter(deadline: .now() + 0.15) {
                process.terminate(grace: 3)
            }
        }
        // SIGTERM (15) fells the sleep before the SIGKILL escalation is needed.
        #expect(status == .terminated(signal: SIGTERM))
    }

    @Test("terminating an interactive shell kills its backgrounded grandchild (R4)")
    func killsGrandchild() async throws {
        // zsh -i turns job control ON; `set +m` (injected by the Spawner) keeps the
        // backgrounded sleep in the shell's own process group so -pgid reaches it.
        let req = SpawnRequest(
            shellPath: "/bin/zsh",
            command: "sleep 60 & echo \"GRANDCHILD:$!\"; wait",
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()],
            interactive: true
        )
        let box = OutputBox()
        let process = try Spawner.spawn(req).process
        process.start(onOutput: { box.append($0) }, onExit: { _ in })

        // Wait for the grandchild pid to appear in output.
        var grandchild: pid_t?
        for _ in 0..<200 {
            if let match = box.string.range(of: #"GRANDCHILD:(\d+)"#, options: .regularExpression) {
                let digits = box.string[match].split(separator: ":")[1]
                grandchild = pid_t(digits)
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let gpid = try #require(grandchild, "never saw the grandchild pid")
        #expect(kill(gpid, 0) == 0, "grandchild should be alive before terminate")

        process.terminate(grace: 1)

        // Give the signal time to propagate.
        var died = false
        for _ in 0..<200 {
            if kill(gpid, 0) == -1 && errno == ESRCH { died = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(died, "grandchild survived termination of the shell")
    }
}
