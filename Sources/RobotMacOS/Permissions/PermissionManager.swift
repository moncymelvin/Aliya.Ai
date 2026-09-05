import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RobotKit

/// Checks and requests the macOS privacy permissions the robot needs.
///
/// Two things about TCC that shape this design and are worth stating plainly, because they are
/// the most common source of "it worked yesterday" confusion:
///
///  1. Permission is granted to a *code identity*, not to a path. An unsigned binary rebuilt by
///     SwiftPM gets a new identity on almost every build, so the grant appears to evaporate.
///     `Scripts/build-app.sh` ad-hoc signs the bundle with a stable identifier for this reason.
///
///  2. When the robot runs as a CLI from a terminal, the *terminal* is the responsible process.
///     The grant has to be given to Terminal.app or iTerm, and every child it spawns inherits it.
///     `responsibleProcessAdvice()` reports which case applies so the operator is not left
///     guessing which row in System Settings to tick.
public struct PermissionManager: Sendable {
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    // MARK: - Accessibility

    /// Required for: reading any UI tree, performing any AX action, synthesizing input.
    /// Without it the robot has no body at all.
    public func accessibilityStatus() -> PermissionStatus {
        let granted = AXIsProcessTrusted()
        return PermissionStatus(
            kind: .accessibility,
            isGranted: granted,
            canPrompt: !granted,
            detail: granted
                ? "granted"
                : "not granted — required for reading UI and performing actions"
        )
    }

    /// Ask for accessibility, optionally showing the system prompt.
    ///
    /// The prompt appears at most once per code identity; afterwards this silently returns the
    /// existing answer, which is why the CLI also prints the Settings deep link.
    @discardableResult
    public func requestAccessibility(prompt: Bool = true) -> Bool {
        // The SDK exports `kAXTrustedCheckOptionPrompt` as a mutable global, which Swift 6 will
        // not let us read across isolation domains. Its documented value is this literal.
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        let granted = AXIsProcessTrustedWithOptions(options)
        logger.info("permissions", "accessibility check", [
            "granted": "\(granted)",
            "prompted": "\(prompt)",
        ])
        return granted
    }

    // MARK: - Screen recording

    /// Required for: screenshots, and therefore for OCR and any visual perception.
    ///
    /// Deliberately *not* requested at startup. The spec asks for screen recording only when
    /// necessary, and requesting it up front trains users to grant the most invasive permission
    /// for a robot that, by design, should rarely need it.
    public func screenRecordingStatus() -> PermissionStatus {
        let granted = CGPreflightScreenCaptureAccess()
        return PermissionStatus(
            kind: .screenRecording,
            isGranted: granted,
            canPrompt: !granted,
            detail: granted
                ? "granted"
                : "not granted — only needed for OCR and visual fallback"
        )
    }

    @discardableResult
    public func requestScreenRecording() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        logger.info("permissions", "screen recording requested", ["granted": "\(granted)"])
        return granted
    }

    // MARK: - Automation (Apple Events)

    /// Required for: driving an app through AppleScript / Apple Events — the browser and
    /// Terminal.app control paths.
    ///
    /// `AEDeterminePermissionToAutomateTarget` with `askUserIfNeeded: false` is a genuine
    /// preflight: it reports the current answer without triggering a prompt, which is what makes
    /// it safe to call from a status view.
    public func automationStatus(targetBundleIdentifier: String) -> PermissionStatus {
        var address = AEAddressDesc()
        let bundleID = targetBundleIdentifier
        var status: OSStatus = noErr
        let identifierData = Data(bundleID.utf8)
        identifierData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else {
                status = OSStatus(-50) // paramErr
                return
            }
            status = OSStatus(AECreateDesc(typeApplicationBundleID, base, buffer.count, &address))
        }

        guard status == noErr else {
            return PermissionStatus(
                kind: .automation,
                isGranted: false,
                canPrompt: false,
                detail: "could not build Apple Event address for \(bundleID) (OSStatus \(status))"
            )
        }
        defer { AEDisposeDesc(&address) }

        let result = AEDeterminePermissionToAutomateTarget(&address, typeWildCard, typeWildCard, false)

        switch result {
        case noErr:
            return PermissionStatus(kind: .automation, isGranted: true, canPrompt: false,
                                    detail: "granted for \(bundleID)")
        case OSStatus(errAEEventNotPermitted):
            return PermissionStatus(kind: .automation, isGranted: false, canPrompt: false,
                                    detail: "denied for \(bundleID) — enable in System Settings > Privacy & Security > Automation")
        case OSStatus(procNotFound):
            return PermissionStatus(kind: .automation, isGranted: false, canPrompt: true,
                                    detail: "\(bundleID) is not running; cannot determine automation permission yet")
        case -1744: // errAEEventWouldRequireUserConsent
            return PermissionStatus(kind: .automation, isGranted: false, canPrompt: true,
                                    detail: "\(bundleID) will prompt for automation consent on first use")
        default:
            return PermissionStatus(kind: .automation, isGranted: false, canPrompt: true,
                                    detail: "automation status for \(bundleID): OSStatus \(result)")
        }
    }

    // MARK: - Aggregate

    /// Everything the robot needs to run its core loop, with screen recording reported but not
    /// treated as required.
    public func coreStatuses() -> [PermissionStatus] {
        [accessibilityStatus(), screenRecordingStatus()]
    }

    /// The single question the runtime actually gates on at startup.
    public var hasMinimumPermissions: Bool {
        AXIsProcessTrusted()
    }

    public func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw RobotError.permissionDenied(
                .accessibility,
                detail: """
                Accessibility permission is required. \(responsibleProcessAdvice())
                Open: System Settings > Privacy & Security > Accessibility
                """
            )
        }
    }

    /// Gate the pixel paths. Separate from `requireAccessibility` because the two permissions are
    /// genuinely different asks: one lets the robot read structure, the other lets it read the
    /// screen, and a robot that only ever needs the first should never have to request the second.
    public func requireScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw RobotError.permissionDenied(
                .screenRecording,
                detail: """
                Screen Recording permission is required for OCR and visual perception. \(responsibleProcessAdvice())
                Open: System Settings > Privacy & Security > Screen & System Audio Recording
                """
            )
        }
    }

    // MARK: - Guidance

    /// Which application the user actually has to tick in System Settings.
    public func responsibleProcessAdvice() -> String {
        let bundle = Bundle.main
        if let identifier = bundle.bundleIdentifier, bundle.bundlePath.hasSuffix(".app") {
            return "Grant it to \"\(bundle.infoDictionary?["CFBundleName"] as? String ?? identifier)\" (\(identifier))."
        }
        // Running as a bare executable: TCC attributes the request to whatever launched us.
        let parentName = ProcessInfo.processInfo.environment["TERM_PROGRAM"] ?? "your terminal application"
        return """
        This process is running as a plain executable, not an app bundle, so macOS attributes the \
        request to the process that launched it — grant Accessibility to \(parentName). \
        For a stable, separately-listed permission, build the app bundle with Scripts/build-app.sh.
        """
    }

    /// Deep links into the relevant System Settings panes.
    public static func settingsURL(for kind: RobotPermissionKind) -> URL? {
        let anchor: String
        switch kind {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .automation: anchor = "Privacy_Automation"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .fileAccess: anchor = "Privacy_AllFiles"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    @MainActor
    public static func openSettings(for kind: RobotPermissionKind) {
        guard let url = settingsURL(for: kind) else { return }
        NSWorkspace.shared.open(url)
    }
}
