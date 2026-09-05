import Foundation

/// Resolves a semantic query to concrete elements in a state snapshot.
///
/// Pure and synchronous: given the same snapshot and query it always returns the same ranking,
/// which is what makes it unit-testable without any permission, any running app, or any model.
/// That property is the point — this is the component that has to be right, because everything
/// the robot does to the computer flows through the element it picks here.
public struct SemanticElementFinder: Sendable {
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    // MARK: - Entry points

    /// All candidates above `query.minimumScore`, best first.
    public func find(_ query: ElementQuery, in state: ComputerState) -> [ElementMatch] {
        // The exact-identity path comes before everything, including candidate filtering: a
        // caller that names a specific element means *that* element, and filters that would
        // exclude it (a link nested inside a heading, say) are not the caller's concern.
        if let wanted = query.elementID, let node = state.elements[wanted] {
            return [ElementMatch(
                element: node, score: 1.0, strategy: .stableIdentifier,
                explanation: "exact element \(wanted.rawValue)"
            )]
        }

        let candidates = filterCandidates(query, in: state)
        guard !candidates.isEmpty else {
            logger.debug("finder", "no candidates survived filtering", ["query": query.describedText])
            return []
        }

        // A developer-assigned identifier is an exact contract; if one is asked for and found,
        // no amount of fuzzy label agreement should be allowed to outrank it.
        if let wanted = query.stableID {
            let exact = candidates.filter { $0.stableID == wanted }
            if !exact.isEmpty {
                return exact.map {
                    ElementMatch(
                        element: $0,
                        score: 1.0,
                        strategy: .stableIdentifier,
                        explanation: "AXIdentifier == \"\(wanted)\""
                    )
                }
            }
        }

        // No text: the query is purely structural (role / value / container). Rank by salience.
        guard let text = query.text, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            return rankStructuralOnly(candidates, query: query, state: state)
        }

        var matches: [ElementMatch] = []
        matches.reserveCapacity(candidates.count)

        for candidate in candidates {
            if let match = score(candidate: candidate, text: text, query: query, state: state) {
                matches.append(match)
            }
        }

