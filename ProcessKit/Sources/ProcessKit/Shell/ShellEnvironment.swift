import Darwin
import Foundation

/// Failures capturing the user's shell environment.
public enum ShellEnvironmentError: Error, Equatable, Sendable {
    /// `posix_spawn` itself failed with the given errno.
    case spawnFailed(errno: Int32)
    /// The shell did not finish within the timeout. Its process group was killed.
    case timedOut
    /// A required pipe or file descriptor could not be created (errno).
    case pipeFailed(errno: Int32)
    /// The sentinel marker never appeared in the output, so nothing could be trusted.
    case sentinelMissing
}

/// Captures the environment of a fresh login+interactive shell, exactly as a new
/// Terminal tab would see it, and caches it for the app's lifetime.
///
/// The whole point of Tether is that spawned commands resolve Homebrew, pyenv, docker,
/// aliases and functions the same way Terminal does. That only holds if we launch the
/// user's real shell with `~/.zprofile` **and** `~/.zshrc` sourced (`-l -i`) and read
/// back the resulting environment before spawning anything.
public actor ShellEnvironment {

    /// A marker printed immediately before `env -0`, used to slice off any noise that
    /// rc files (prompt frameworks, `echo`-happy `.zshrc`s) wrote to stdout first.
    /// The first `env` record is concatenated directly after it, so slicing on this
    /// exact string leaves the payload starting cleanly at the first `KEY=VALUE`.
    static let sentinel = "==TETHER_ENV_SENTINEL_8f3a2c=="

    /// Hard ceiling on the capture. Not optional: an rc file that blocks on input would
    /// otherwise hang the app launch path forever, since there is no TTY to satisfy it.
    private let timeout: TimeInterval

    /// The user's login shell, resolved once at init.
    public let shellPath: String

    private var cached: [String: String]?

    /// - Parameters:
    ///   - shellPath: Override the shell (tests). Defaults to the user's `pw_shell`.
    ///   - timeout: Capture timeout in seconds.
    public init(shellPath: String? = nil, timeout: TimeInterval = 5) {
        self.shellPath = shellPath ?? Self.defaultShellPath()
        self.timeout = timeout
    }

    /// The captured environment, running the shell on first call and caching thereafter.
    public func environment() async throws -> [String: String] {
        if let cached { return cached }
        let captured = try await Self.capture(shell: shellPath, timeout: timeout)
        cached = captured
        return captured
    }

    /// Re-runs the shell and replaces the cache. For when the user changes their config.
    @discardableResult
    public func refresh() async throws -> [String: String] {
        cached = nil
        return try await environment()
    }

    /// The captured `PATH`, split into directories.
    public func pathEntries() async throws -> [String] {
        let env = try await environment()
        guard let path = env["PATH"] else { return [] }
        return path.split(separator: ":").map(String.init)
    }

    /// Resolves `binary` against the captured `PATH`, like the shell's own `which`.
    /// Returns the absolute path of the first executable match, or `nil`.
    ///
    /// An absolute or relative path is returned as-is when it points at an executable.
    public func which(_ binary: String) async -> String? {
        if binary.contains("/") {
            return isExecutable(binary) ? binary : nil
        }
        guard let entries = try? await pathEntries() else { return nil }
        for directory in entries {
            let candidate = directory + "/" + binary
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    private func isExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue && access(path, X_OK) == 0
    }

    // MARK: - Shell resolution

    /// Reads the login shell from the password database, falling back to `/bin/zsh`.
    static func defaultShellPath() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return "/bin/zsh"
    }

    // MARK: - Capture

    /// Runs `<shell> -l -i -c '<sentinel>; env -0'`, captures stdout, and parses it.
    /// Performed on a background queue so the actor's executor is never blocked.
    static func capture(shell: String, timeout: TimeInterval) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let output = try captureRaw(shell: shell, timeout: timeout)
                    continuation.resume(returning: try parse(output, sentinel: sentinel))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The blocking capture: spawn, read stdout to EOF or timeout, reap. Synchronous by
    /// design — the caller runs it off the actor.
    static func captureRaw(shell: String, timeout: TimeInterval) throws -> Data {
        // The command: mark the start of trustworthy output, then dump env NUL-separated.
        let command = "/bin/echo -n '\(sentinel)'; /usr/bin/env -0"
        let argv = [shell, "-l", "-i", "-c", command]
        let envArray = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }

        // Create the pipe and spawn under the shared lock so this fork/exec never races a
        // command spawn (and vice versa) on descriptor inheritance.
        let (pid, readFD): (pid_t, Int32) = try SpawnLock.withLock {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw ShellEnvironmentError.pipeFailed(errno: errno) }
            let readFD = fds[0]
            let writeFD = fds[1]

            var fileActions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&fileActions)
            // Child: stdin from /dev/null, so an rc file that reads input gets EOF at once
            // instead of blocking until the timeout; stdout -> write end; stderr silenced
            // so rc noise never reaches us.
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addclose(&fileActions, readFD)
            posix_spawn_file_actions_addclose(&fileActions, writeFD)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            // New session/group so a hung shell can be killed as a whole on timeout.
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

            defer {
                posix_spawn_file_actions_destroy(&fileActions)
                posix_spawnattr_destroy(&attributes)
            }

            var pid: pid_t = 0
            let spawnResult = withCStringArray(argv) { argvPointer in
                withCStringArray(envArray) { envPointer in
                    posix_spawn(&pid, shell, &fileActions, &attributes, argvPointer, envPointer)
                }
            }
            // Parent never writes; close the write end so read sees EOF at child exit.
            close(writeFD)
            guard spawnResult == 0 else {
                close(readFD)
                throw ShellEnvironmentError.spawnFailed(errno: spawnResult)
            }
            return (pid, readFD)
        }

        // Read stdout to EOF and reap the shell, each on its own thread, and race the
        // shell's exit against the timeout.
        let readHandle = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        let box = DataBox()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.data = (try? readHandle.readToEnd()) ?? Data()
            readDone.signal()
        }
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            reap(pid)
            exited.signal()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            kill(-pid, SIGKILL)
            _ = exited.wait(timeout: .now() + 1)
            _ = readDone.wait(timeout: .now() + 1)
            throw ShellEnvironmentError.timedOut
        }

        // The shell has exited, so its output is complete. EOF normally arrives at the
        // same moment, but a background job started by an rc file inherits stdout and can
        // hold the pipe open indefinitely. Kill what is left of the group so the read
        // finishes. (The group id cannot have been reused while members remain.)
        if readDone.wait(timeout: .now() + 0.5) == .timedOut {
            kill(-pid, SIGKILL)
            guard readDone.wait(timeout: .now() + 1) == .success else {
                throw ShellEnvironmentError.timedOut
            }
        }
        return box.data
    }

    private static func reap(_ pid: pid_t) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }

    // MARK: - Parsing

    /// Parses `env -0` output: slices from the last sentinel, then splits the NUL
    /// -separated `KEY=VALUE` records. Values may themselves contain `=`.
    static func parse(_ data: Data, sentinel: String) throws -> [String: String] {
        let text = String(decoding: data, as: UTF8.self)
        return try parse(text, sentinel: sentinel)
    }

    static func parse(_ text: String, sentinel: String) throws -> [String: String] {
        guard let range = text.range(of: sentinel, options: .backwards) else {
            throw ShellEnvironmentError.sentinelMissing
        }
        let payload = text[range.upperBound...]
        var result: [String: String] = [:]
        for record in payload.split(separator: "\u{0}", omittingEmptySubsequences: true) {
            guard let equals = record.firstIndex(of: "=") else { continue }
            let key = String(record[record.startIndex..<equals])
            let value = String(record[record.index(after: equals)...])
            result[key] = value
        }
        return result
    }
}

/// A tiny reference box so the reader closure can hand `Data` back across the semaphore.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
