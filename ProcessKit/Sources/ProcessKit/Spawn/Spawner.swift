import Darwin
import Foundation

/// Everything needed to launch one command.
public struct SpawnRequest: Sendable {
    /// Absolute path to the shell binary (from `ShellEnvironment.shellPath`).
    public var shellPath: String
    /// The command line the user wants to run, handed to the shell via `-c`.
    public var command: String
    /// The environment to run under — normally the captured login-shell environment.
    public var environment: [String: String]
    /// Working directory, or `nil` to inherit the app's. (`ProcessManager` defaults it to
    /// `$HOME`, as a fresh Terminal tab would.)
    public var workingDirectory: String?
    /// Login shell always (`-l`); interactive (`-i`) too when true, so `~/.zshrc`'s
    /// aliases and functions resolve. Defaults to true per the project's core promise.
    public var interactive: Bool

    public init(
        shellPath: String,
        command: String,
        environment: [String: String],
        workingDirectory: String? = nil,
        interactive: Bool = true
    ) {
        self.shellPath = shellPath
        self.command = command
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.interactive = interactive
    }
}

/// The outcome of a spawn.
public struct SpawnResult: Sendable {
    public let process: SpawnedProcess
    /// The death pipe's write end if one was requested; the caller must hold it open for
    /// the process's lifetime and `close` it on exit (or let a crash close it). `nil`
    /// when no death pipe was requested.
    public let deathPipeWriteFD: Int32?
}

/// Launches a `SpawnRequest` as a `SpawnedProcess`.
///
/// Uses `posix_spawn` directly, never `Foundation.Process`: only the raw API can set a
/// new session/process group (`POSIX_SPAWN_SETSID`), which the whole "kill the tree"
/// design depends on. The descriptor-setup-and-spawn is done under `SpawnLock` so
/// concurrent spawns never inherit each other's half-initialised descriptors.
public enum Spawner {

    /// - Parameter deathPipe: when true, allocates a death pipe, installs its read end in
    ///   the child, and prepends the watchdog. The returned `deathPipeWriteFD` is the end
    ///   the caller keeps open.
    public static func spawn(_ request: SpawnRequest, deathPipe: Bool = false) throws -> SpawnResult {
        try SpawnLock.withLock {
            try spawnLocked(request, deathPipe: deathPipe)
        }
    }

    /// The body of `spawn`, run while holding `SpawnLock`.
    private static func spawnLocked(_ request: SpawnRequest, deathPipe useDeathPipe: Bool) throws -> SpawnResult {
        let death = useDeathPipe ? try DeathPipe() : nil
        let pty = try PTY()

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        // The child's stdio is the PTY slave.
        posix_spawn_file_actions_adddup2(&fileActions, pty.slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, pty.slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, pty.slave, STDERR_FILENO)
        if let death {
            posix_spawn_file_actions_adddup2(&fileActions, death.readFD, DeathPipe.childFD)
            // Close the original read-end fd number in the child (unless dup2 already put
            // it exactly on childFD — closing that would remove the end we just installed).
            // The read end is not close-on-exec, so this explicit close is what drops it.
            if death.readFD != DeathPipe.childFD {
                posix_spawn_file_actions_addclose(&fileActions, death.readFD)
            }
        }
        // The master and slave are close-on-exec, so they close themselves at exec — no
        // `addclose` here, which would otherwise risk closing a target fd (0/1/2 or
        // `DeathPipe.childFD`) if master/slave had been allocated at that number.

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        // Reset every signal to its default disposition and clear the signal mask in the
        // child. Without this the child inherits our dispositions — and a host process
        // (the app, or the test runner) that ignores or blocks SIGTERM would make the
        // spawned command ignore it too, so `terminate()`'s SIGTERM would silently do
        // nothing and only the SIGKILL escalation would work. A fresh terminal child
        // starts with default signals; so must ours.
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        // New session + process group (pgid == pid, so -pid reaches the whole tree),
        // plus the signal-default and signal-mask resets configured above.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))

        defer {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attributes)
        }

        let command = Self.finalCommand(request, deathPipeChildFD: death == nil ? nil : DeathPipe.childFD)
        let argv = request.interactive
            ? [request.shellPath, "-l", "-i", "-c", command]
            : [request.shellPath, "-l", "-c", command]

        var environment = request.environment
        // Give programs a terminal type so colour/formatting logic behaves.
        environment["TERM"] = "xterm-256color"
        let envArray = environment.map { "\($0.key)=\($0.value)" }

        var pid: pid_t = 0
        let result = withCStringArray(argv) { argvPointer in
            withCStringArray(envArray) { envPointer in
                posix_spawn(&pid, request.shellPath, &fileActions, &attributes, argvPointer, envPointer)
            }
        }

        // Parent must close the slave, or it never sees EOF on the master when the child
        // exits. It also drops its copy of the death-pipe read end so only the child
        // holds it (EOF semantics depend on this).
        close(pty.slave)
        if let death { close(death.readFD) }

        guard result == 0 else {
            close(pty.master)
            if let death { close(death.writeFD) }
            throw SpawnError.spawnFailed(errno: result)
        }

        pty.makeMasterNonBlocking()
        let process = SpawnedProcess(pid: pid, masterFD: pty.master, startTime: Date())
        return SpawnResult(process: process, deathPipeWriteFD: death?.writeFD)
    }

    /// Builds the string handed to the shell's `-c`, as newline-separated statements:
    ///
    /// 1. `set +m` disables job control. With an interactive shell (`-i`) job control is
    ///    on by default, which would put a backgrounded job in its *own* process group —
    ///    and then `kill(-pgid)` would miss it, leaking the subtree. Disabling it keeps
    ///    every descendant in the one process group so `-pgid` reaches them all.
    /// 2. The optional death-pipe watchdog, backgrounded. `$$` in a subshell is still the
    ///    main shell's pid (== pgid after SETSID), so `kill -TERM -$$` fells the group.
    /// 3. The user command, with an optional `cd` first (safe: we are already in a shell,
    ///    and `posix_spawn` has no cwd attribute on macOS).
    private static func finalCommand(_ request: SpawnRequest, deathPipeChildFD: Int32?) -> String {
        var statements = ["set +m 2>/dev/null"]
        if let fd = deathPipeChildFD {
            // `<&fd` (POSIX) rather than `read -u fd` (a bash/zsh-only extension that
            // errors out in /bin/sh, which would make the watchdog fire immediately).
            statements.append(
                "( while read -r _ <&\(fd) 2>/dev/null; do :; done; kill -TERM -$$ ) &"
            )
        }
        if let directory = request.workingDirectory, !directory.isEmpty {
            statements.append("cd \(shellQuote(directory)) && \(request.command)")
        } else {
            statements.append(request.command)
        }
        return statements.joined(separator: "\n")
    }

    /// Wraps a string in single quotes for safe shell interpolation, escaping any
    /// embedded single quotes.
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
