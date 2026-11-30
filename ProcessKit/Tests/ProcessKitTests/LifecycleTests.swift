import Darwin
import Foundation
import Testing

@testable import ProcessKit

@Suite("Death pipe (integration)", .serialized, .timeLimit(.minutes(1)))
struct DeathPipeTests {

    @Test("closing the write end kills the subtree — the crash/force-quit path (R5)")
    func closingWriteEndKillsTree() async throws {
        let request = SpawnRequest(
            shellPath: "/bin/zsh",
            command: "sleep 60 & echo \"GRANDCHILD:$!\"; wait",
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()],
            interactive: true
        )
        let box = OutputBox()
        let result = try Spawner.spawn(request, deathPipe: true)
        let process = result.process
        let writeFD = try #require(result.deathPipeWriteFD)
        process.start(onOutput: { box.append($0) }, onExit: { _ in })

        var grandchild: pid_t?
        for _ in 0..<200 {
            if let range = box.string.range(of: #"GRANDCHILD:(\d+)"#, options: .regularExpression) {
                grandchild = pid_t(box.string[range].split(separator: ":")[1])
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let gpid = try #require(grandchild)
        #expect(kill(gpid, 0) == 0)

        // We never signal the process ourselves — closing the pipe simulates the app
        // vanishing. The watchdog must take the tree down.
        close(writeFD)

        var died = false
        for _ in 0..<100 {
            if kill(gpid, 0) == -1 && errno == ESRCH { died = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(died, "watchdog did not kill the tree after the write end closed")
    }
}

@Suite("OrphanReaper", .serialized, .timeLimit(.minutes(1)))
struct OrphanReaperTests {

    private func registryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("running-\(UUID().uuidString).json")
    }

    private func write(_ entries: [RegistryEntry], to url: URL) throws {
        try JSONEncoder().encode(entries).write(to: url)
    }

    @Test("a new run's registry replaces the previous run's entries rather than keeping them")
    func registryStartsFresh() async throws {
        let url = registryURL()
        let stale = RegistryEntry(pgid: 4242, startSeconds: 1)
        try write([stale], to: url)

        let registry = RunningRegistry(fileURL: url)
        let fresh = RegistryEntry(pgid: 4343, startSeconds: 2)
        await registry.add(fresh)

        let onDisk = try JSONDecoder().decode([RegistryEntry].self, from: Data(contentsOf: url))
        #expect(onDisk == [fresh])
    }

    @Test("start-time verification distinguishes our process from a recycled pid")
    func startTimeVerification() {
        // Our own process is trivially inspectable.
        let mine = try? #require(OrphanReaper.kernelStartSeconds(of: getpid()))
        #expect(mine != nil)
        if let mine {
            #expect(OrphanReaper.isStillOurs(RegistryEntry(pgid: getpid(), startSeconds: mine)))
            #expect(!OrphanReaper.isStillOurs(
                RegistryEntry(pgid: getpid(), startSeconds: mine &+ 9999)
            ))
        }
    }

    @Test("does not kill a live process whose recorded start time does not match")
    func spareRecycledPID() async throws {
        let process = try Spawner.spawn(SpawnRequest(
            shellPath: "/bin/sh",
            command: "sleep 30",
            environment: ["PATH": "/usr/bin:/bin"],
            interactive: false
        )).process
        try await Task.sleep(nanoseconds: 100_000_000)

        let realStart = try #require(OrphanReaper.kernelStartSeconds(of: process.pid))
        let url = registryURL()
        // Wrong start time — as if this pid had been reused by an unrelated process.
        try write([RegistryEntry(pgid: process.pid, startSeconds: realStart &+ 5000)], to: url)

        let killed = OrphanReaper.reap(fileURL: url)
        #expect(killed.isEmpty)
        #expect(kill(process.pid, 0) == 0, "reaper wrongly killed an unrelated process")

        // Clean up: this test spawned it, so this test reaps it.
        process.terminate(grace: 0)
        var status: Int32 = 0
        while waitpid(process.pid, &status, 0) == -1 && errno == EINTR {}
    }

    @Test("kills a leftover group whose recorded start time matches")
    func reapsOurOwnGroup() async throws {
        let process = try Spawner.spawn(SpawnRequest(
            shellPath: "/bin/sh",
            command: "sleep 30",
            environment: ["PATH": "/usr/bin:/bin"],
            interactive: false
        )).process
        try await Task.sleep(nanoseconds: 100_000_000)

        let realStart = try #require(OrphanReaper.kernelStartSeconds(of: process.pid))
        let url = registryURL()
        try write([RegistryEntry(pgid: process.pid, startSeconds: realStart)], to: url)

        let killed = OrphanReaper.reap(fileURL: url)
        #expect(killed == [process.pid])

        // Confirm the signal actually landed. The process is an unreaped child of this
        // test, so it lingers as a zombie until we waitpid — kill(pid,0) alone can't tell
        // "alive" from "zombie", so reap it and inspect the status directly.
        var status: Int32 = 0
        let reaped = waitpid(process.pid, &status, 0)
        #expect(reaped == process.pid)
        #expect((status & 0x7f) == SIGKILL)

        // The registry file is cleared after a reap.
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
