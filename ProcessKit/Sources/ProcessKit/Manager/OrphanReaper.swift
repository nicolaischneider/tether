import Darwin
import Foundation

/// One spawned process group we are responsible for, recorded so a *later* app launch can
/// clean it up if we died without doing so ourselves.
struct RegistryEntry: Codable, Equatable, Sendable {
    /// The process-group id (== leader pid after SETSID).
    let pgid: pid_t
    /// The kernel's start time of the leader, in whole seconds. Recorded so we can tell
    /// our process apart from an unrelated one that later reused the same pid.
    let startSeconds: UInt64
}

/// A crash-durable list of the process groups this app has spawned.
///
/// Persisted to disk on every change so that if the app is force-killed, the next launch
/// still has the list and can reap leftovers (the death pipe is the first line of
/// defence; this is the backstop for when even that fails).
actor RunningRegistry {
    private let fileURL: URL
    private var entries: [RegistryEntry]

    init(fileURL: URL = AppSupport.fileURL("running.json")) {
        self.fileURL = fileURL
        self.entries = Self.read(fileURL)
    }

    func add(_ entry: RegistryEntry) {
        entries.removeAll { $0.pgid == entry.pgid }
        entries.append(entry)
        write()
    }

    func remove(pgid: pid_t) {
        entries.removeAll { $0.pgid == pgid }
        write()
    }

    func all() -> [RegistryEntry] { entries }

    private func write() {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func read(_ url: URL) -> [RegistryEntry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([RegistryEntry].self, from: data)
        else { return [] }
        return decoded
    }
}

/// Reaps process groups left over from a previous run.
enum OrphanReaper {
    // sys/proc_info.h. Defined locally so we don't depend on the symbol being imported.
    private static let procPIDTBSDInfo: Int32 = 3

    /// The kernel start time (whole seconds) of `pid`, or `nil` if it does not exist or
    /// cannot be inspected.
    static func kernelStartSeconds(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, procPIDTBSDInfo, 0, &info, size)
        guard result == size else { return nil }
        return UInt64(info.pbi_start_tvsec)
    }

    /// Is the process-group leader still the exact process we recorded? Guards against
    /// pid reuse: a match requires both that the pid is alive *and* that its start time
    /// equals what we stored.
    static func isStillOurs(_ entry: RegistryEntry) -> Bool {
        guard let start = kernelStartSeconds(of: entry.pgid) else { return false }
        return start == entry.startSeconds
    }

    /// Kills every recorded group that is verifiably still ours, then clears the file.
    /// Returns the pgids it signalled. Safe to call at launch before spawning anything.
    @discardableResult
    static func reap(fileURL: URL = AppSupport.fileURL("running.json")) -> [pid_t] {
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([RegistryEntry].self, from: data)
        else { return [] }

        var killed: [pid_t] = []
        for entry in entries where isStillOurs(entry) {
            kill(-entry.pgid, SIGKILL)
            killed.append(entry.pgid)
        }
        // Start the new run with a clean slate.
        try? FileManager.default.removeItem(at: fileURL)
        return killed
    }
}
