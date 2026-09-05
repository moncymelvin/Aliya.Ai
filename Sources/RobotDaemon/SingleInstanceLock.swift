import Darwin
import Foundation

/// An advisory whole-file lock that guarantees one daemon per user.
///
/// `flock` rather than a pid file: a pid file has to be written, read, checked for staleness and
/// cleaned up, and every one of those steps has a crash window. A `flock` is released by the
/// kernel when the holding process dies, however it dies, so there is no stale state to reason
/// about.
///
/// Under launchd socket activation launchd already guarantees a single instance. This exists for
/// manually started daemons — development runs, and the `--socket` path used by tests — where
/// nothing else is arbitrating.
public final class SingleInstanceLock: @unchecked Sendable {
    private let path: String
    private var descriptor: Int32?
    private let lock = NSLock()

    private init(path: String, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    deinit {
        if let descriptor { close(descriptor) }
    }

    /// Take the lock, or report who has it.
    public static func acquire(at path: String) throws -> SingleInstanceLock {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw DaemonError.socketSetupFailed("open(\(path))", errno: errno)
        }

        // Non-blocking: a second daemon should exit immediately, not queue behind the first.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                throw DaemonError.alreadyRunning(lockPath: path)
            }
            throw DaemonError.socketSetupFailed("flock(\(path))", errno: code)
        }

        // Record the pid for a human reading the file; nothing depends on it being accurate.
        ftruncate(descriptor, 0)
        let pidText = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = pidText.withCString { write(descriptor, $0, strlen($0)) }

        return SingleInstanceLock(path: path, descriptor: descriptor)
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard let descriptor else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        self.descriptor = nil
    }

    public var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return descriptor != nil
    }
}
