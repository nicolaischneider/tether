import Foundation
import Testing

@testable import ProcessKit

@Suite("ShellEnvironment parsing")
struct ShellEnvironmentParsingTests {
    let sentinel = ShellEnvironment.sentinel

    @Test("parses NUL-separated KEY=VALUE records")
    func parsesNulSeparated() throws {
        let raw = sentinel + "PATH=/usr/bin:/bin\u{0}HOME=/Users/x\u{0}SHELL=/bin/zsh\u{0}"
        let env = try ShellEnvironment.parse(raw, sentinel: sentinel)
        #expect(env["PATH"] == "/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/x")
        #expect(env["SHELL"] == "/bin/zsh")
        #expect(env.count == 3)
    }

    @Test("keeps '=' inside values — only the first '=' splits")
    func valuesWithEquals() throws {
        let raw = sentinel + "LS_COLORS=di=1;34:ln=35\u{0}EQ==a=b\u{0}"
        let env = try ShellEnvironment.parse(raw, sentinel: sentinel)
        #expect(env["LS_COLORS"] == "di=1;34:ln=35")
        #expect(env["EQ"] == "=a=b")
    }

    @Test("discards garbage printed before the sentinel")
    func stripsLeadingGarbage() throws {
        let raw = "welcome to my shell\nnvm loaded 🚀\n" + sentinel + "PATH=/opt/bin\u{0}"
        let env = try ShellEnvironment.parse(raw, sentinel: sentinel)
        #expect(env == ["PATH": "/opt/bin"])
    }

    @Test("uses the last sentinel if the marker text appears earlier as noise")
    func usesLastSentinel() throws {
        let raw = "echo \(sentinel) oops\n" + sentinel + "HOME=/Users/z\u{0}"
        let env = try ShellEnvironment.parse(raw, sentinel: sentinel)
        #expect(env == ["HOME": "/Users/z"])
    }

    @Test("throws when the sentinel is absent")
    func missingSentinel() {
        #expect(throws: ShellEnvironmentError.sentinelMissing) {
            try ShellEnvironment.parse("PATH=/usr/bin\u{0}", sentinel: sentinel)
        }
    }

    @Test("ignores empty records and records without '='")
    func ignoresMalformed() throws {
        let raw = sentinel + "A=1\u{0}\u{0}justtext\u{0}B=2\u{0}"
        let env = try ShellEnvironment.parse(raw, sentinel: sentinel)
        #expect(env == ["A": "1", "B": "2"])
    }
}

@Suite("ShellEnvironment capture (integration)", .serialized)
struct ShellEnvironmentCaptureTests {

    @Test("captures a real login+interactive shell environment with PATH")
    func capturesRealEnvironment() async throws {
        let shell = ShellEnvironment()
        let env = try await shell.environment()
        #expect(!env.isEmpty)
        let path = try #require(env["PATH"])
        #expect(!path.isEmpty)
        // HOME is set by launchd for any login shell.
        #expect(env["HOME"] != nil)
    }

    @Test("caches — a second call returns the same result without respawning")
    func cachesResult() async throws {
        let shell = ShellEnvironment()
        let first = try await shell.environment()
        let second = try await shell.environment()
        #expect(first == second)
    }

    @Test("which resolves a known binary against the captured PATH")
    func whichResolves() async throws {
        let shell = ShellEnvironment()
        let ls = await shell.which("ls")
        #expect(ls != nil)
        // An absolute path to a real executable is returned as-is.
        #expect(await shell.which("/bin/ls") == "/bin/ls")
        // Nonsense resolves to nil.
        #expect(await shell.which("definitely-not-a-real-binary-xyz") == nil)
    }

    @Test("times out on a shell that blocks, rather than hanging")
    func timesOut() async throws {
        // A fake "shell" that ignores its args and blocks forever, so the capture must
        // rely on its timeout. A temp script sleeping is deterministic regardless of what
        // stdin happens to be.
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("hang-\(UUID().uuidString).sh")
        try "#!/bin/sh\nexec sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }

        let shell = ShellEnvironment(shellPath: script.path, timeout: 0.5)
        await #expect(throws: ShellEnvironmentError.timedOut) {
            _ = try await shell.environment()
        }
    }

    @Test("finishes once the shell exits, even if an rc-file job still holds stdout open")
    func lingeringBackgroundJob() async throws {
        // A fake "shell" that leaves a background job holding its stdout, then runs the
        // capture command and exits. The pipe never reaches EOF on its own.
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("linger-\(UUID().uuidString).sh")
        try "#!/bin/sh\nsleep 30 &\nexec /bin/sh -c \"$4\"\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }

        let started = Date()
        let shell = ShellEnvironment(shellPath: script.path, timeout: 3)
        let env = try await shell.environment()
        #expect(env["PATH"] != nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
