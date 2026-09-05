import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RobotKit
@testable import RobotMacOS

/// The decoders that turn a batched accessibility read into domain values.
///
/// `AXUIElementCopyMultipleAttributeValues` hands back untyped CF values and substitutes an
/// `AXValue` carrying an `AXError` for attributes the element does not expose. Getting that
/// distinction wrong would give every unlabelled element a bogus label, so it is pinned here
/// rather than left to a live app to reveal.
@Suite("Batched accessibility value decoding")
struct AXBridgeValueTests {

    private func errorSentinel(_ error: AXError = .attributeUnsupported) -> CFTypeRef {
        var value = error
        return AXValueCreate(.axError, &value)!
    }

    @Test("Strings decode, including attributed ones")
    func strings() {
        #expect(AXBridge.asString("Save" as CFString) == "Save")
        #expect(AXBridge.asString(NSAttributedString(string: "Save") as CFTypeRef) == "Save")
        #expect(AXBridge.asString(nil) == nil)
    }

    @Test("Booleans decode from both CFBoolean and NSNumber")
    func booleans() {
        #expect(AXBridge.asBool(kCFBooleanTrue) == true)
        #expect(AXBridge.asBool(kCFBooleanFalse) == false)
        #expect(AXBridge.asBool(NSNumber(value: 1)) == true)
        #expect(AXBridge.asBool(nil) == nil)
    }

    @Test("A frame decodes from an AXValue rectangle")
    func frames() throws {
        var rect = CGRect(x: 10, y: 20, width: 30, height: 40)
        let value = try #require(AXValueCreate(.cgRect, &rect))
        let frame = try #require(AXBridge.asFrame(value))
        #expect(frame == RobotRect(x: 10, y: 20, width: 30, height: 40))
        #expect(AXBridge.asFrame("not a rect" as CFString) == nil)
    }

    @Test("Checkbox values become booleans, other numbers stay numbers")
    func checkboxValues() {
        #expect(AXBridge.asElementValue(NSNumber(value: 1), rawRole: kAXCheckBoxRole) == .boolean(true))
        #expect(AXBridge.asElementValue(NSNumber(value: 0), rawRole: kAXRadioButtonRole) == .boolean(false))
        #expect(AXBridge.asElementValue(NSNumber(value: 42), rawRole: kAXSliderRole) == .number(42))
        #expect(AXBridge.asElementValue("hello" as CFString, rawRole: kAXTextFieldRole) == .string("hello"))
    }

    @Test("The AXError sentinel is not mistaken for a value")
    func errorSentinelIsNotAValue() {
        // This is the trap the batched read sets: every unsupported attribute comes back as a
        // live CF object, not as null.
        let sentinel = errorSentinel()
        #expect(AXBridge.asString(sentinel) == nil)
        #expect(AXBridge.asFrame(sentinel) == nil)
        #expect(AXBridge.asElement(sentinel) == nil)
        #expect(AXBridge.asElements(sentinel).isEmpty)
        #expect(AXBridge.asElementValue(sentinel, rawRole: kAXButtonRole) == nil)
    }

    @Test("A real batched read strips the error sentinel")
    func batchedReadStripsSentinels() {
        // The system-wide element answers for focus and nothing else; asking it for a title is
        // the cheapest way to see a real unsupported attribute come back from the C API.
        let system = AXBridge.systemWide()
        let values = AXBridge.attributes(system, [
            kAXRoleAttribute as CFString,
            "AXDefinitelyNotAnAttribute" as CFString,
        ])
        #expect(values.count == 2)
        #expect(values[1] == nil)
    }
}
