import ApplicationServices
import CoreGraphics
import Foundation
import RobotKit

/// Thin, typed wrappers over the C Accessibility API.
///
/// Everything above this file works with Swift optionals and `RobotError`; nothing above it
/// sees an `AXError`, an `UnsafeMutablePointer`, or a `CFTypeRef`. Keeping that boundary sharp
/// is what makes the rest of the perception layer readable and testable.
public enum AXBridge {

    // MARK: - Attribute names not exported as constants by the SDK

    // Computed rather than stored: a `CFString` is not `Sendable`, so a `static let` would be
    // a data-race diagnostic. Bridging a Swift string literal is free at these call sites.
    public static var frameAttribute: CFString { "AXFrame" as CFString }
    public static var fullScreenAttribute: CFString { "AXFullScreen" as CFString }
    public static var windowNumberAttribute: CFString { "_AXWindowNumber" as CFString }

    // MARK: - Element construction

    public static func systemWide() -> AXElement {
        AXElement(AXUIElementCreateSystemWide())
    }

    public static func application(pid: pid_t) -> AXElement {
        AXElement(AXUIElementCreateApplication(pid))
    }

    /// Cap how long a single AX call may block.
    ///
    /// This is not optional hygiene. A hung or non-responsive target application will otherwise
    /// block the caller for the system default (around 6 seconds) on *every* attribute read,
    /// and a tree walk performs thousands of them — a single misbehaving app would freeze the
    /// robot for minutes.
    @discardableResult
    public static func setMessagingTimeout(_ element: AXElement, seconds: Float) -> Bool {
        AXUIElementSetMessagingTimeout(element.raw, seconds) == .success
    }

