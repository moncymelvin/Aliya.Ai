import Foundation
import RobotKit

public struct StateSnapshotParams: Sendable, Hashable, Codable {
    /// Restrict the returned state to one application or window. Omit for everything known.
    public var scope: ObserveScope?
    /// Whether to include element trees.
    ///
    /// Defaults to `false`, and that default matters: the skeleton of applications and windows is
    /// a few kilobytes, while the element trees for a busy machine are megabytes. A client that
    /// only wants to render a window list should not pay for the trees, and a client that needs
    /// an element should be asking `state.find` rather than downloading the tree to search it
    /// itself.
    public var includeElements: Bool

    public init(scope: ObserveScope? = nil, includeElements: Bool = false) {
        self.scope = scope
        self.includeElements = includeElements
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scope = try container.decodeIfPresent(ObserveScope.self, forKey: .scope)
        includeElements = try container.decode(Bool.self, forKey: .includeElements, default: false)
    }
}

public struct StateObserveParams: Sendable, Hashable, Codable {
    public var scope: ObserveScope
    public var includeElements: Bool

    public init(scope: ObserveScope, includeElements: Bool = true) {
        self.scope = scope
        self.includeElements = includeElements
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scope = try container.decode(ObserveScope.self, forKey: .scope)
        includeElements = try container.decode(Bool.self, forKey: .includeElements, default: true)
    }
}

public struct StateSnapshotResult: Sendable, Codable {
    /// The generation this snapshot corresponds to. A client that subscribes with this value
    /// receives exactly the changes that happened after it, with no gap and no replay.
    public var generation: UInt64
    public var state: ComputerState
    /// True when element trees were omitted, so a client can tell an empty tree from an
    /// unrequested one.
    public var elementsOmitted: Bool

    public init(generation: UInt64, state: ComputerState, elementsOmitted: Bool = false) {
        self.generation = generation
        self.state = state
        self.elementsOmitted = elementsOmitted
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire, and a peer built against an older
    /// or newer version of this type must still be readable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            generation: try container.decode(UInt64.self, forKey: .generation, default: 0),
            state: try container.decode(ComputerState.self, forKey: .state, default: ComputerState()),
            elementsOmitted: try container.decode(Bool.self, forKey: .elementsOmitted, default: false)
        )
    }
}

public struct StateFindParams: Sendable, Hashable, Codable {
    public var query: ElementQuery
    /// Re-observe before searching. Costs a tree walk; use when the caller knows the UI just
    /// changed and cannot wait for the event to arrive.
    public var refresh: Bool

    public init(query: ElementQuery, refresh: Bool = false) {
        self.query = query
        self.refresh = refresh
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        query = try container.decode(ElementQuery.self, forKey: .query)
        refresh = try container.decode(Bool.self, forKey: .refresh, default: false)
    }
}

public struct StateFindResult: Sendable, Codable {
    public var matches: [ElementMatch]
    public var generation: UInt64
    /// How many elements were considered — the same number that appears in
    /// `RobotError.elementNotFound`, and the first thing to look at when a query finds nothing.
    public var searched: Int

    public init(matches: [ElementMatch], generation: UInt64, searched: Int) {
        self.matches = matches
        self.generation = generation
        self.searched = searched
    }
}
