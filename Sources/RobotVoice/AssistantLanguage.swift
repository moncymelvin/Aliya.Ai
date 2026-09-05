import Foundation

/// The languages the assistant can present himself in, and everything that depends on the choice.
///
/// Aliya (അലിയ) is a Malayalam name — a man's name — so the voice prefers a male Indian one, and
/// Malayalam is a first-class option rather than an afterthought. What the *OS* can actually do
/// varies by machine: Malayalam text-to-speech is a voice the user installs, and Malayalam
/// speech recognition may not exist at all. The UI asks `SpeechAvailability` and says honestly
/// which halves work, instead of pretending.
public enum AssistantLanguage: String, Sendable, CaseIterable, Codable {
    case indianEnglish = "en-IN"
    case malayalam = "ml-IN"

    public var displayName: String {
        switch self {
        case .indianEnglish: return "English (India)"
        case .malayalam: return "മലയാളം"
        }
    }
}

/// What the assistant says, per language. Small on purpose: these are his fixed phrases —
/// acknowledgments and outcomes — not a translation layer.
public struct AliyaPhrases: Sendable {
    public var yes: String
    public var okay: @Sendable (String) -> String
    public var done: @Sendable (String) -> String
    public var couldNotFinish: @Sendable (String) -> String
    public var openingYouTube: @Sendable (String) -> String
    public var playing: @Sendable (String) -> String
    public var nothingFound: String

    public static func phrases(for language: AssistantLanguage) -> AliyaPhrases {
        switch language {
        case .indianEnglish:
            return AliyaPhrases(
                yes: "Yes?",
                okay: { "Okay — \($0)." },
                done: { "Done — \($0)." },
                couldNotFinish: { "I couldn't finish — \($0)." },
                openingYouTube: { "Okay — opening YouTube and searching for \($0)." },
                playing: { "Playing \($0)." },
                nothingFound: "I searched, but I couldn't find a matching video."
            )
        case .malayalam:
            return AliyaPhrases(
                yes: "എന്താണ്?",
                okay: { "ശരി — \($0)." },
                done: { "കഴിഞ്ഞു — \($0)." },
                couldNotFinish: { "പൂർത്തിയാക്കാൻ കഴിഞ്ഞില്ല — \($0)." },
                openingYouTube: { "ശരി — യൂട്യൂബിൽ \($0) തിരയുന്നു." },
                playing: { "\($0) പ്ലേ ചെയ്യുന്നു." },
                nothingFound: "തിരഞ്ഞു, പക്ഷേ അനുയോജ്യമായ വീഡിയോ കണ്ടെത്തിയില്ല."
            )
        }
    }
}

/// A media command the assistant understands without any model: "play X on YouTube", in either
/// language. Pure parsing, exhaustively testable.
public struct MediaCommand: Sendable, Equatable {
    public var query: String

    public init(query: String) { self.query = query }

    /// Recognise "play <query> on/in youtube" and its Malayalam shapes. Returns nil for anything
    /// else — everything unrecognised stays an ordinary goal for the robot.
    /// The Malayalam spellings of "YouTube" as whole grapheme clusters. A bare "യൂട്യൂബ" prefix
    /// cannot be substring-matched — Swift compares Characters, and the ബ in "യൂട്യൂബിൽ" is part
    /// of the cluster "ബി" — so the inflected forms are listed rather than a stem.
    private static let malayalamYouTube = ["യൂട്യൂബിൽ", "യൂട്യൂബില്", "യൂട്യൂബ്", "യൂട്യൂബി"]

    public static func parse(_ command: String) -> MediaCommand? {
        let mentionsYouTube = command.range(of: "youtube", options: .caseInsensitive) != nil
            || malayalamYouTube.contains { command.contains($0) }
        guard mentionsYouTube else { return nil }

        // English: the query sits between the verb and the youtube clause. Case-insensitive
        // search on the original string — never an index from a lowercased copy, which is a
        // different string with its own layout.
        for verb in ["play ", "put on "] {
            guard let verbRange = command.range(of: verb, options: .caseInsensitive) else { continue }
            var query = String(command[verbRange.upperBound...])
            if let cut = query.range(of: " on youtube", options: .caseInsensitive)
                ?? query.range(of: " in youtube", options: .caseInsensitive)
                ?? query.range(of: " from youtube", options: .caseInsensitive)
                ?? query.range(of: "youtube", options: .caseInsensitive) {
                query = String(query[..<cut.lowerBound])
            }
            query = query.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
            // "play on youtube" leaves a dangling connective, not a song.
            var words = query.split(separator: " ")
            while let last = words.last, ["on", "in", "from"].contains(last.lowercased()) {
                words.removeLast()
            }
            query = words.joined(separator: " ")
            return query.isEmpty ? nil : MediaCommand(query: query)
        }

        // Malayalam: "യൂട്യൂബിൽ <query> പ്ലേ ചെയ്യൂ" — the query sits between the youtube word
        // and the play verb (or fills whatever is left once both are removed).
        if let youtubeRange = command.range(of: "യൂട്യൂബിൽ") ?? command.range(of: "യൂട്യൂബില്")
            ?? command.range(of: "യൂട്യൂബ്") {
            var query = String(command[youtubeRange.upperBound...])
            for verb in ["പ്ലേ ചെയ്യൂ", "പ്ലേ ചെയ്യുക", "പ്ലേ", "കേൾപ്പിക്കൂ", "വെക്കൂ"] {
                if let cut = query.range(of: verb) {
                    query = String(query[..<cut.lowerBound])
                }
            }
            query = query.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
            return query.isEmpty ? nil : MediaCommand(query: query)
        }
        return nil
    }
}
