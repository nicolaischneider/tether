import Foundation

/// One running (or finished) instance of a command, plus its output.
///
/// A reference type so the exit callback can identify *which* spawn it belongs to even
/// after a restart replaces the entry for the same definition id. Mutated only on the
/// `ProcessManager` actor; `@unchecked Sendable` solely so the exit closure may carry a
/// reference back to the actor.
final class ManagedProcess: @unchecked Sendable {
    let definition: CommandDefinition
    let process: SpawnedProcess
    let output: OutputBuffer
    /// The death pipe's write end, held open for the life of the process. Closed on exit
    /// so the watchdog subshell gets EOF and stops.
    let deathPipeWriteFD: Int32
    var state: ProcessState
    /// Continuations waiting for this instance to exit (used by `restart`).
    var exitWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        definition: CommandDefinition,
        process: SpawnedProcess,
        output: OutputBuffer,
        deathPipeWriteFD: Int32,
        state: ProcessState
    ) {
        self.definition = definition
        self.process = process
        self.output = output
        self.deathPipeWriteFD = deathPipeWriteFD
        self.state = state
    }
}
