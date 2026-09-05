import Darwin
import Foundation

/// Sockets handed over by launchd.
///
/// With the `Sockets` key in the LaunchAgent plist, launchd creates, binds, permissions and
/// listens on the socket before the daemon starts, then passes the descriptor in. That removes
/// the entire stale-socket problem class — there is no file for the daemon to find left over
/// from a previous run, because the daemon never created one — and it lets launchd start the
/// daemon on demand when a client first connects.
public enum LaunchdSocket {

    /// Claim the descriptors launchd is holding for a named socket entry.
    ///
    /// Returns `nil` when this process was not started by launchd, which is the normal case for
    /// a development run and for tests. Callers fall back to binding manually.
    public static func activatedDescriptors(named name: String) throws -> [Int32]? {
        var descriptors: UnsafeMutablePointer<Int32>?
        var count: size_t = 0

        // The C signature is `int * _Nonnull * _Nullable`, which Swift imports as a pointer to a
        // *non-optional* pointer. Rebinding an optional is the way to hand it storage it will
        // overwrite, without allocating a placeholder that would then leak.
        let result = withUnsafeMutablePointer(to: &descriptors) { pointer in
            pointer.withMemoryRebound(to: UnsafeMutablePointer<Int32>.self, capacity: 1) { rebound in
                launch_activate_socket(name, rebound, &count)
            }
        }

        switch result {
        case 0:
            guard let descriptors else { return [] }
            defer { free(descriptors) }
            return Array(UnsafeBufferPointer(start: descriptors, count: Int(count)))
        case ESRCH:
            // "No such process": this process has no launchd job, so there is nothing to claim.
            return nil
        case ENOENT:
            // Launched by launchd, but the plist declares no socket by that name. That is a
            // packaging mistake and worth failing loudly rather than silently binding our own.
            throw DaemonError.launchdActivationFailed(
                reason: "launchd job declares no socket named \"\(name)\"",
                errno: result
            )
        default:
            throw DaemonError.launchdActivationFailed(reason: "launch_activate_socket", errno: result)
        }
    }
}
