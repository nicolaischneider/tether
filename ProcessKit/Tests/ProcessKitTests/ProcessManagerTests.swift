import Foundation
import Testing

@testable import ProcessKit

@Suite("ProcessManager (integration)", .serialized, .timeLimit(.minutes(1)))
struct ProcessManagerTests {

    private func manager(shellPath: String = "/bin/sh") -> ProcessManager {
        managerAndRegistry(shellPath: shellPath).manager
    }

    private func managerAndRegistry(
        shellPath: String = "/bin/sh"
    ) -> (manager: ProcessManager, registry: RunningRegistry) {
        // /bin/sh keeps environment capture fast and free of user rc noise; a temp-file
        // registry keeps tests off the real Application Support state.
        let registryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-\(UUID().uuidString).json")
        let registry = RunningRegistry(fileURL: registryURL)
        let manager = ProcessManager(
            shellEnvironment: ShellEnvironment(shellPath: shellPath),
            registry: registry
        )
        return (manager, registry)
    }

    /// A stand-in "shell" that waits briefly before behaving as /bin/sh, so the window in
    /// which a launch is waiting on environment capture is wide enough to hit.
    private func slowShell() throws -> String {
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("slow-sh-\(UUID().uuidString).sh")
        try "#!/bin/sh\nsleep 0.3\nexec /bin/sh \"$@\"\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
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

    @Test("concurrent starts of one definition spawn it only once")
    func concurrentStartSpawnsOnce() async throws {
        let (m, registry) = managerAndRegistry(shellPath: try slowShell())
        let def = CommandDefinition(name: "once", command: "sleep 5")

        async let first = m.start(def)
        async let second = m.start(def)
        _ = try await (first, second)

        #expect(await registry.all().count == 1)
        #expect(await m.snapshot()[def.id]?.isActive == true)

        await m.stopAll()
    }

    @Test("a launch failure stays visible in later snapshots")
    func failureIsRetained() async throws {
        let m = manager(shellPath: "/nonexistent/shell")
        let def = CommandDefinition(name: "broken", command: "true")
        await #expect(throws: ProcessManagerError.self) {
            try await m.start(def)
        }
        guard case .failed = await m.snapshot()[def.id] else {
            Issue.record("expected .failed, got \(String(describing: await m.snapshot()[def.id]))")
            return
        }
    }

    @Test("stopping a launch still waiting on the environment cancels it")
    func stopCancelsPendingStart() async throws {
        let (m, registry) = managerAndRegistry(shellPath: try slowShell())
        let def = CommandDefinition(name: "cancel-me", command: "sleep 5")

        let launch = Task { try await m.start(def) }
        let sawStarting = await eventually { await m.snapshot()[def.id] == .starting }
        #expect(sawStarting)
        await m.stop(def.id)
        _ = try await launch.value

        #expect(await m.snapshot()[def.id] == nil)
        #expect(await registry.all().isEmpty)
    }

    @Test("stopAll escalates to SIGKILL for a tree that ignores SIGTERM, and waits for it")
    func stopAllEscalates() async throws {
        let m = manager()
        let def = CommandDefinition(name: "stubborn", command: "trap '' TERM; echo ready; sleep 5")
        try await m.start(def)
        let ready = await eventually { await m.output(for: def.id).contains("ready") }
        #expect(ready)

        // stopAll itself must wait for the exit, so the state is final when it returns.
        await m.stopAll(grace: 0.2)

        guard case .terminated(let signal, _) = await m.snapshot()[def.id] else {
            Issue.record("expected .terminated, got \(String(describing: await m.snapshot()[def.id]))")
            return
        }
        #expect(signal == SIGKILL)
    }

    @Test("restart can run an edited definition")
    func restartUsesUpdatedDefinition() async throws {
        let m = manager()
        let def = CommandDefinition(name: "svc", command: "sleep 5")
        try await m.start(def)
        _ = await eventually { await m.snapshot()[def.id]?.isActive == true }

        var edited = def
        edited.command = "echo edited-command; sleep 5"
        try await m.restart(def.id, using: edited)

        let sawNew = await eventually { await m.output(for: def.id).contains("edited-command") }
        #expect(sawNew)

        await m.stopAll()
    }

    @Test("commands run in the home directory by default, like a fresh Terminal tab")
    func defaultsToHomeDirectory() async throws {
        let m = manager()
        let def = CommandDefinition(name: "where", command: "pwd")
        try await m.start(def)
        _ = await eventually {
            if case .exited = await m.snapshot()[def.id] { return true }
            return false
        }
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        #expect(await m.output(for: def.id).contains(home))
    }

    @Test("working directory resolution: empty means home, tilde is expanded")
    func workingDirectoryResolution() {
        #expect(ProcessManager.resolveWorkingDirectory(nil, home: "/h") == "/h")
        #expect(ProcessManager.resolveWorkingDirectory("", home: "/h") == "/h")
        #expect(ProcessManager.resolveWorkingDirectory("/tmp", home: "/h") == "/tmp")
        #expect(ProcessManager.resolveWorkingDirectory("~/code", home: "/h")
            == NSHomeDirectory() + "/code")
    }
}
