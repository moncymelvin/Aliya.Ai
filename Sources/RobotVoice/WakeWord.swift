import Foundation

/// Detects the assistant's name in a transcript, and separates the name from the command.
///
/// "Aliya" is a Malayalam name, and an English speech recogniser spells it a dozen ways —
/// aliya, alia, aaliyah, aleah — so detection matches a set of variants at word boundaries
/// rather than one literal. Pure logic, no audio: this is the part that must be exactly right
/// and is therefore the part that is unit-tested to death.
public struct WakeWord: Sendable {

    /// The spellings a recogniser produces for the name — Latin and Malayalam script alike. All
    /// matched case-insensitively, as whole words.
    public let variants: [String]

    public init(variants: [String] = [
        "aliya", "alia", "aaliyah", "aliyah", "aleah", "alya", "aliyaa",
        // The name is അളിയാ — the retroflex ള. The ല spellings stay as variants because a
        // recogniser (Whisper included) writes the name however it hears it, and refusing to
        // wake on a near-spelling of your own name is the wrong kind of pedantry.
        "അളിയാ", "അളിയ", "ആളിയ", "അലിയ", "അലിയാ", "ആലിയ",
    ]) {
        self.variants = variants.map { $0.lowercased() }
    }

    public struct Detection: Sendable, Equatable {
        /// What was said after the name, cleaned of separators. Empty means the name alone —
        /// the user is waiting for acknowledgment before speaking the command.
        public var command: String
        public var isBareWake: Bool { command.isEmpty }
    }

    /// Find the wake word and extract the command that follows it.
    ///
    /// Only the text *after* the name counts as the command: in "hey Aliya, play something",
    /// nothing before the name was addressed to the assistant. Returns nil when the name does
    /// not appear at all.
    public func detect(in transcript: String) -> Detection? {
        let lowered = transcript.lowercased()
        let words = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })

        // A recogniser writes a name however it hears it: Aliya, Aliyah, അളിയ, അലിയാ… Exact
        // variants first, then a whole-word fuzzy pass — a scalar or two of drift on a longer
        // rendering still wakes him, while short words stay exact so "Australia" cannot.
        var index: String.Index? = nil
        for word in words {
            let matched = variants.contains { variant in
                word == Substring(variant) || Self.closeEnough(word, to: variant)
            }
            guard matched else { continue }
            if index == nil || word.endIndex < index! {
                index = word.endIndex
            }
        }
        guard let after = index else { return nil }

        var command = String(transcript[after...])
        // Strip the connective tissue between the name and the command.
        command = command.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?—-:;"))
        for filler in ["please ", "can you ", "could you "] {
            if command.lowercased().hasPrefix(filler) {
                command = String(command.dropFirst(filler.count))
            }
        }
        return Detection(command: command.trimmingCharacters(in: .whitespaces))
    }

    /// Whole-word edit distance, on unicode scalars so a Malayalam vowel sign counts as the
    /// small slip it is. One slip allowed from 4 scalars, two from 6; short words stay exact.
    static func closeEnough(_ word: Substring, to variant: String) -> Bool {
        let a = Array(word.unicodeScalars)
        let b = Array(variant.unicodeScalars)
        let allowed = b.count >= 6 ? 2 : (b.count >= 4 ? 1 : 0)
        guard allowed > 0, abs(a.count - b.count) <= allowed else { return false }

        var previous = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = previous[0]
            previous[0] = i
            for j in 1...b.count {
                let above = previous[j]
                previous[j] = min(
                    above + 1,
                    previous[j - 1] + 1,
                    diagonal + (a[i - 1] == b[j - 1] ? 0 : 1)
                )
                diagonal = above
            }
        }
        return previous[b.count] <= allowed
    }
}
