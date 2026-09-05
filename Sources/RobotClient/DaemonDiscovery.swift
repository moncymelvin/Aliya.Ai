import Darwin
import Foundation
import RobotIPC

/// Is a daemon actually there?
public enum DaemonDiscovery {

    public enum Availability: Sendable, Hashable, CustomStringConvertible {
        case available
        /// No socket file at all — the daemon has never run, or is not installed.
        case notInstalled(path: String)
        /// A socket file exists but nothing is listening: a daemon that crashed, or one whose
        /// launchd job is loaded but stopped.
        case notRunning(path: String)
        case unreachable(path: String, detail: String)

        public var isAvailable: Bool {
            if case .available = self { return true }
            return false
        }

        public var description: String {
            switch self {
            case .available: return "available"
            case .notInstalled(let path): return "no socket at \(path)"
            case .notRunning(let path): return "socket at \(path) has no listener"
            case .unreachable(let path, let detail): return "\(path): \(detail)"
            }
        }
    }

    /// Probe the socket without completing a handshake.
    ///
    /// A connect is enough to distinguish "nothing there" from "something is listening", and it
    /// costs nothing. Deliberately does *not* handshake: mode selection should not depend on the
    /// daemon being willing to talk to us, only on it existing. A daemon that refuses our
    /// signature is a different failure, and one that must be reported rather than silently
    /// turned into an embedded fallback.
    public static func probe(socketPath: String = SocketLocation.defaultSocketPath) -> Availability {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return .notInstalled(path: socketPath)
        }

        do {
            let transport = try UnixSocketTransport.connect(to: socketPath)
            transport.closeNow()
            return .available
        } catch {
            let detail = (error as? RPCTransportError)?.description ?? "\(error)"
            // ECONNREFUSED against an existing file is the signature of a dead daemon.
            if detail.localizedCaseInsensitiveContains("connection refused") {
                return .notRunning(path: socketPath)
            }
            return .unreachable(path: socketPath, detail: detail)
        }
    }
}
