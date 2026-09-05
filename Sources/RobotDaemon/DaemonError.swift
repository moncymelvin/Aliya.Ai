import Foundation
import RobotIPC

/// Failures in daemon startup and connection handling.
public enum DaemonError: Error, Sendable, CustomStringConvertible {
    case invalidSocketPath(String, reason: String)
    case alreadyRunning(lockPath: String)
    case socketSetupFailed(String, errno: Int32)
    case launchdActivationFailed(reason: String, errno: Int32)
    case notLaunchedByLaunchd
    case peerRejected(PeerIdentity, reason: PeerDenialReason, detail: String)
    case handshakeTimedOut(seconds: Double)
    case shuttingDown

    public var description: String {
        switch self {
        case .invalidSocketPath(let path, let reason):
            return "invalid socket path \(path): \(reason)"
        case .alreadyRunning(let lockPath):
            return "another daemon already holds \(lockPath)"
        case .socketSetupFailed(let step, let code):
            return "\(step) failed: \(String(cString: strerror(code))) (errno \(code))"
        case .launchdActivationFailed(let reason, let code):
            return "launchd socket activation failed: \(reason) (errno \(code))"
        case .notLaunchedByLaunchd:
            return "not launched by launchd; no activated socket is available"
        case .peerRejected(let peer, let reason, let detail):
            // The full detail goes here, to the daemon's own log. The peer is told only
            // "unauthorized" — naming the failed check would be free reconnaissance.
            return "rejected peer [\(peer.describedText)]: \(reason.rawValue) — \(detail)"
        case .handshakeTimedOut(let seconds):
            return "peer did not complete the handshake within \(seconds)s"
        case .shuttingDown:
            return "daemon is shutting down"
        }
    }
}
