import Darwin
import Foundation

/// The lifecycle state of a managed process, as surfaced to the UI.
public enum ProcessState: Equatable, Sendable {
    /// Spawn requested, not yet running.
    case starting
    /// Running with this pid, since this time.
    case running(pid: pid_t, since: Date)
    /// Exited normally with this code.
    case exited(code: Int32, at: Date)
    /// Killed by a signal (e.g. via `stop`).
    case terminated(signal: Int32, at: Date)
    /// Never started, or failed to spawn, with a reason.
    case failed(String)

    /// True while the process is (or is about to be) live.
    public var isActive: Bool {
        switch self {
        case .starting, .running:
            return true
        case .exited, .terminated, .failed:
            return false
        }
    }
}
