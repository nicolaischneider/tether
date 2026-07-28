/// A fixed-capacity buffer of the most recent output lines.
///
/// Bounded so memory never grows without limit (R6: last-N lines only). Appending past
/// capacity drops the oldest line. Handles the realities of PTY output:
///
/// - Reads arrive in arbitrary chunks, so a line may be split across `append` calls; the
///   incomplete tail is held until its newline arrives.
/// - PTYs translate `\n` to `\r\n` on output, so a `\r` immediately before `\n` is just
///   part of the line ending.
/// - A lone `\r` (no `\n`) is a carriage return used for in-place progress updates; it
///   resets the current line instead of starting a new one, so a progress bar collapses
///   to a single line rather than thousands.
struct RingBuffer {
    let capacity: Int
    private var completed: [String] = []
    private var current: String = ""
    private var pendingCarriageReturn = false

    init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    mutating func append(_ text: String) {
        // Iterate by Unicode scalar, not Character: `\r\n` is a single grapheme cluster,
        // so a Character-level loop would never see the `\r` and `\n` separately.
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0D:  // \r
                // Defer: we don't yet know if a `\n` follows (line ending) or not
                // (progress reset).
                pendingCarriageReturn = true
            case 0x0A:  // \n
                pendingCarriageReturn = false
                finalizeLine()
            default:
                if pendingCarriageReturn {
                    // Lone CR before real content: overwrite the current line.
                    current = ""
                    pendingCarriageReturn = false
                }
                current.unicodeScalars.append(scalar)
            }
        }
    }

    private mutating func finalizeLine() {
        completed.append(current)
        current = ""
        if completed.count > capacity {
            completed.removeFirst(completed.count - capacity)
        }
    }

    /// The completed lines, plus the in-progress line if it has content, in order.
    var lines: [String] {
        if current.isEmpty {
            return completed
        }
        return completed + [current]
    }
}
