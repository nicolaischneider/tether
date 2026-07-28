import Foundation
import Testing

@testable import ProcessKit

@Suite("ProcessManager (integration)", .serialized, .timeLimit(.minutes(1)))
struct ProcessManagerTests {

    private func manager() -> ProcessManager {
        // /bin/sh keeps environment capture fast and free of user rc noise; a temp-file
        // registry keeps tests off the real Application Support state.
        let registryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-\(UUID().uuidString).json")
        return ProcessManager(
            shellEnvironment: ShellEnvironment(shellPath: "/bin/sh"),
            registry: RunningRegistry(fileURL: registryURL)
        )
    }

    /// Polls `condition` until true or the timeout elapses.
    private func eventually(
        _ timeout: TimeInterval = 3,
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    @Test("runs a command to completion and captures output + exit code")
    func runToCompletion() async throws {
        let m = manager()
        let def = CommandDefinition(name: "greet", command: "echo hello-manager")
        let id = try await m.start(def)

        let exited = await eventually {
            if case .exited(let code, _) = await m.snapshot()[id] { return code == 0 }
            return false
        }
        #expect(exited)
        #expect(await m.output(for: id).contains { $0.contains("hello-manager") })
    }

    @Test("stopping one process leaves the others running (Phase 5 acceptance)")
    func stopOneLeavesOthers() async throws {
        let m = manager()
        let a = CommandDefinition(name: "a", command: "sleep 5")
        let b = CommandDefinition(name: "b", command: "sleep 5")
        let c = CommandDefinition(name: "c", command: "sleep 5")
        try await m.start(a)
        try await m.start(b)
        try await m.start(c)

        // All three should be running.
        let allRunning = await eventually {
            let snap = await m.snapshot()
            return [a, b, c].allSatisfy { snap[$0.id]?.isActive == true }
        }
        #expect(allRunning)

        await m.stop(a.id)

        let aStopped = await eventually {
            if case .terminated = await m.snapshot()[a.id] { return true }
            return false
        }
        #expect(aStopped)

        // b and c untouched.
        let snap = await m.snapshot()
        #expect(snap[b.id]?.isActive == true)
        #expect(snap[c.id]?.isActive == true)

        await m.stopAll()
    }

    @Test("starting an already-running definition is a no-op")
    func startIsIdempotent() async throws {
        let m = manager()
        let def = CommandDefinition(name: "loop", command: "sleep 5")
        let firstID = try await m.start(def)
        _ = await eventually { await m.snapshot()[def.id]?.isActive == true }

        guard case .running(let firstPID, _) = await m.snapshot()[def.id] else {
            Issue.record("expected running")
            return
        }
        let secondID = try await m.start(def)
        guard case .running(let secondPID, _) = await m.snapshot()[def.id] else {
            Issue.record("expected still running")
            return
        }
        #expect(firstID == secondID)
        #expect(firstPID == secondPID)  // not respawned

        await m.stopAll()
    }

    @Test("restart stops the old instance and starts a new one with a different pid")
    func restartReplaces() async throws {
        let m = manager()
        let def = CommandDefinition(name: "svc", command: "sleep 5")
        try await m.start(def)
        _ = await eventually { await m.snapshot()[def.id]?.isActive == true }
        guard case .running(let oldPID, _) = await m.snapshot()[def.id] else {
            Issue.record("expected running")
            return
        }

        try await m.restart(def.id)
        guard case .running(let newPID, _) = await m.snapshot()[def.id] else {
            Issue.record("expected running after restart")
            return
        }
        #expect(oldPID != newPID)

        await m.stopAll()
    }

    @Test("states() stream publishes updates without polling")
    func stateStream() async throws {
        let m = manager()
        let def = CommandDefinition(name: "quick", command: "echo streamed")
        let stream = await m.states()
        try await m.start(def)

        let sawIt = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await snapshot in stream where snapshot[def.id] != nil {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        #expect(sawIt)

        await m.stopAll()
    }
}
