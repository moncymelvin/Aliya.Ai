import Foundation
import Testing
@testable import RobotKit

@Suite("Semantic element finder")
struct SemanticFinderTests {
    let finder = SemanticElementFinder()

    @Test("An exact label wins outright")
    func exactLabelWins() throws {
        let state = Fixtures.onboardingState()
        let match = try #require(finder.findOne(ElementQuery(text: "Go Back"), in: state))
        #expect(match.element.id.rawValue == "back")
        #expect(match.strategy == .exactLabel)
        #expect(match.score > 0.9)
    }

    @Test("An element named by id is pressed exactly, bypassing scoring and ambiguity")
    func exactElementIdentity() throws {
        let state = Fixtures.onboardingState()
        // "Continue" is genuinely ambiguous in the fixture — a button and a static label both
        // read it — which is exactly the case where a text query should not guess. Naming the
        // element resolves it with no scoring at all.
        let match = try #require(
            finder.findOne(ElementQuery(elementID: ElementID(rawValue: "continue-text")), in: state)
        )
        #expect(match.element.id.rawValue == "continue-text")
        #expect(match.strategy == .stableIdentifier)
        #expect(match.score == 1.0)

        // Even filters that would normally exclude it (require a pressable element) do not apply
        // to an exact-identity request: the caller means *that* element.
        var picky = ElementQuery(elementID: ElementID(rawValue: "continue-text"))
        picky.requireActionable = true
        #expect(finder.findOne(picky, in: state)?.element.id.rawValue == "continue-text")
    }

    @Test("An element id that no longer exists resolves to nothing, not the wrong thing")
    func staleElementIdentity() {
        let state = Fixtures.onboardingState()
        #expect(finder.findOne(ElementQuery(elementID: ElementID(rawValue: "gone")), in: state) == nil)
    }

    @Test("A role word in the query prefers the control over identically-labelled text")
    func roleHintDisambiguatesButtonFromLabel() throws {
        // The fixture deliberately contains both a button and a static label reading "Continue".
        // This is the single most common ambiguity in UI automation and the finder has to get it
        // right without being told which is which.
        let state = Fixtures.onboardingState()
        let match = try #require(finder.findOne(ElementQuery.parse("continue button"), in: state))
        #expect(match.element.id.rawValue == "continue")
        #expect(match.element.role == .button)
    }

    @Test("A bare label still prefers the pressable element")
    func bareLabelPrefersPressable() throws {
        let state = Fixtures.onboardingState()
        let matches = finder.find(ElementQuery(text: "Continue"), in: state)
        #expect(matches.first?.element.id.rawValue == "continue")
    }

    @Test("Menu item ellipsis does not defeat a plain query")
    func normalizedLabelMatchesDecoratedMenuItem() throws {
        let state = Fixtures.onboardingState()
        let match = try #require(finder.findOne(ElementQuery.parse("save as"), in: state))
        #expect(match.element.id.rawValue == "save-as")
    }

    @Test("A developer-assigned identifier beats every fuzzy match")
    func stableIdentifierWins() throws {
        let state = Fixtures.onboardingState()
        let match = try #require(finder.findOne(ElementQuery(stableID: "settings-button"), in: state))
        #expect(match.element.id.rawValue == "settings")
        #expect(match.strategy == .stableIdentifier)
        #expect(match.score == 1.0)
    }

    @Test("Disabled elements are excluded unless asked for")
    func disabledElementsFilteredByDefault() {
        let state = Fixtures.onboardingState()
        #expect(finder.findOne(ElementQuery(text: "Submit"), in: state) == nil)

        var relaxed = ElementQuery(text: "Submit")
        relaxed.requireEnabled = false
        #expect(finder.findOne(relaxed, in: state)?.element.id.rawValue == "submit")
    }

    @Test("A placeholder is enough to find an otherwise unlabelled field")
    func placeholderMatch() throws {
        let state = Fixtures.onboardingState()
        let match = try #require(finder.findOne(ElementQuery.parse("Enter a name"), in: state))
        #expect(match.element.id.rawValue == "name-field")
        #expect(match.strategy == .placeholderMatch)
    }

    @Test("Spatial proximity resolves a field by the label beside it")
    func nearTextResolvesAdjacentField() throws {
        // "the field next to 'Child's name'" — the field itself carries no label at all.
        let state = Fixtures.onboardingState()
        var query = ElementQuery(role: .textField, nearText: "Child's name")
        query.text = "name"
        let match = try #require(finder.findOne(query, in: state))
        #expect(match.element.id.rawValue == "name-field")
    }

    @Test("While a modal is up, matches behind it are unreachable")
    func modalScopesTheSearch() throws {
        // Both the sheet and the window behind it contain a "Continue" button. Pressing the one
        // behind a modal would do nothing at best, so the finder must not offer it.
        let state = Fixtures.stateWithModal()
        let match = try #require(finder.findOne(ElementQuery.parse("continue button"), in: state))
        #expect(match.element.id.rawValue == "modal-ok")
    }

    @Test("Nothing matches an unrelated query")
    func noMatchForUnrelatedQuery() {
        let state = Fixtures.onboardingState()
        #expect(finder.findOne(ElementQuery(text: "Delete My Account Permanently"), in: state) == nil)
    }

    @Test("Results are ordered and stable across repeated runs")
    func rankingIsDeterministic() {
        let state = Fixtures.onboardingState()
        let first = finder.find(ElementQuery(text: "Continue"), in: state).map(\.element.id)
        let second = finder.find(ElementQuery(text: "Continue"), in: state).map(\.element.id)
        #expect(first == second)
        #expect(!first.isEmpty)
    }

    @Test("OCR-sourced elements score below identical accessibility ones")
    func provenanceAffectsConfidence() throws {
        // Same label, same role — only the source differs. The structured observation must win.
        var state = Fixtures.onboardingState()
        let ocr = Fixtures.element(
            id: "ocr-continue", role: .button, label: "Continue", parent: "root",
            frame: RobotRect(x: 600, y: 560, width: 120, height: 32), source: .ocr
        )
        state.elements[ocr.id] = ocr

        let matches = finder.find(ElementQuery.parse("continue button"), in: state)
        let axScore = try #require(matches.first { $0.element.id.rawValue == "continue" }?.score)
        let ocrScore = try #require(matches.first { $0.element.id.rawValue == "ocr-continue" }?.score)
        #expect(axScore > ocrScore)
    }

    @Test("Every match explains itself")
    func matchesCarryExplanations() {
        let state = Fixtures.onboardingState()
        for match in finder.find(ElementQuery.parse("continue button"), in: state) {
            #expect(!match.explanation.isEmpty)
        }
    }
}

