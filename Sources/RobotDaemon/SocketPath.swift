import Darwin
import Foundation
import RobotKit

/// Where the control socket lives, and the rules about that location.
public enum SocketPath {

    /// `sockaddr_un.sun_path` is a fixed 104-byte buffer on macOS. A path that does not fit is
    /// silently truncated by `bind()`, which produces a socket at a *different* path than the one
    /// asked for — the daemon then listens somewhere no client will look, with no error anywhere.
    /// Checking up front turns that into a clear refusal.
    public static let maximumPathBytes = 104

    public static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AIRobot", isDirectory: true)
    }

    public static func defaultSocketPath() -> String {
        defaultDirectory().appendingPathComponent("control.sock").path
    }

    public static func defaultLockPath() -> String {
        defaultDirectory().appendingPathComponent("daemon.lock").path
    }

    /// Confirm a path can actually be bound.
    public static func validate(_ path: String) throws {
        let byteCount = path.utf8.count
        guard byteCount > 0 else {
            throw DaemonError.invalidSocketPath(path, reason: "path is empty")
        }
        // The buffer must hold the bytes plus a NUL terminator.
        guard byteCount < maximumPathBytes else {
            throw DaemonError.invalidSocketPath(
                path,
                reason: "path is \(byteCount) bytes; sun_path holds \(maximumPathBytes - 1) plus a terminator"
            )
        }
    }

    /// Create the containing directory with owner-only permissions.
    ///
    /// `0700` is the first line of the access control: a socket in a world-readable directory is
    /// connectable by every user on the machine. The mode is applied even when the directory
    /// already exists, because an install that once created it more loosely should be corrected
    /// rather than trusted.
    @discardableResult
    public static func prepareDirectory(for socketPath: String) throws -> URL {
        let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return directory
    }

    /// Whether something is already listening at this path.
    ///
    /// Used only on the manual-bind path. Under launchd socket activation the socket is created
    /// and owned by launchd, so there is no stale-socket case to reason about at all — which is
    /// the main reason that path is the default.
    public static func isSocketLive(at path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard fillPath(path, into: &address) else { return false }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // A successful connect means a live owner; ECONNREFUSED means the file outlived its
        // process and can be replaced.
        return connected == 0
    }

    /// Copy a Swift string into `sun_path`, returning false if it does not fit.
    static func fillPath(_ path: String, into address: inout sockaddr_un) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.count < maximumPathBytes else { return false }

        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return true
    }
}
