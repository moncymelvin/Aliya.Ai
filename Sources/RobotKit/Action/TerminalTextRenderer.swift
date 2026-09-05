import Foundation

/// Turns raw pseudo-terminal bytes into the text a person would see.
///
/// A pty carries a *rendering protocol*, not a transcript. What comes back from an interactive
/// shell is interleaved with cursor movement, colour, line redraws, bracketed-paste markers and
/// the shell's own autosuggestion rewriting the line as you type. Handing that to anything that
/// wants to know what a command printed — a caller, a skill, a model — is handing it noise:
///
///     "e\u{8}echo hi\u{1B}[?2004l\r\r\nhi\r\n\u{1B}[1m\u{1B}[7m%…\u{1B}[K\u{1B}[?2004h"
///
/// This reduces that to `echo hi` / `hi`. It is a small terminal emulator, not a full one: it
/// models a single line being overwritten, which covers prompts, progress output and shell
/// redraws, and it ignores everything that would require a screen buffer (cursor addressing,
/// scroll regions, alternate screens). A full-screen program like `vim` produces text this
/// cannot meaningfully flatten, and pretending otherwise would be worse than saying so.
public enum TerminalTextRenderer {

    /// Strip control sequences and apply carriage returns and backspaces.
    public static func plainText(from raw: String) -> String {
        // Unicode *scalars*, not Characters. In Swift `"\r\n"` is a single grapheme cluster, so
        // iterating Characters sees neither a carriage return nor a newline and every line of a
        // terminal transcript collapses into one. That is not a detail — it is the difference
        // between a readable transcript and a smear.
        let scalars = Array(raw.unicodeScalars)
        var lines: [String] = []
        // The line being built, with a cursor: a carriage return moves the cursor to the start
        // and what follows *overwrites*. Prompts, progress bars and shell redraws all depend on
        // that, and appending instead would duplicate every redrawn line.
        var line: [Unicode.Scalar] = []
        var cursor = 0
        var index = 0

        func put(_ scalar: Unicode.Scalar) {
            if cursor < line.count {
                line[cursor] = scalar
            } else {
                line.append(scalar)
            }
            cursor += 1
        }

        func endLine() {
            lines.append(String(String.UnicodeScalarView(line)))
            line.removeAll(keepingCapacity: true)
            cursor = 0
        }

        while index < scalars.count {
            let scalar = scalars[index]
            index += 1

            switch scalar {
            case "\u{1B}":
                let escape = readEscape(scalars, from: index)
                index = escape.next
                // Only the sequences that change *what* is on the line, not how it looks. A
                // shell redrawing its input as you type uses all three: without them the echoed
                // command comes back with its letters transposed, which reads as corruption.
                switch escape.effect {
                case .none:
                    break
                case .eraseToEndOfLine:
                    if cursor < line.count { line.removeSubrange(cursor...) }
                case .moveCursor(let amount):
                    cursor = max(0, cursor + amount)
                    while line.count < cursor { line.append(" ") }
                case .setColumn(let column):
                    cursor = max(0, column - 1)
                    while line.count < cursor { line.append(" ") }
                }

            case "\r":
                cursor = 0

            case "\n":
                endLine()

            case "\u{8}":            // backspace
                cursor = max(0, cursor - 1)

            case "\t":
                // Terminals tab to the next multiple of eight; anything else misaligns output
                // that was deliberately laid out in columns.
                let stop = ((cursor / 8) + 1) * 8
                while cursor < stop { put(" ") }

            default:
                // Other C0 controls and DEL carry no text.
                if scalar.value < 0x20 || scalar.value == 0x7F { continue }
                put(scalar)
            }
        }

        if !line.isEmpty { endLine() }

        // Trailing spaces are an artefact of overwriting a longer line with a shorter one.
        return lines
            .map { String($0.reversed().drop { $0 == " " }.reversed()) }
            .joined(separator: "\n")
    }

    /// Advance past one escape sequence.
    ///
    /// Returns where the sequence ends, and whether it was erase-to-end-of-line, which is the
    /// only one that changes the text rather than how it looks.
    enum EscapeEffect: Equatable {
        case none
        /// `ESC [ K` — drop everything from the cursor to the end of the line.
        case eraseToEndOfLine
        /// `ESC [ n C` / `ESC [ n D` — move the cursor along the line.
        case moveCursor(Int)
        /// `ESC [ n G` — put the cursor at an absolute column, counting from one.
        case setColumn(Int)
    }

    private static func readEscape(
        _ scalars: [Unicode.Scalar],
        from start: Int
    ) -> (next: Int, effect: EscapeEffect) {
        var index = start
        guard index < scalars.count else { return (index, .none) }

        switch scalars[index] {
        case "[":
            // CSI: parameter bytes, then a final byte in @…~.
            index += 1
            let parameterStart = index
            while index < scalars.count {
                let scalar = scalars[index]
                index += 1
                guard (0x40...0x7E).contains(scalar.value) else { continue }

                let parameters = String(String.UnicodeScalarView(scalars[parameterStart..<(index - 1)]))
                let count = Int(parameters) ?? 1
                switch scalar {
                case "K":
                    // `ESC [ K` and `ESC [ 0 K` erase from the cursor to the end of the line;
                    // `1K` and `2K` erase other spans and are not worth modelling.
                    return (index, parameters.isEmpty || parameters == "0" ? .eraseToEndOfLine : .none)
                case "C":
                    return (index, .moveCursor(count))
                case "D":
                    return (index, .moveCursor(-count))
                case "G":
                    return (index, .setColumn(count))
                default:
                    return (index, .none)
                }
            }
        case "]":
            // OSC: runs until BEL or ESC \\.
            index += 1
            while index < scalars.count {
                if scalars[index] == "\u{7}" { return (index + 1, .none) }
                if scalars[index] == "\u{1B}", index + 1 < scalars.count, scalars[index + 1] == "\\" {
                    return (index + 2, .none)
                }
                index += 1
            }
        case "P", "X", "^", "_":
            // DCS/SOS/PM/APC: run until ESC \\.
            index += 1
            while index + 1 < scalars.count {
                if scalars[index] == "\u{1B}", scalars[index + 1] == "\\" { return (index + 2, .none) }
                index += 1
            }
        default:
            // Two-character escape.
            index += 1
        }
        return (index, .none)
    }
}
