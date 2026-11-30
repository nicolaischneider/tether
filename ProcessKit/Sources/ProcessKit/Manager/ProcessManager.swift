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
    /// States for definitions that have no live instance to carry them: `.starting` while
    /// a launch is in flight, `.failed` when one could not launch. Takes precedence over
    /// the (older) state of any previous instance in `processes`.
    private var pendingStates: [UUID: ProcessState] = [:]
    /// In-flight launches the user stopped before they spawned.
    private var cancelledStarts: Set<UUID> = []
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

    /// Starts a definition. Starting one that is already active (or already launching) is
    /// a no-op; the UI offers an explicit restart. Returns the definition id, which keys
    /// `stop`/`restart`/etc.
    @discardableResult
    public func start(_ definition: CommandDefinition) async throws -> UUID {
        let id = definition.id
        if isActive(id) { return id }

        // Recorded before the first suspension point, so a re-entrant `start` of the same
        // definition (a double-click) sees it as active and does not spawn a second copy.
        pendingStates[id] = .starting
        cancelledStarts.remove(id)
        publish()

        let environment: [String: String]
        do {
            environment = try await shellEnvironment.environment()
        } catch {
            fail(id, "Could not read shell environment: \(error)")
            throw ProcessManagerError.shellEnvironmentUnavailable
        }

        if cancelledStarts.remove(id) != nil {
            // Stopped while we waited for the environment: never spawn.
            pendingStates[id] = nil
            publish()
            return id
        }

        var merged = environment
        for (key, value) in definition.environment { merged[key] = value }

        let request = SpawnRequest(
            shellPath: shellEnvironment.shellPath,
            command: definition.command,
            environment: merged,
            workingDirectory: Self.resolveWorkingDirectory(definition.workingDirectory, home: merged["HOME"]),
            interactive: definition.useInteractiveShell
        )

        // The death pipe (created inside the Spawner under the spawn lock) is our
        // crash/force-quit safety net: we keep its write end so that its closure — clean
        // or via a crash — triggers the child's watchdog.
        let result: SpawnResult
        do {
            result = try Spawner.spawn(request, deathPipe: true)
        } catch let error as SpawnError {
            fail(id, "Failed to launch: \(error)")
            throw ProcessManagerError.spawnFailed(error)
        }
        let spawned = result.process

        // Into the table with no suspension point since the spawn, so the process is
        // always reachable by `stop`/`stopAll` from here on.
        let output = OutputBuffer(capacity: definition.logLineLimit)
        let managed = ManagedProcess(
            definition: definition,
            process: spawned,
            output: output,
            deathPipeWriteFD: result.deathPipeWriteFD ?? -1,
            state: .running(pid: spawned.pid, since: spawned.startTime)
        )
        processes[id] = managed
        pendingStates[id] = nil
        publish()

        // Record the group so a later launch can reap it if we die uncleanly. Done before
        // exit monitoring begins, so the matching `remove` can never overtake this `add`.
        if let startSeconds = OrphanReaper.kernelStartSeconds(of: spawned.pid) {
            await registry.add(RegistryEntry(pgid: spawned.pid, startSeconds: startSeconds))
        }

        // Output is delivered on the process's private queue; exit hops onto the actor.
        spawned.start(
            onOutput: { data in output.ingest(data) },
            onExit: { [weak self] status in
                Task { await self?.handleExit(instance: managed, status: status) }
            }
        )
        return id
    }

    /// Stops a process. Its exit callback moves it to `.terminated`. A launch still
    /// waiting on the shell environment is cancelled instead. No-op if not active.
    public func stop(_ id: UUID) {
        if case .starting = pendingStates[id] {
            cancelledStarts.insert(id)
            return
        }
        guard let managed = processes[id], managed.state.isActive else { return }
        managed.process.terminate()
    }

    /// Stops the process (if running), waits for it to actually exit, then starts a fresh
    /// instance.
    ///
    /// - Parameter definition: the definition to start, for when it was edited while the
    ///   old instance ran. Defaults to the one the running instance was started from.
    @discardableResult
    public func restart(_ id: UUID, using definition: CommandDefinition? = nil) async throws -> UUID {
        guard let managed = processes[id] else {
            guard let definition else { throw ProcessManagerError.unknownProcess(id) }
            return try await start(definition)
        }
        if managed.state.isActive {
            await withCheckedContinuation { continuation in
                managed.exitWaiters.append(continuation)
                managed.process.terminate()
            }
        }
        return try await start(definition ?? managed.definition)
    }

    /// Stops every active process and waits, bounded, for them to exit. Used at quit.
    ///
    /// Each tree gets `SIGTERM`, then `SIGKILL` after `grace` seconds; this returns as
    /// soon as everything has exited, and in any case shortly after the `SIGKILL`.
    /// Anything that survives even that is left to the death pipes and, failing those,
    /// to the orphan reaper on next launch.
    public func stopAll(grace: TimeInterval = 2) async {
        for (id, state) in pendingStates where state == .starting {
            cancelledStarts.insert(id)
        }
        let active = processes.values.filter { $0.state.isActive }
        guard !active.isEmpty else { return }
        for managed in active {
            managed.process.terminate(grace: grace)
        }
        // Polling lets each exit callback run on this actor while we wait.
        let deadline = Date().addingTimeInterval(grace + 0.5)
        while active.contains(where: { $0.state.isActive }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The current log lines for a process, or an empty array if unknown.
    public func output(for id: UUID) -> [String] {
        processes[id]?.output.lines ?? []
    }

    /// A snapshot of every process's state.
    public func snapshot() -> [UUID: ProcessState] {
        processes.mapValues { $0.state }.merging(pendingStates) { _, pending in pending }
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

    private func isActive(_ id: UUID) -> Bool {
        if case .starting = pendingStates[id] { return true }
        return processes[id]?.state.isActive ?? false
    }

    /// Where a definition runs. A fresh Terminal tab opens in `$HOME`; a GUI app's own
    /// working directory is `/`, so "inherit the app's" would be the wrong default.
    static func resolveWorkingDirectory(_ directory: String?, home: String?) -> String? {
        guard let directory, !directory.isEmpty else { return home }
        return (directory as NSString).expandingTildeInPath
    }

    private func fail(_ id: UUID, _ reason: String) {
        cancelledStarts.remove(id)
        pendingStates[id] = .failed(reason)
        publish()
    }

    private func handleExit(instance: ManagedProcess, status: ProcessExitStatus) {
        // Close the death-pipe write end so the watchdog subshell gets EOF and exits,
        // and drop the group from the crash-recovery registry — this exit was clean.
        close(instance.deathPipeWriteFD)
        let pgid = instance.process.pgid
        Task { await registry.remove(pgid: pgid) }

        let now = Date()
        switch status {
        case .exited(let code):
            instance.state = .exited(code: code, at: now)
        case .terminated(let signal):
            instance.state = .terminated(signal: signal, at: now)
        }
        // Only the current instance is visible; a replaced one (restart) changes nothing
        // on screen, but its waiters must still resume so the restart can proceed.
        if processes[instance.definition.id] === instance {
            publish()
        }
        for waiter in instance.exitWaiters { waiter.resume() }
        instance.exitWaiters.removeAll()
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func publish() {
        let snap = snapshot()
        for continuation in observers.values {
            continuation.yield(snap)
        }
    }
}
