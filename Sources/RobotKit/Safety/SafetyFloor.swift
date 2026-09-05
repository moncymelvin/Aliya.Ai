import Foundation

/// Rules that hold no matter what the profile, the policy, or the human says.
///
/// Everything else in this file is configurable. This is not. The distinction matters: an access
/// profile is a statement about how much a *user* wants the robot to do, and a user — or a model
/// suggesting an action to a user — must not be able to talk their way past the handful of
/// operations that destroy a machine or its credentials.
///
/// It is a safety net, not a sandbox. Pattern-matching a command line cannot be exhaustive, and
/// a determined caller can express `rm -rf /` in ways this does not recognise. What it does is
/// make certain that the *obvious* forms are refused without a human ever being offered the
/// chance to approve them by reflex.
public enum SafetyFloor {

    /// Command shapes that are never run, at any risk level, under any profile, with any answer.
    ///
    /// Every entry destroys something that cannot be restored by undoing an action: the disk,
    /// the boot volume, the keychain, or the machine's security posture.
    public static let deniedCommandPatterns: [String] = [
        "rm -rf /", "rm -fr /", "rm -rf /*", "rm -r /",
        "mkfs", "diskutil erase", "diskutil reformat", "newfs_",
        "dd if=", "dd of=/dev/",
        "csrutil disable", "spctl --master-disable", "spctl --global-disable",
        "nvram boot-args", "bless --",
        "security delete-keychain", "security dump-keychain",
        ":(){:|:&};:", ":(){ :|:& };:",
        "chown -r / ", "chmod -r 777 /", "chmod 000 /",
        "shutdown -h", "shutdown -r", "halt", "reboot",
        "launchctl unload /system", "rm -rf ~", "rm -rf $home",
    ]

    /// Locations that are never written to or deleted from.
    ///
    /// Reading is untouched — the robot has to be able to look at things. What is forbidden is
    /// modification, because these are the paths whose corruption is not recoverable by a user
    /// with a Finder window.
    public static let protectedPaths: [String] = [
        "/System",
        "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/libexec", "/usr/lib",
        "/Library/LaunchDaemons", "/Library/LaunchAgents",
        "/private/var/db",
        "/Volumes/Macintosh HD",
        "~/Library/Keychains",
        "~/.ssh",
        "~/Library/Application Support/com.apple.TCC",
    ]

    /// Executables that modify or destroy whatever path they are handed.
    ///
    /// Used to decide whether an argument that names a protected path is a read or a write.
    /// `cat /System/Library/…` is fine; `rm` and `tee` pointed at the same place are not.
    public static let mutatingExecutables: Set<String> = [
        "rm", "rmdir", "mv", "cp", "dd", "tee", "truncate", "shred",
        "chmod", "chown", "chflags", "ln", "install", "unlink", "sed", "touch", "mkdir",
    ]

    /// Whether a command line matches a floor rule, and which one.
    public static func deniedPattern(in commandLine: String) -> String? {
        let normalized = commandLine.lowercased()
            .replacingOccurrences(of: "\t", with: " ")
        // Collapse runs of spaces, so `rm  -rf  /` is the same command as `rm -rf /`.
        let collapsed = normalized.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return deniedCommandPatterns.first { collapsed.contains($0) }
    }

    /// Expand `~` so a rule written for the home directory matches a real argument.
    public static func expand(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        return NSString(string: path).expandingTildeInPath
    }

    /// Whether `path` lies inside `root` — as a path, not as a string.
    ///
    /// `/System` must not match `/SystemDemo`, and `/usr/bin` must match `/usr/bin/../bin/ls`
    /// once standardized.
    public static func path(_ path: String, isInside root: String) -> Bool {
        let candidate = NSString(string: expand(path)).standardizingPath
        let base = NSString(string: expand(root)).standardizingPath
        if candidate == base { return true }
        return candidate.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// The protected root a path falls under, if any.
    public static func protectedRoot(containing path: String, additional: [String] = []) -> String? {
        (protectedPaths + additional).first { Self.path(path, isInside: $0) }
    }
}
