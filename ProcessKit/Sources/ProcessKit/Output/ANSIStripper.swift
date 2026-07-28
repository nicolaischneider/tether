/// Removes terminal escape sequences from a stream of text, leaving readable content.
///
/// Stateful on purpose: a PTY read can split an escape sequence across chunk boundaries
/// (e.g. `ESC [` in one read, `31m` in the next), so the parser carries its state
/// between `feed(_:)` calls. Carriage returns and newlines are deliberately *not*
/// touched — line/progress handling belongs to `RingBuffer`.
struct ANSIStripper {

    private enum State {
        case normal
        case escape          // saw ESC
        case csi             // saw ESC [ ... ; consume until a final byte
        case osc             // saw ESC ] ... ; consume until BEL or ST (ESC \)
        case oscEscape       // inside OSC, saw ESC — maybe the start of ST
    }

    private var state: State = .normal

    private static let esc: Unicode.Scalar = "\u{1B}"
    private static let bel: Unicode.Scalar = "\u{07}"

    mutating func feed(_ input: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in input.unicodeScalars {
            switch state {
            case .normal:
                if scalar == Self.esc {
                    state = .escape
                } else {
                    output.append(scalar)
                }
            case .escape:
                if scalar == "[" {
                    state = .csi
                } else if scalar == "]" {
                    state = .osc
                } else {
                    // A short escape like ESC = or ESC >. Drop ESC and this byte.
                    state = .normal
                }
            case .csi:
                // CSI ends at a final byte in the range @ (0x40) … ~ (0x7E).
                if (0x40...0x7E).contains(scalar.value) {
                    state = .normal
                }
            case .osc:
                if scalar == Self.bel {
                    state = .normal
                } else if scalar == Self.esc {
                    state = .oscEscape
                }
            case .oscEscape:
                // ST is ESC \ . Anything else and we're still inside the OSC string.
                state = (scalar == "\\") ? .normal : .osc
            }
        }
        return String(output)
    }
}
