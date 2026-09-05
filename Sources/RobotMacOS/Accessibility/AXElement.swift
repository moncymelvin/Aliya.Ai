import ApplicationServices
import Foundation

/// A `Sendable` wrapper around `AXUIElement`.
///
/// `AXUIElement` is an immutable CoreFoundation handle and the Accessibility client API is
/// documented as thread-safe, but CF types carry no `Sendable` conformance, so the compiler
/// cannot see that. `@unchecked Sendable` is the accurate statement here: the wrapper is a
/// `let`-only value over an immutable handle, and nothing in this module mutates it.
///
/// Handles are still *ephemeral* — they go stale when the owning view is recycled. That is a
/// liveness problem, not a concurrency one, and it is solved separately by `AXElementIndex`.
public struct AXElement: @unchecked Sendable, Hashable {
    public let raw: AXUIElement

    public init(_ raw: AXUIElement) {
        self.raw = raw
    }

    public static func == (lhs: AXElement, rhs: AXElement) -> Bool {
        CFEqual(lhs.raw, rhs.raw)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(raw))
    }
}