    public static func processIdentifier(of element: AXElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element.raw, &pid) == .success else { return nil }
        return pid
    }

    // MARK: - Raw attribute access

    /// Copy an attribute as an untyped CF value.
    public static func rawAttribute(_ element: AXElement, _ attribute: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element.raw, attribute, &value)
        guard result == .success else { return nil }
        return value
    }

    /// Read many attributes of one element in a single IPC round trip.
    ///
    /// This is what makes a tree walk affordable. `AXUIElementCopyAttributeValue` sends one
    /// synchronous message to the target application *per attribute*, and a normalized node
    /// needs a dozen of them; asking for all of them at once turns ~15 round trips into one.
    /// Over a 3,000-element window that is the difference between seconds and milliseconds.
    ///
    /// Attributes the element does not expose come back as `nil`. The C API substitutes an
    /// `AXValue` carrying an `AXError` for those, which would otherwise be indistinguishable
    /// from a real value to every caller above this line.
    public static func attributes(_ element: AXElement, _ names: [CFString]) -> [CFTypeRef?] {
        var raw: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            element.raw, names as CFArray, AXCopyMultipleAttributeOptions(), &raw
        )
        guard result == .success,
              let array = raw as? [AnyObject],
              array.count == names.count else {
            // Some providers refuse the bulk form. Degrade in speed, never in content.
            return names.map { rawAttribute(element, $0) }
        }
        return array.map { item -> CFTypeRef? in
            let ref = item as CFTypeRef
            if CFGetTypeID(ref) == AXValueGetTypeID(),
               AXValueGetType(unsafeDowncast(ref, to: AXValue.self)) == .axError {
                return nil
            }
            return ref
        }
    }

    // MARK: - Typed reads of an already-copied value
    //
    // The batched read hands back untyped CF values; these turn them into domain types without
    // going back to the application, which is the entire point of batching.

    public static func asString(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let string = value as? String { return string }
        if let attributed = value as? NSAttributedString { return attributed.string }
        return nil
    }

    public static func asBool(_ value: CFTypeRef?) -> Bool? {
        guard let value else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((value as! CFBoolean))
        }
        return (value as? NSNumber)?.boolValue
    }

    public static func asElement(_ value: CFTypeRef?) -> AXElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXElement(unsafeDowncast(value, to: AXUIElement.self))
    }

    public static func asElements(_ value: CFTypeRef?) -> [AXElement] {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let array = value as! CFArray as [AnyObject]
        return array.compactMap { asElement($0 as CFTypeRef) }
    }

    public static func asFrame(_ value: CFTypeRef?) -> RobotRect? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else { return nil }
        return RobotRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }

    /// `AXValue` normalized without a second trip to the application.
    ///
    /// `rawRole` is passed in rather than read, because the caller already has it: checkboxes
    /// and radio buttons report 0/1 as a number, and representing that as a number would make
    /// `elementValueEquals(…, "true")` fail for no good reason.
    public static func asElementValue(_ value: CFTypeRef?, rawRole: String) -> ElementValue? {
        guard let raw = value else { return nil }
        if let string = raw as? String { return .string(string) }
        if let attributed = raw as? NSAttributedString { return .string(attributed.string) }
        if CFGetTypeID(raw) == CFBooleanGetTypeID() {
            return .boolean(CFBooleanGetValue((raw as! CFBoolean)))
        }
        if let number = raw as? NSNumber {
            if rawRole == kAXCheckBoxRole || rawRole == kAXRadioButtonRole {
                return .boolean(number.intValue != 0)
            }
            return .number(number.doubleValue)
        }
        return nil
    }

    public static func attributeNames(_ element: AXElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element.raw, &names) == .success,
              let array = names as? [String] else { return [] }
        return array
    }

    public static func string(_ element: AXElement, _ attribute: CFString) -> String? {
        guard let value = rawAttribute(element, attribute) else { return nil }
        if let string = value as? String { return string }
        // Some apps hand back attributed strings for titles and values.
        if let attributed = value as? NSAttributedString { return attributed.string }
        return nil
    }

    public static func bool(_ element: AXElement, _ attribute: CFString) -> Bool? {
        guard let value = rawAttribute(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            // swiftlint:disable:next force_cast
            return CFBooleanGetValue((value as! CFBoolean))
        }
        return nil
    }

    public static func number(_ element: AXElement, _ attribute: CFString) -> Double? {
        guard let value = rawAttribute(element, attribute), let number = value as? NSNumber else { return nil }
        return number.doubleValue
    }

    public static func integer(_ element: AXElement, _ attribute: CFString) -> Int? {
        number(element, attribute).map(Int.init)
    }

    public static func element(_ element: AXElement, _ attribute: CFString) -> AXElement? {
        guard let value = rawAttribute(element, attribute) else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // The type check above is the safety guarantee; this cast cannot fail after it.
        return AXElement(unsafeDowncast(value, to: AXUIElement.self))
    }

    /// An array attribute, plus the reason it was empty.
    ///
    /// "No windows" and "the application did not answer" are the same empty array to the caller
    /// of `elements`, and telling them apart by asking a second question costs another full
    /// messaging timeout against an application that has already proved it is not answering.
    /// The `AXError` is the answer we were already given.
    public static func elementsResult(
        _ element: AXElement,
        _ attribute: CFString
    ) -> (elements: [AXElement], error: AXError) {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element.raw, attribute, &value)
        guard result == .success, let value, CFGetTypeID(value) == CFArrayGetTypeID() else {
            return ([], result)
        }
        let array = value as! CFArray as [AnyObject]
        return (array.compactMap { asElement($0 as CFTypeRef) }, .success)
    }

    public static func elements(_ element: AXElement, _ attribute: CFString) -> [AXElement] {
        guard let value = rawAttribute(element, attribute) else { return [] }
        guard CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let array = value as! CFArray as [AnyObject]
        return array.compactMap { item in
            let ref = item as CFTypeRef
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return AXElement(unsafeDowncast(ref, to: AXUIElement.self))
        }
    }

    /// Read a bounded slice of an array attribute.
    ///
    /// Matters for tables and outlines: a document outline can advertise tens of thousands of
    /// rows, and copying all of them to find one is a multi-second stall for no benefit.
    public static func elements(
        _ element: AXElement,
        _ attribute: CFString,
        offset: Int,
        maximum: Int
    ) -> [AXElement] {
        var values: CFArray?
        let result = AXUIElementCopyAttributeValues(element.raw, attribute, offset, maximum, &values)
        guard result == .success, let array = values as? [AnyObject] else { return [] }
        return array.compactMap { item in
            let ref = item as CFTypeRef
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return AXElement(unsafeDowncast(ref, to: AXUIElement.self))
        }
    }

    public static func count(_ element: AXElement, _ attribute: CFString) -> Int? {
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(element.raw, attribute, &count) == .success else { return nil }
        return count
    }

    // MARK: - Geometry

    public static func point(_ element: AXElement, _ attribute: CFString) -> CGPoint? {
        guard let value = rawAttribute(element, attribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    public static func size(_ element: AXElement, _ attribute: CFString) -> CGSize? {
        guard let value = rawAttribute(element, attribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    public static func rect(_ element: AXElement, _ attribute: CFString) -> CGRect? {
        guard let value = rawAttribute(element, attribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else { return nil }
        return rect
    }

    /// An element's on-screen rectangle.
    ///
    /// Prefers `AXFrame`, which most modern apps expose as a single value, and falls back to
    /// composing `AXPosition` + `AXSize` — two extra IPC round trips, which is why it is the
    /// fallback rather than the default.
    public static func frame(_ element: AXElement) -> RobotRect? {
        if let rect = rect(element, frameAttribute) {
            return RobotRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
        }
        guard let origin = point(element, kAXPositionAttribute as CFString),
              let size = size(element, kAXSizeAttribute as CFString) else { return nil }
        return RobotRect(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }

    // MARK: - Values

    /// Normalize `AXValue` into the robot's small value vocabulary.
    public static func value(_ element: AXElement) -> ElementValue? {
        guard let raw = rawAttribute(element, kAXValueAttribute as CFString) else { return nil }

        if let string = raw as? String { return .string(string) }
        if let attributed = raw as? NSAttributedString { return .string(attributed.string) }
        if CFGetTypeID(raw) == CFBooleanGetTypeID() {
            return .boolean(CFBooleanGetValue((raw as! CFBoolean)))
        }
        if let number = raw as? NSNumber {
            // Checkboxes and radio buttons report 0/1 as a number; representing that as a
            // number would make `elementValueEquals(..., "true")` fail for no good reason.
            let role = string(element, kAXRoleAttribute as CFString)
            if role == kAXCheckBoxRole || role == kAXRadioButtonRole {
                return .boolean(number.intValue != 0)
            }
            return .number(number.doubleValue)
        }
        return nil
    }

    // MARK: - Actions

    public static func actionNames(_ element: AXElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element.raw, &names) == .success,
              let array = names as? [String] else { return [] }
        // Some apps return descriptive, multi-line action names for toolbar overflow items —
        // AppKit's toolbar does this, embedding target and selector on separate lines. Keeping
        // only the first line stops that from wrecking log formatting downstream.
        return array.compactMap { raw in
            let first = raw.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? raw
            let trimmed = first.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(64))
        }
    }

    public static func actionDescription(_ element: AXElement, action: String) -> String? {
        var description: CFString?
        guard AXUIElementCopyActionDescription(element.raw, action as CFString, &description) == .success
        else { return nil }
        return description as String?
    }

    public static func perform(_ element: AXElement, action: String) throws {
        let result = AXUIElementPerformAction(element.raw, action as CFString)
        guard result == .success else {
            throw RobotError.accessibilityAPIError(
                code: result.rawValue,
                detail: "AXUIElementPerformAction(\(action)) -> \(describe(result))"
            )
        }
    }

    public static func isSettable(_ element: AXElement, _ attribute: CFString) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element.raw, attribute, &settable) == .success else { return false }
        return settable.boolValue
    }

    public static func setValue(_ element: AXElement, _ attribute: CFString, _ value: CFTypeRef) throws {
        let result = AXUIElementSetAttributeValue(element.raw, attribute, value)
        guard result == .success else {
            throw RobotError.accessibilityAPIError(
                code: result.rawValue,
                detail: "AXUIElementSetAttributeValue(\(attribute as String)) -> \(describe(result))"
            )
        }
    }

    public static func elementAtPosition(_ application: AXElement, x: Float, y: Float) -> AXElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application.raw, x, y, &element) == .success,
              let element else { return nil }
        return AXElement(element)
    }

    // MARK: - Diagnostics

    public static func describe(_ error: AXError) -> String {
        switch error {
        case .success: return "success"
        case .failure: return "failure"
        case .illegalArgument: return "illegalArgument"
        case .invalidUIElement: return "invalidUIElement"
        case .invalidUIElementObserver: return "invalidUIElementObserver"
        case .cannotComplete: return "cannotComplete (app busy, hung, or not running)"
        case .attributeUnsupported: return "attributeUnsupported"
        case .actionUnsupported: return "actionUnsupported"
        case .notificationUnsupported: return "notificationUnsupported"
        case .notImplemented: return "notImplemented (app does not implement accessibility)"
        case .notificationAlreadyRegistered: return "notificationAlreadyRegistered"
        case .notificationNotRegistered: return "notificationNotRegistered"
        case .apiDisabled: return "apiDisabled (accessibility permission not granted)"
        case .noValue: return "noValue"
        case .parameterizedAttributeUnsupported: return "parameterizedAttributeUnsupported"
        case .notEnoughPrecision: return "notEnoughPrecision"
        @unknown default: return "unknown(\(error.rawValue))"
        }
    }

    /// Cheap liveness probe for a handle.
    ///
    /// Reading the role is the least expensive attribute call that still forces a round trip to
    /// the target process, so it is the standard way to find out whether a stored handle still
    /// points at something real.
    public static func isAlive(_ element: AXElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element.raw, kAXRoleAttribute as CFString, &value)
        return result == .success
    }
}