@Suite("Element query parsing")
struct ElementQueryParsingTests {

    @Test("A trailing role word becomes a role hint")
    func trailingRoleWordBecomesHint() {
        let query = ElementQuery.parse("continue button")
        #expect(query.text == "continue")
        #expect(query.roleHints.contains(.button))
        #expect(query.requireActionable)
    }

    @Test("A two-word role name is recognized")
    func twoWordRoleName() {
        let query = ElementQuery.parse("email text field")
        #expect(query.text == "email")
        #expect(query.roleHints.contains(.textField))
    }

    @Test("A leading article is dropped")
    func leadingArticleDropped() {
        #expect(ElementQuery.parse("the Continue button").text == "Continue")
    }

    @Test("A bare role word is kept as search text as well as a hint")
    func bareRoleWordKeepsText() {
        // "button" might mean "any button" or an element literally labelled "Button"; discarding
        // the text would silently rule out the second reading.
        let query = ElementQuery.parse("button")
        #expect(query.text == "button")
    }

    @Test("A phrase with no role word is left alone")
    func phraseWithoutRoleWord() {
        let query = ElementQuery.parse("Sign in with Apple")
        #expect(query.text == "Sign in with Apple")
        #expect(query.roleHints.isEmpty)
    }
}

@Suite("Element role encoding")
struct ElementRoleCodingTests {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func json(_ role: ElementRole) throws -> String {
        struct Box: Codable { var role: ElementRole }
        return String(data: try encoder.encode(Box(role: role)), encoding: .utf8) ?? ""
    }

    private func decode(_ text: String) throws -> ElementRole {
        struct Box: Codable { var role: ElementRole }
        return try decoder.decode(Box.self, from: Data(text.utf8)).role
    }