        matches.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            // Deterministic tie-breaks, in order of how much they say about salience:
            // shallower elements read as more prominent; smaller ones are more specific than
            // the containers wrapping them; ID keeps the order stable across runs.
            if lhs.element.depth != rhs.element.depth { return lhs.element.depth < rhs.element.depth }
            let lhsArea = lhs.element.frame?.area ?? .greatestFiniteMagnitude
            let rhsArea = rhs.element.frame?.area ?? .greatestFiniteMagnitude
            if lhsArea != rhsArea { return lhsArea < rhsArea }
            return lhs.element.id.rawValue < rhs.element.id.rawValue
        }

        let surviving = matches.filter { $0.score >= query.minimumScore }
        logger.debug("finder", "resolved query", [
            "query": query.describedText,
            "candidates": "\(candidates.count)",
            "matches": "\(surviving.count)",
            "best": surviving.first.map { "\($0.element.compactDescription) @\(String(format: "%.2f", $0.score))" } ?? "none",
        ])
        return Array(surviving.prefix(query.limit))
    }

    /// The single best match, honouring `query.index` when the caller wants the nth.
    public func findOne(_ query: ElementQuery, in state: ComputerState) -> ElementMatch? {
        let results = find(query, in: state)
        if let index = query.index {
            guard index >= 0, index < results.count else { return nil }
            return results[index]
        }
        return results.first
    }

    /// Convenience for `find("continue button")`-style calls.
    public func find(_ phrase: String, in state: ComputerState) -> [ElementMatch] {
        find(ElementQuery.parse(phrase), in: state)
    }

    /// Which strategy a match on a given field represents.
    private static func strategy(forField field: String, exact: Bool) -> MatchStrategy {
        switch field {
        case "label": return exact ? .exactLabel : .fuzzyLabel
        case "description": return .descriptionMatch
        // A fuzzy hit on an identifier is a guess about a developer-chosen string, not the
        // identifier contract that `.stableIdentifier` promises; only an exact hit earns that.
        case "identifier": return exact ? .stableIdentifier : .descriptionMatch
        case "value": return .valueMatch
        case "placeholder": return .placeholderMatch
        case "help": return .helpMatch
        default: return .fuzzyLabel
        }
    }

    // MARK: - Filtering

    private func filterCandidates(_ query: ElementQuery, in state: ComputerState) -> [UIElementNode] {
        var pool: [UIElementNode]

        if let within = query.withinElement {
            pool = state.descendants(of: within)
        } else if let windowID = query.windowID {
            pool = state.elements(in: windowID)
        } else if let appID = query.applicationID {
            pool = state.elements(of: appID)
        } else {
            pool = Array(state.elements.values)
        }

        // A modal is a hard scoping rule, not a preference. While a sheet or alert is up, the
        // window behind it is not clickable, and matching an element there would produce an
        // action that silently does nothing (or worse, lands somewhere unexpected once the
        // modal closes).
        if query.windowID == nil, query.withinElement == nil {
            let modals = state.modalWindows
            if !modals.isEmpty {
                let modalIDs = Set(modals.map(\.id))
                let inModal = pool.filter { $0.windowID.map(modalIDs.contains) ?? false }
                if !inModal.isEmpty { pool = inModal }
            }
        }

        return pool.filter { element in
            if let role = query.role, element.role != role { return false }
            if query.requireEnabled, !element.isEnabled { return false }
            if query.requireVisible, !element.isVisible { return false }
            // An empty action list on a role the perception layer never probes says nothing
            // about the element, so it is judged by its role instead.
            if query.requireActionable, element.actions.isEmpty, !element.role.isTextInput,
               element.role.mayExposeActions { return false }
            if let needle = query.valueContains {
                let haystack = element.value?.stringValue ?? ""
                if !haystack.localizedCaseInsensitiveContains(needle) { return false }
            }
            return true
        }
    }

    // MARK: - Scoring

    private func score(
        candidate: UIElementNode,
        text: String,
        query: ElementQuery,
        state: ComputerState
    ) -> ElementMatch? {
        var best: (score: Double, strategy: MatchStrategy, reason: String)?

        func consider(_ score: Double, _ strategy: MatchStrategy, _ reason: String) {
            if best == nil || score > best!.score {
                best = (score, strategy, reason)
            }
        }

        let normalizedQuery = StringMatching.normalize(text)

        // Tier 1-5 of the spec's resolution order, evaluated over every string the element
        // carries. Two things are decided per field and they are deliberately separate:
        //
        //   - the *score*, from how closely the strings agree, discounted by the field's weight
        //     (a tooltip match is real, but it is not the claim a title match is);
        //   - the *strategy*, from which field agreed.
        //
        // Conflating them is what makes a report say "matched the label exactly" when what
        // actually happened was an exact match on a placeholder — a distinction that matters
        // when someone is working out why the wrong element was picked.
        for field in candidate.searchableStrings {
            let raw = field.text
            let weight = field.weight
            let isLabelField = field.field == "label"

            let quality: Double
            let exactness: MatchStrategy
            var reason: String

            if raw == text {
                quality = MatchStrategy.exactLabel.baseScore
                exactness = .exactLabel
                reason = "\(field.field) == query"
            } else if raw.lowercased() == text.lowercased() {
                quality = MatchStrategy.caseInsensitiveLabel.baseScore
                exactness = .caseInsensitiveLabel
                reason = "\(field.field) matches ignoring case"
            } else if StringMatching.normalize(raw) == normalizedQuery, !normalizedQuery.isEmpty {
                quality = MatchStrategy.normalizedLabel.baseScore
                exactness = .normalizedLabel
                reason = "\(field.field) matches after normalization"
            } else {
                let fuzzy = StringMatching.fuzzyScore(query: text, candidate: raw)
                guard fuzzy > 0.4 else { continue }
                // Only fuzzy matches are capped by the field's ceiling. An *exact* agreement on
                // a weak field is still an exact agreement; it is the weight that discounts it.
                quality = min(Self.strategy(forField: field.field, exact: false).baseScore, fuzzy)
                exactness = .fuzzyLabel
                reason = "\(field.field) fuzzy \(String(format: "%.2f", fuzzy)) vs \"\(raw)\""
            }

            let strategy = isLabelField
                ? exactness
                : Self.strategy(forField: field.field, exact: exactness != .fuzzyLabel)
            consider(quality * weight, strategy, reason)
        }

        // Tier 6: context. An unlabelled control inside a labelled group is extremely common —
        // an anonymous text field inside a "Search" group, an icon button inside a "Sidebar"
        // toolbar. Matching the ancestor is weak evidence, so it is capped low and only used
        // when the element has nothing better.
        if best == nil || best!.score < MatchStrategy.contextualHierarchy.baseScore {
            for ancestor in state.ancestors(of: candidate.id, limit: 6) {
                guard let ancestorLabel = ancestor.label, !ancestorLabel.isEmpty else { continue }
                let fuzzy = StringMatching.fuzzyScore(query: text, candidate: ancestorLabel)
                guard fuzzy > 0.75 else { continue }
                let depthPenalty = 1.0 - (0.12 * Double(max(0, candidate.depth - ancestor.depth - 1)))
                consider(
                    MatchStrategy.contextualHierarchy.baseScore * fuzzy * max(0.5, depthPenalty),
                    .contextualHierarchy,
                    "inside \"\(ancestorLabel)\""
                )
            }
        }

        guard var result = best else { return nil }

        var explanation = result.reason
        var score = result.score

        // Role hints from the phrase ("continue *button*"). A hint hit is a meaningful boost;
        // a hint miss is a real penalty, because asking for a button and getting static text is
        // usually the wrong element rather than a near miss.
        if !query.roleHints.isEmpty {
            if query.roleHints.contains(candidate.role) {
                score = min(1.0, score * 1.10)
                explanation += "; role hint matched"
                if result.strategy == .fuzzyLabel { result.strategy = .roleAndLabel }
            } else if query.roleHints.contains(where: \.isActivatable), candidate.role.isActivatable {
                // Asked for a button, found a link or a menu item: still a control, still
                // plausibly what was meant.
                score *= 0.95
                explanation += "; different but activatable role"
            } else {
                score *= 0.70
                explanation += "; role hint missed (\(candidate.role))"
            }
        }

        // A press-like action available is direct evidence the element is the actionable one
        // rather than its label.
        if candidate.canPerform(.press) {
            score = min(1.0, score * 1.04)
        } else if candidate.role == .staticText, query.roleHints.contains(where: \.isActivatable) {
            score *= 0.75
            explanation += "; static text, not pressable"
        }

        // Big structural containers that happen to inherit a label are a classic false positive.
        if candidate.role.isContainer, !query.roleHints.contains(candidate.role) {
            score *= 0.80
            explanation += "; container penalty"
        }

        if candidate.isFocused {
            score = min(1.0, score * 1.03)
        }

        // Elements in the frontmost app are far more likely to be what the user meant than
        // identically-labelled ones in a background app.
        if query.applicationID == nil, let frontmost = state.frontmostApplication {
            if candidate.applicationID != frontmost {
                score *= 0.85
                explanation += "; background app"
            }
        }

        // Tier 7 of the resolution order, applied as a modifier: spatial proximity to a named
        // anchor ("the field next to 'Email'").
        if let nearText = query.nearText, let candidateFrame = candidate.frame {
            let anchors = state.elements.values.filter { anchor in
                guard let label = anchor.label else { return false }
                return StringMatching.fuzzyScore(query: nearText, candidate: label) > 0.85
            }
            if let nearest = anchors.compactMap({ $0.frame }).map({ $0.centerDistance(to: candidateFrame) }).min() {
                let proximity = max(0.0, 1.0 - (nearest / 400.0))
                score = min(1.0, score * (0.85 + 0.30 * proximity))
                explanation += "; \(Int(nearest))pt from \"\(nearText)\""
            } else {
                score *= 0.90
                explanation += "; anchor \"\(nearText)\" not found"
            }
        }

        // Perception confidence is part of the answer, not a footnote: a match derived from OCR
        // cannot be as trustworthy as the same match derived from the accessibility tree.
        score *= (0.85 + 0.15 * candidate.provenance.confidence)

        return ElementMatch(
            element: candidate,
            score: min(1.0, max(0.0, score)),
            strategy: result.strategy,
            explanation: explanation
        )
    }

    /// Ranking for queries with no text: "any enabled button in this window".
    private func rankStructuralOnly(
        _ candidates: [UIElementNode],
        query: ElementQuery,
        state: ComputerState
    ) -> [ElementMatch] {
        let matches = candidates.map { candidate -> ElementMatch in
            var score = MatchStrategy.roleOnly.baseScore
            var explanation = "structural match on role \(candidate.role)"
            if query.roleHints.contains(candidate.role) {
                score += 0.25
                explanation += "; role hint matched"
            }
            if candidate.isFocused { score += 0.10; explanation += "; focused" }
            if candidate.canPerform(.press) { score += 0.05 }
            score *= (0.85 + 0.15 * candidate.provenance.confidence)
            return ElementMatch(
                element: candidate,
                score: min(1.0, score),
                strategy: .roleOnly,
                explanation: explanation
            )
        }
        .sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.0001 { return lhs.score > rhs.score }
            if lhs.element.depth != rhs.element.depth { return lhs.element.depth < rhs.element.depth }
            let lhsTop = lhs.element.frame?.minY ?? .greatestFiniteMagnitude
            let rhsTop = rhs.element.frame?.minY ?? .greatestFiniteMagnitude
            if lhsTop != rhsTop { return lhsTop < rhsTop }
            return lhs.element.id.rawValue < rhs.element.id.rawValue
        }

        return Array(matches.filter { $0.score >= query.minimumScore }.prefix(query.limit))
    }
}
