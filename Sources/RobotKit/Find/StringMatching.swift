import Foundation

/// String comparison primitives for element matching.
///
/// All deliberately deterministic and cheap. The design rule from the spec is that normal element
/// matching must never require an LLM, so everything here has to run in microseconds against a
/// few thousand nodes.
public enum StringMatching {
    /// Fold a UI string down to its comparable essence.
    ///
    /// UI labels arrive decorated in ways a user never types: a trailing ellipsis on menu items
    /// that open a dialog ("Save As…"), an ampersand mnemonic on ported Windows UI ("&File"), a
    /// trailing colon on form labels ("Name:"), non-breaking spaces from web content, and stray
    /// diacritics. Comparing raw strings makes `find("save as")` miss `"Save As…"`, which is the
    /// single most common false negative in UI automation.
    public static func normalize(_ input: String) -> String {
        var text = input.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()

        text = text.replacingOccurrences(of: "\u{2026}", with: "")   // …
        text = text.replacingOccurrences(of: "...", with: "")
        text = text.replacingOccurrences(of: "\u{00A0}", with: " ")  // nbsp
        text = text.replacingOccurrences(of: "&", with: "")          // Windows-style mnemonic

        let stripped = text.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) { return Character(scalar) }
            return " "
        }
        return String(stripped)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    public static func tokens(_ input: String) -> [String] {
        normalize(input).split(separator: " ").map(String.init)
    }

    /// Levenshtein edit distance, iterative with two rows.
    public static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        let a = Array(lhs), b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,        // deletion
                    current[j - 1] + 1,     // insertion
                    previous[j - 1] + cost  // substitution
                )
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// Edit distance expressed as a 0...1 similarity.
    public static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let longest = max(lhs.count, rhs.count)
        guard longest > 0 else { return 1.0 }
        return 1.0 - (Double(editDistance(lhs, rhs)) / Double(longest))
    }

    /// Token-set overlap (Jaccard).
    ///
    /// Complements edit distance: "Sign In" vs "Sign in now" is a poor edit-distance match but an
    /// excellent token match, and word-order noise is common in UI labels.
    public static func tokenOverlap(_ lhs: String, _ rhs: String) -> Double {
        let a = Set(tokens(lhs)), b = Set(tokens(rhs))
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return Double(intersection) / Double(union)
    }

    /// Fraction of the query's tokens present in the candidate.
    ///
    /// Asymmetric on purpose. For `find("save")` against `"Save All Changes"` the caller almost
    /// certainly means that button, even though most of the candidate's words are unmatched —
    /// so what matters is whether the *query* was covered, not whether the label was.
    public static func queryCoverage(query: String, candidate: String) -> Double {
        let queryTokens = tokens(query)
        guard !queryTokens.isEmpty else { return 0 }
        let candidateTokens = Set(tokens(candidate))
        let covered = queryTokens.filter { token in
            candidateTokens.contains(token) || candidateTokens.contains { $0.hasPrefix(token) && token.count >= 3 }
        }
        return Double(covered.count) / Double(queryTokens.count)
    }

    /// Best available similarity between a query and a candidate label, 0...1.
    ///
    /// Takes the max across three complementary measures rather than a weighted blend, because
    /// each captures a different kind of "the user meant this" and a blend would let two
    /// mediocre signals outvote one decisive one.
    public static func fuzzyScore(query: String, candidate: String) -> Double {
        let q = normalize(query), c = normalize(candidate)
        guard !q.isEmpty, !c.isEmpty else { return 0 }
        if q == c { return 1.0 }

        var best = similarity(q, c)

        if c.hasPrefix(q) {
            // A prefix match degrades with how much extra the candidate carries: "save" matching
            // "save" is perfect, matching "save all files in workspace" is a weaker claim.
            best = max(best, 0.90 - 0.10 * min(1.0, Double(c.count - q.count) / Double(max(1, c.count))))
        } else if c.contains(q) {
            best = max(best, 0.82 - 0.10 * min(1.0, Double(c.count - q.count) / Double(max(1, c.count))))
        }

        best = max(best, tokenOverlap(q, c) * 0.90)
        best = max(best, queryCoverage(query: q, candidate: c) * 0.86)
        return min(1.0, max(0.0, best))
    }
}
