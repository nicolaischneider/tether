import Darwin
import Foundation

/// Errors from the spawn layer.
public enum SpawnError: Error, Equatable, Sendable {
    case ptyFailed(errno: Int32)
    case spawnFailed(errno: Int32)
    case pipeFailed(errno: Int32)
}

/// How a process ended.
public enum ProcessExitStatus: Equatable, Sendable {
    /// Ran to completion with this exit code.
    case exited(code: Int32)
    /// Killed by a signal (e.g. `SIGTERM`/`SIGKILL` from `terminate()`).
    case terminated(signal: Int32)

    /// Decodes a raw `waitpid` status word. The `wait` macros are C and not imported
    /// into Swift, so the bit-twiddling is spelled out here.
    static func decode(_ status: Int32) -> ProcessExitStatus {
        let lowByte = status & 0x7f
        if lowByte == 0 {
            return .exited(code: (status >> 8) & 0xff)
        }
        return .terminated(signal: lowByte)
    }
}

/// A live child process running under a PTY, in its own session/process group.
///
/// **Concurrency:** this type is *not* an actor and holds no internal lock. It is
/// `@unchecked Sendable` because its callbacks are delivered on a private serial queue
/// and its stored fds are immutable after `init`. Configure it via `start(...)` exactly
/// once, from the owning actor, before the process can produce output. External
/// synchronisation (the `ProcessManager` actor) owns the instance.
public final class SpawnedProcess: @unchecked Sendable {

    /// The child pid. After `POSIX_SPAWN_SETSID` the process-group id equals the pid,
    /// so `-pid` addresses the whole tree.
    public let pid: pid_t

    /// The process-group id — equal to `pid` thanks to `SETSID`. Signalling `-pgid`
    /// reaches every descendant, which is what makes "kill the whole tree" work.
    public var pgid: pid_t { pid }

    /// When the process was spawned.
    public let startTime: Date

    /// The PTY master. Output is read from here; closed on EOF.
    private let masterFD: Int32

    /// Serial queue on which output and exit callbacks are delivered. Internal so the
    /// owning actor (and tests) can schedule work in the same ordering domain.
    let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var onOutput: (@Sendable (Data) -> Void)?
    private var onExit: (@Sendable (ProcessExitStatus) -> Void)?
    private var didReportExit = false

    init(pid: pid_t, masterFD: Int32, startTime: Date) {
        self.pid = pid
        self.masterFD = masterFD
        self.startTime = startTime
        self.queue = DispatchQueue(label: "com.nicolaischneider.Tether.process.\(pid)")
    }

    /// Begins streaming output and watching for exit. Call once.
    /// - Parameters:
    ///   - onOutput: raw PTY bytes as they arrive, on the private queue.
    ///   - onExit: the decoded exit status, once, on the private queue.
    func start(
        onOutput: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (ProcessExitStatus) -> Void
    ) {
        self.onOutput = onOutput
        self.onExit = onExit

        let readSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.drain()
        }
        readSource.setCancelHandler { [masterFD] in
            close(masterFD)
        }
        self.readSource = readSource
        readSource.resume()

        let exitSource = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: queue
        )
        exitSource.setEventHandler { [weak self] in
            self?.handleExit()
        }
        self.exitSource = exitSource
        exitSource.resume()
    }

    /// Reads everything currently available on the master. On EOF cancels the source,
    /// which closes the fd.
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                read(masterFD, raw.baseAddress, raw.count)
            }
            if count > 0 {
                onOutput?(Data(buffer[0..<count]))
            } else if count == 0 {
                readSource?.cancel()
                return
            } else {
                // EAGAIN: nothing more for now. EINTR: retry. Anything else: give up.
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                readSource?.cancel()
                return
            }
        }
    }

    private func handleExit() {
        guard !didReportExit else { return }
        didReportExit = true
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        // Drain any last buffered output before announcing the exit.
        drain()
        onExit?(ProcessExitStatus.decode(status))
        exitSource?.cancel()
    }

    /// Graceful stop of the whole tree: `SIGTERM` now, `SIGKILL` after `grace` if it is
    /// still alive. The negative pgid reaches every descendant.
    public func terminate(grace: TimeInterval = 5) {
        kill(-pgid, SIGTERM)
        let pgid = self.pgid
        queue.asyncAfter(deadline: .now() + grace) {
            // Harmless if the group is already gone (ESRCH).
            kill(-pgid, SIGKILL)
        }
    }

    /// Sends a signal to the whole process group immediately.
    public func signalGroup(_ signal: Int32) {
        kill(-pgid, signal)
    }
}