    @Test("A role is a plain string on the wire")
    func encodesAsString() throws {
        // The synthesized form would be {"button":{}} — a Swift implementation detail leaking
        // into a contract that clients in other languages write by hand.
        #expect(try json(.button) == #"{"role":"button"}"#)
        #expect(try json(.textField) == #"{"role":"textField"}"#)
        #expect(try json(.other("AXCustomThing")) == #"{"role":"AXCustomThing"}"#)
    }

    @Test("A role decodes from a plain string")
    func decodesFromString() throws {
        #expect(try decode(#"{"role":"button"}"#) == .button)
        #expect(try decode(#"{"role":"secureTextField"}"#) == .secureTextField)
    }

    @Test("An unrecognised name becomes .other rather than collapsing to .unknown")
    func unknownNamesRoundTrip() throws {
        // A role this build has never heard of must survive, or a newer daemon talking to an
        // older client silently loses information.
        let role = try decode(#"{"role":"AXFutureRole"}"#)
        #expect(role == .other("AXFutureRole"))
        #expect(try json(role) == #"{"role":"AXFutureRole"}"#)
    }

    @Test("Every role survives a round trip")
    func allRolesRoundTrip() throws {
        for role in ElementRole.allConcreteCases {
            #expect(try decode(try json(role)) == role, "\(role) did not round trip")
        }
    }

    @Test("The legacy synthesized form still decodes")
    func legacyFormStillDecodes() throws {
        // Skills persisted before this change contain the old shape. Reading it costs a few
        // lines; making a user's stored workflows undecodable costs them the workflows.
        #expect(try decode(#"{"role":{"button":{}}}"#) == .button)
        #expect(try decode(#"{"role":{"other":{"_0":"AXCustom"}}}"#) == .other("AXCustom"))
    }

    @Test("A query with role hints is hand-writable")
    func queryIsHandWritable() throws {
        // The shape a browser or editor bridge author has to produce for the most common call
        // there is — finding an element by role.
        let query = try decoder.decode(ElementQuery.self, from: Data(#"""
        {"text":"Continue","roleHints":["button"],"requireEnabled":true,"requireVisible":true,
         "requireActionable":true,"minimumScore":0.55,"limit":10}
        """#.utf8))
        #expect(query.roleHints == [.button])
        #expect(query.text == "Continue")
    }
}

// MARK: - Roles the perception layer never probes for actions

/// Listing an element's accessibility actions costs a separate IPC round trip per element, so
/// the macOS perception layer spends it only on roles that can plausibly carry one. That makes
/// an empty action list ambiguous — "asked and got nothing" for a button, "never asked" for a
/// static text — and `requireActionable` has to read it the same way the walker wrote it.
@Suite("Actionability of roles that are never probed")
struct UnprobedActionabilityTests {
    let finder = SemanticElementFinder()

    private func state(role: ElementRole) -> ComputerState {
        var computerState = ComputerState()
        let window = Fixtures.element(id: "root", role: .window, label: "W", depth: 0, pressable: false)
        let node = Fixtures.element(id: "target", role: role, label: "Open Settings",
                                    parent: "root", pressable: false)
        for element in [window, node] { computerState.elements[element.id] = element }
        return computerState
    }

    @Test("A static text with no actions is still findable when actionable is required")
    func staticTextSurvivesActionableFilter() throws {
        // Web and Electron content routinely makes text pressable without exposing a distinct
        // role. Rejecting it because perception skipped the probe would make those UIs
        // unreachable, which is worse than occasionally offering an element that will not press.
        #expect(!ElementRole.staticText.mayExposeActions)
        let match = finder.findOne(
            ElementQuery(text: "Open Settings", requireActionable: true),
            in: state(role: .staticText)
        )
        #expect(match?.element.id.rawValue == "target")
    }

    @Test("A button that genuinely reported no actions is still rejected")
    func probedButtonWithoutActionsIsRejected() throws {
        // Buttons *are* probed, so an empty list here is a real answer: this element cannot be
        // pressed, and offering it would send the action layer down a tier for nothing.
        #expect(ElementRole.button.mayExposeActions)
        let match = finder.findOne(
            ElementQuery(text: "Open Settings", requireActionable: true),
            in: state(role: .button)
        )
        #expect(match == nil)
    }
}
