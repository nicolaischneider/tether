import Darwin
import Foundation

/// Failures from the manager layer.
public enum ProcessManagerError: Error, Sendable {
    case shellEnvironmentUnavailable
    case spawnFailed(SpawnError)
    case unknownProcess(UUID)
}

/// Owns the live state of every managed process.
///
/// An `actor`: all mutable state (the process table, observers) is touched only here, so
/// there are no data races. Process I/O never blocks the actor — output is read on each
/// `SpawnedProcess`'s own serial queue into a thread-safe `OutputBuffer`, and exit events
/// hop back onto the actor asynchronously. State changes are broadcast through
/// `AsyncStream`s so SwiftUI updates without polling.
///
/// Processes are keyed by their `CommandDefinition.id`: one live instance per definition.
public actor ProcessManager {

    private let shellEnvironment: ShellEnvironment
    private let registry: RunningRegistry
    private var processes: [UUID: ManagedProcess] = [:]
    private var observers: [UUID: AsyncStream<[UUID: ProcessState]>.Continuation] = [:]

    public init(shellEnvironment: ShellEnvironment = ShellEnvironment()) {
        self.shellEnvironment = shellEnvironment
        self.registry = RunningRegistry()
    }

    /// Test seam: inject a registry backed by a temp file so tests never touch the real
    /// Application Support state.
    init(shellEnvironment: ShellEnvironment, registry: RunningRegistry) {
        self.shellEnvironment = shellEnvironment
        self.registry = registry
    }

    /// Kills any process groups left running by a previous launch that crashed or was
    /// force-quit before its death pipes could fire. Call once at app start, before
    /// spawning anything. Returns the number of groups reaped.
    @discardableResult
    public static func reapOrphansFromPreviousRun() -> Int {
        OrphanReaper.reap().count
    }

    // MARK: - Public surface

    /// Starts a definition. Starting one that is already active is a no-op (the UI offers
    /// an explicit restart). Returns the definition id, which keys `stop`/`restart`/etc.
    @discardableResult
    public func start(_ definition: CommandDefinition) async throws -> UUID {
        if let existing = processes[definition.id], existing.state.isActive {
            return definition.id
        }

        setState(.starting, for: definition.id, definition: definition)

        let environment: [String: String]
        do {
            environment = try await shellEnvironment.environment()
        } catch {
            finishState(.failed("Could not read shell environment: \(error)"), for: definition.id)
            throw ProcessManagerError.shellEnvironmentUnavailable
        }

        var merged = environment
        for (key, value) in definition.environment { merged[key] = value }

        let request = SpawnRequest(
            shellPath: shellEnvironment.shellPath,
            command: definition.command,
            environment: merged,
            workingDirectory: definition.workingDirectory,
            interactive: definition.useInteractiveShell
        )

        // The death pipe (created inside the Spawner under the spawn lock) is our
        // crash/force-quit safety net: we keep its write end so that its closure — clean
        // or via a crash — triggers the child's watchdog.
        let result: SpawnResult
        do {
            result = try Spawner.spawn(request, deathPipe: true)
        } catch let error as SpawnError {
            finishState(.failed("Failed to launch: \(error)"), for: definition.id)
            throw ProcessManagerError.spawnFailed(error)
        }
        let spawned = result.process

        // Record the group so a later launch can reap it if we die uncleanly.
        if let startSeconds = OrphanReaper.kernelStartSeconds(of: spawned.pid) {
            await registry.add(RegistryEntry(pgid: spawned.pid, startSeconds: startSeconds))
        }

        let output = OutputBuffer(capacity: definition.logLineLimit)
        let managed = ManagedProcess(
            definition: definition,
            process: spawned,
            output: output,
            deathPipeWriteFD: result.deathPipeWriteFD ?? -1,
            state: .running(pid: spawned.pid, since: spawned.startTime)
        )
        processes[definition.id] = managed
        publish()

        // Output is delivered on the process's private queue; exit hops onto the actor.
        spawned.start(
            onOutput: { data in output.ingest(data) },
            onExit: { [weak self] status in
                Task { await self?.handleExit(instance: managed, status: status) }
            }
        )
        return definition.id
    }

    /// Stops a running process. Its exit callback moves it to `.terminated`. No-op if it
    /// is not active.
    public func stop(_ id: UUID) {
        guard let managed = processes[id], managed.state.isActive else { return }
        managed.process.terminate()
    }

    /// Stops the process (if running), waits for it to actually exit, then starts a fresh
    /// instance of the same definition.
    @discardableResult
    public func restart(_ id: UUID) async throws -> UUID {
        guard let managed = processes[id] else {
            throw ProcessManagerError.unknownProcess(id)
        }
        let definition = managed.definition
        if managed.state.isActive {
            await withCheckedContinuation { continuation in
                managed.exitWaiters.append(continuation)
                managed.process.terminate()
            }
        }
        return try await start(definition)
    }

    /// Stops every active process. Used at quit.
    public func stopAll() {
        for managed in processes.values where managed.state.isActive {
            managed.process.terminate()
        }
    }

    /// The current log lines for a process, or an empty array if unknown.
    public func output(for id: UUID) -> [String] {
        processes[id]?.output.lines ?? []
    }

    /// A snapshot of every process's state.
    public func snapshot() -> [UUID: ProcessState] {
        processes.mapValues { $0.state }
    }

    /// A live stream of state snapshots. Each subscriber gets the current snapshot
    /// immediately, then an update on every change.
    public func states() -> AsyncStream<[UUID: ProcessState]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UUID: ProcessState].self)
        let observerID = UUID()
        observers[observerID] = continuation
        continuation.yield(snapshot())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(observerID) }
        }
        return stream
    }

    // MARK: - Internals

    private func handleExit(instance: ManagedProcess, status: ProcessExitStatus) {
        // Close the death-pipe write end so the watchdog subshell gets EOF and exits,
        // and drop the group from the crash-recovery registry — this exit was clean.
        close(instance.deathPipeWriteFD)
        let pgid = instance.process.pgid
        Task { await registry.remove(pgid: pgid) }

        // Ignore a stale exit from a process that has since been replaced (restart), but
        // still resume its waiters below so a pending restart can proceed.
        let isCurrent = processes[instance.definition.id] === instance
        if isCurrent {
            let now = Date()
            switch status {
            case .exited(let code):
                instance.state = .exited(code: code, at: now)
            case .terminated(let signal):
                instance.state = .terminated(signal: signal, at: now)
            }
            publish()
        }
        for waiter in instance.exitWaiters { waiter.resume() }
        instance.exitWaiters.removeAll()
    }

    private func setState(_ state: ProcessState, for id: UUID, definition: CommandDefinition) {
        if let managed = processes[id] {
            managed.state = state
        }
        // A `.starting` state before a ManagedProcess exists is published from the
        // transient snapshot below; the real entry lands once spawned.
        publish(overriding: [id: state])
    }

    private func finishState(_ state: ProcessState, for id: UUID) {
        if let managed = processes[id] {
            managed.state = state
        }
        publish(overriding: [id: state])
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func publish(overriding overrides: [UUID: ProcessState] = [:]) {
        var snap = snapshot()
        for (id, state) in overrides { snap[id] = state }
        for continuation in observers.values {
            continuation.yield(snap)
        }
    }
}
