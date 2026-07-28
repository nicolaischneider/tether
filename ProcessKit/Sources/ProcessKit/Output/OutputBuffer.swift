import Foundation

/// Turns raw PTY byte chunks into clean, bounded log lines.
///
/// Owns the full output pipeline for one process: incremental UTF-8 decoding (so a
/// multi-byte character split across two reads is not corrupted), ANSI escape removal,
/// and the line ring buffer.
///
/// Thread-safe: writes (`ingest`) arrive on the process's private serial queue while the
/// `ProcessManager` actor reads snapshots via `lines`, so a lock guards both. Reads and
/// writes each stay ordered — writes because the PTY queue is serial.
final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingBytes = Data()
    private var stripper = ANSIStripper()
    private var ring: RingBuffer

    init(capacity: Int = 500) {
        self.ring = RingBuffer(capacity: capacity)
    }

    /// Feeds one chunk of raw bytes from the PTY master.
    func ingest(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        pendingBytes.append(data)
        let (decoded, remainder) = Self.decodeValidPrefix(pendingBytes)
        pendingBytes = remainder
        guard !decoded.isEmpty else { return }
        ring.append(stripper.feed(decoded))
    }

    /// The current bounded set of log lines.
    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ring.lines
    }

    /// Decodes the longest valid UTF-8 prefix of `data`, returning the decoded string and
    /// any trailing bytes that form an incomplete multi-byte sequence (to be prepended to
    /// the next chunk). A UTF-8 character is at most 4 bytes, so at most 3 trailing bytes
    /// are ever held back.
    static func decodeValidPrefix(_ data: Data) -> (text: String, remainder: Data) {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return ("", Data()) }

        let minimumEnd = max(0, bytes.count - 3)
        var end = bytes.count
        while end > minimumEnd {
            if let string = String(bytes: bytes[0..<end], encoding: .utf8) {
                return (string, Data(bytes[end...]))
            }
            end -= 1
        }
        if let string = String(bytes: bytes[0..<minimumEnd], encoding: .utf8) {
            return (string, Data(bytes[minimumEnd...]))
        }
        // Genuinely malformed (not just a boundary split): decode leniently, hold nothing.
        return (String(decoding: bytes, as: UTF8.self), Data())
    }
}
