import Testing
@testable import RobotKit

@Suite("String normalization and fuzzy matching")
struct StringMatchingTests {

    @Test("Normalization strips the decoration real UI labels carry")
    func normalizationStripsDecoration() {
        // Each of these is a real pattern that breaks naive equality against what a user types.
        #expect(StringMatching.normalize("Save As\u{2026}") == "save as")
        #expect(StringMatching.normalize("Save As...") == "save as")
        #expect(StringMatching.normalize("&File") == "file")
        #expect(StringMatching.normalize("Name:") == "name")
        #expect(StringMatching.normalize("Café") == "cafe")
        #expect(StringMatching.normalize("  Sign   In  ") == "sign in")
        #expect(StringMatching.normalize("Non\u{00A0}Breaking") == "non breaking")
    }

    @Test("Edit distance is symmetric and zero for equal strings")
    func editDistanceBasics() {
        #expect(StringMatching.editDistance("continue", "continue") == 0)
        #expect(StringMatching.editDistance("kitten", "sitting") == 3)
        #expect(StringMatching.editDistance("", "abc") == 3)
        #expect(
            StringMatching.editDistance("continue", "cotninue")
                == StringMatching.editDistance("cotninue", "continue")
        )
    }

    @Test("Token overlap rescues reordered and padded labels")
    func tokenOverlapHandlesWordOrder() {
        // Edit distance alone scores this poorly; token overlap is what makes it match.
        #expect(StringMatching.tokenOverlap("sign in", "in sign") == 1.0)
        #expect(StringMatching.tokenOverlap("sign in", "completely different") == 0.0)
    }

    @Test("Query coverage is asymmetric: a short query may match a long label")
    func queryCoverageIsAsymmetric() {
        // "save" should strongly indicate "Save All Changes", but not the reverse.
        #expect(StringMatching.queryCoverage(query: "save", candidate: "Save All Changes") == 1.0)
        #expect(StringMatching.queryCoverage(query: "save all changes", candidate: "Save") < 0.5)
    }

    @Test("Fuzzy scoring ranks the right label highest")
    func fuzzyScoringRanking() {
        let exact = StringMatching.fuzzyScore(query: "Continue", candidate: "Continue")
        let cased = StringMatching.fuzzyScore(query: "continue", candidate: "Continue")
        let typo = StringMatching.fuzzyScore(query: "contnue", candidate: "Continue")
        let unrelated = StringMatching.fuzzyScore(query: "continue", candidate: "Delete Account")

        #expect(exact == 1.0)
        #expect(cased == 1.0, "normalization should make case irrelevant")
        #expect(typo > 0.8, "a single-character typo must still match")
        #expect(unrelated < 0.4)
        #expect(typo > unrelated)
    }

    @Test("An empty query never matches anything")
    func emptyQueryMatchesNothing() {
        #expect(StringMatching.fuzzyScore(query: "", candidate: "Continue") == 0)
        #expect(StringMatching.fuzzyScore(query: "Continue", candidate: "") == 0)
    }
}
