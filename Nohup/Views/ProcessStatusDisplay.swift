import ProcessKit
import SwiftUI

/// View-layer presentation helpers for a `ProcessState`.
extension ProcessState {
    var indicatorColor: Color {
        switch self {
        case .starting: return .yellow
        case .running: return .green
        case .exited(let code, _): return code == 0 ? .secondary : .orange
        case .terminated: return .secondary
        case .failed: return .red
        }
    }

    /// A short status line for a process row.
    var summary: String {
        switch self {
        case .starting:
            return "Starting…"
        case .running:
            return "Running"
        case .exited(let code, _):
            return code == 0 ? "Finished" : "Exited (code \(code))"
        case .terminated(let signal, _):
            return "Stopped (signal \(signal))"
        case .failed(let reason):
            return reason
        }
    }

    /// The `since` date while running, for a live-updating relative time.
    var runningSince: Date? {
        if case .running(_, let since) = self { return since }
        return nil
    }
}
