using System.Text.RegularExpressions;

namespace AIRobot.Core;

/// <summary>How much an action could cost if it turns out to be wrong. Drives the approval gate.</summary>
public enum RiskLevel
{
    /// <summary>Reading, focusing, navigating. Reversible and invisible.</summary>
    Low = 0,
    /// <summary>Typing, pressing, running an ordinary command. Reversible with effort.</summary>
    Medium = 1,
    /// <summary>Deleting, sending, killing, changing system settings. Hard to undo or visible to others.</summary>
    High = 2,
    /// <summary>Money, accounts, power state, download-and-execute. Never auto-approved, under any profile.</summary>
    Critical = 3,
}

/// <summary>
/// How much of the machine the robot may touch without asking. A profile can only narrow: nothing
/// here loosens <see cref="SafetyFloor"/>, and no profile auto-approves a critical action.
/// </summary>
public sealed record AccessProfile
{
    public string Name { get; init; } = "trusted";
    private readonly RiskLevel _autoApprove = RiskLevel.Medium;
    /// <summary>Risk at or below which the robot proceeds without asking. Clamped to High.</summary>
    public RiskLevel AutoApproveUpTo { get => _autoApprove; init => _autoApprove = value > RiskLevel.High ? RiskLevel.High : value; }
    public bool AllowsShell { get; init; } = true;
    /// <summary>Whether raw mouse/keyboard synthesis is permitted (as opposed to UI Automation patterns only).</summary>
    public bool AllowsRawInput { get; init; } = true;
    public int ActionsPerMinute { get; init; } = 600;
    public int RiskyActionsPerMinute { get; init; } = 120;

    public static readonly AccessProfile ReadOnly = new()
    {
        Name = "read-only", AutoApproveUpTo = RiskLevel.Low, AllowsShell = false, AllowsRawInput = false,
        ActionsPerMinute = 240, RiskyActionsPerMinute = 0,
    };
    public static readonly AccessProfile Guarded = new()
    {
        Name = "guarded", AutoApproveUpTo = RiskLevel.Low, ActionsPerMinute = 240, RiskyActionsPerMinute = 30,
    };
    public static readonly AccessProfile Trusted = new()
    {
        Name = "trusted", AutoApproveUpTo = RiskLevel.Medium, ActionsPerMinute = 600, RiskyActionsPerMinute = 120,
    };
    /// <summary>Everything short of critical runs without a prompt. For a machine the user has handed over.</summary>
    public static readonly AccessProfile Full = new()
    {
        Name = "full", AutoApproveUpTo = RiskLevel.High, ActionsPerMinute = 1200, RiskyActionsPerMinute = 600,
    };

    public static readonly IReadOnlyList<AccessProfile> Presets = new[] { ReadOnly, Guarded, Trusted, Full };

    public static AccessProfile? Named(string? name)
    {
        var n = name?.Trim().ToLowerInvariant();
        if (n is "readonly" or "read_only") n = "read-only";
        return Presets.FirstOrDefault(p => p.Name == n);
    }

    public bool NeedsApproval(RiskLevel risk) => risk == RiskLevel.Critical || risk > AutoApproveUpTo;
}

/// <summary>
/// Rules that hold no matter the profile, the policy, or the answer to a prompt. A safety net, not
/// a sandbox: pattern-matching a command line cannot be exhaustive. What it guarantees is that the
/// obvious forms of machine-destroying commands are refused without a person ever being offered
/// the chance to approve them by reflex.
/// </summary>
public static class SafetyFloor
{
    /// <summary>Substrings (lower-case, whitespace-collapsed) that are never run.</summary>
    public static readonly IReadOnlyList<string> DeniedPatterns = new[]
    {
        // Disks, partitions, boot.
        "format-volume", "clear-disk", "initialize-disk", "remove-partition", "diskpart",
        "bcdedit", "bootrec", "bcdboot", "mountvol /d",
        // Backups and shadow copies (the ransomware playbook).
        "vssadmin delete shadows", "vssadmin resize shadowstorage", "shadowcopy delete", "wbadmin delete",
        "cipher /w",
        // Security posture.
        "-disablerealtimemonitoring", "disableantispyware", "set-mppreference -disable",
        "advfirewall set allprofiles state off", "advfirewall set currentprofile state off",
        "set-netfirewallprofile -enabled false", "set-netfirewallprofile -all -enabled false",
        "enablelua", "consentpromptbehavioradmin",
        // Credential theft.
        "mimikatz", "sekurlsa", "lsadump", "reg save hklm\\sam", "reg save hklm\\security", "reg save hklm\\system",
        "ntdsutil", "comsvcs.dll, minidump", "comsvcs.dll minidump", "procdump -ma lsass", "procdump64 -ma lsass",
        // Covering tracks.
        "wevtutil cl", "clear-eventlog", "remove-eventlog", "fsutil usn deletejournal",
        // Registry hives that boot the machine.
        "reg delete hklm\\system", "reg delete hklm\\software\\microsoft\\windows nt",
        "remove-item hklm:\\system", "remove-item -path hklm:\\system",
        // Fork bombs and friends.
        ":(){:|:&};:", ":(){ :|:& };:", "%0|%0",
    };

    private static readonly Regex FormatDrive = new(@"(^|[\s;&|])format(\.com)?\s+[a-z]:", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    /// <summary>Locations that are never written to or deleted from (reading is fine).</summary>
    public static readonly IReadOnlyList<string> ProtectedPaths = new[]
    {
        @"c:\windows", "%systemroot%", "%windir%", "$env:systemroot", "$env:windir", "${env:systemroot}",
        @"c:\boot", @"c:\bootmgr", @"c:\program files\windowsapps",
        @"\.ssh", @"\appdata\roaming\microsoft\credentials", @"\appdata\local\microsoft\credentials",
        @"\appdata\roaming\microsoft\protect", @"\appdata\local\microsoft\vault",
        @"hklm:\system", @"hklm\system", @"hklm:\sam", @"hklm\sam", @"hklm:\security", @"hklm\security",
        @"hkey_local_machine\system", @"hkey_local_machine\sam",
    };

    /// <summary>Commands that modify whatever path they are handed.</summary>
    public static readonly IReadOnlySet<string> MutatingVerbs = new HashSet<string>
    {
        "remove-item", "rm", "ri", "del", "erase", "rd", "rmdir", "move-item", "mv", "move", "mi",
        "copy-item", "cp", "copy", "cpi", "xcopy", "robocopy", "set-content", "sc", "add-content", "ac",
        "out-file", "clear-content", "clc", "rename-item", "ren", "rni", "takeown", "icacls", "cacls",
        "attrib", "new-item", "ni", "set-item", "si", "set-itemproperty", "sp", "remove-itemproperty", "rp",
        "new-itemproperty", "reg", "set-acl", "fsutil", "mklink", "tee-object", "tee",
    };

    private static readonly IReadOnlySet<string> DeleteVerbs = new HashSet<string>
    {
        "remove-item", "rm", "ri", "del", "erase", "rd", "rmdir",
    };

    /// <summary>Arguments that name a whole drive or a whole profile.</summary>
    private static readonly IReadOnlySet<string> RootTargets = new HashSet<string>
    {
        "c:", @"c:\", "c:/", @"c:\*", "c:/*", @"\", "/", "/*", @"\*", "$env:systemdrive", @"$env:systemdrive\",
        "%systemdrive%", @"%systemdrive%\", "$env:userprofile", @"$env:userprofile\", "%userprofile%",
        @"%userprofile%\", "~", @"~\", "~/", @"c:\users", @"c:\users\", "$home", @"$home\", @"c:\program files",
        @"c:\program files (x86)", @"c:\programdata",
    };

    public static string Collapse(string s) => Regex.Replace(s.ToLowerInvariant(), @"\s+", " ").Trim();

    /// <summary>The floor rule a command (or typed text) violates, or null.</summary>
    public static string? Violation(string commandLine)
    {
        if (string.IsNullOrWhiteSpace(commandLine)) return null;
        var c = Collapse(commandLine);
        var pattern = DeniedPatterns.FirstOrDefault(p => c.Contains(p, StringComparison.Ordinal));
        if (pattern is not null) return $"\"{pattern}\" is refused unconditionally: it destroys something that cannot be undone or disables a protection";
        if (FormatDrive.IsMatch(c)) return "formatting a drive is refused unconditionally";

        foreach (var segment in Segments(c))
        {
            var words = Tokenize(segment);
            if (words.Count == 0) continue;
            var verbIndex = words.FindIndex(w => MutatingVerbs.Contains(StripExe(w)));
            if (verbIndex < 0) continue;
            var verb = StripExe(words[verbIndex]);
            var rest = words.Skip(verbIndex + 1).Select(w => w.Trim('"', '\'')).ToList();

            if (DeleteVerbs.Contains(verb))
            {
                var root = rest.FirstOrDefault(w => RootTargets.Contains(w.TrimEnd(';')));
                if (root is not null) return $"deleting \"{root}\" (a drive root, Program Files or a whole profile) is refused unconditionally";
            }
            var protectedArg = rest.FirstOrDefault(w => ProtectedPaths.Any(p => w.Contains(p, StringComparison.Ordinal)));
            if (protectedArg is not null)
                return $"\"{protectedArg}\" is inside a protected location (Windows, boot, credentials, SSH keys or core registry hives), which the robot may not modify";
        }
        return null;
    }

    internal static IEnumerable<string> Segments(string c) =>
        Regex.Split(c, @"\s*(?:;|&&|\|\||\||&|\r?\n)\s*").Where(s => s.Length > 0);

    internal static List<string> Tokenize(string segment)
    {
        var tokens = new List<string>();
        foreach (Match m in Regex.Matches(segment, @"""[^""]*""|'[^']*'|\S+")) tokens.Add(m.Value);
        return tokens;
    }

    private static string StripExe(string word)
    {
        var w = word.Trim('"', '\'', '(', ')', '{', '}', '&', '.').ToLowerInvariant();
        var slash = Math.Max(w.LastIndexOf('\\'), w.LastIndexOf('/'));
        if (slash >= 0) w = w[(slash + 1)..];
        return w.EndsWith(".exe", StringComparison.Ordinal) ? w[..^4] : w;
    }
}

/// <summary>Estimates the risk of actions from what they are and what they name.</summary>
public static class RiskClassifier
{
    private static readonly string[] ReadOnlyCommandPrefixes =
    {
        "get-", "test-", "select-", "measure-", "where-", "sort-", "format-table", "format-list", "format-wide",
        "out-string", "out-host", "write-output", "write-host", "echo", "dir", "ls", "gci", "cat", "type", "gc",
        "pwd", "cd", "set-location", "sl", "push-location", "pop-location", "whoami", "hostname", "ipconfig",
        "systeminfo", "tasklist", "netstat", "ping", "nslookup", "tracert", "where", "where.exe", "findstr",
        "select-string", "sls", "resolve-path", "$psversiontable", "ver", "tree", "compare-object", "convertto-json",
        "convertfrom-json", "convertto-csv", "group-object", "foreach-object", "%", "?", "help", "man",
        "git status", "git log", "git diff", "git show", "git branch", "git remote", "dotnet --info", "node -v",
        "python --version", "winget list", "winget search", "winget show", "wmic", "driverquery", "query user",
        "net view", "net use", "netsh interface show", "route print", "arp -a", "getmac", "gcm", "gal", "gm",
    };

    private static readonly (Regex pattern, RiskLevel risk, string reason)[] CommandRules =
    {
        (R(@"\b(restart-computer|stop-computer|shutdown(\.exe)?\s|logoff|rundll32\s+user32\.dll,\s*lockworkstation)"), RiskLevel.Critical, "changes the machine's power or session state"),
        (R(@"\bnet\s+(user|localgroup)\b.*\s/add\b|\badd-localgroupmember\b|\bnew-localuser\b|\bset-localuser\b"), RiskLevel.Critical, "creates or changes user accounts"),
        (R(@"(iwr|irm|invoke-webrequest|invoke-restmethod|downloadstring|downloadfile|curl|wget|start-bitstransfer)\b.*\|\s*(iex|invoke-expression)|\biex\b.*(downloadstring|iwr|irm|invoke-webrequest)"), RiskLevel.Critical, "downloads and executes code"),
        (R(@"\bstart-process\b.*-verb\s+runas"), RiskLevel.High, "runs a program as Administrator"),
        (R(@"\b(remove-item|rm|ri|del|erase|rd|rmdir)\b|\bclear-recyclebin\b"), RiskLevel.High, "deletes files"),
        (R(@"\b(stop-process|kill|taskkill|spps)\b"), RiskLevel.High, "terminates processes"),
        (R(@"\b(stop-service|restart-service|set-service|remove-service|new-service|sc(\.exe)?\s+(stop|delete|config|create))\b"), RiskLevel.High, "changes Windows services"),
        (R(@"\b(uninstall-|winget\s+uninstall|msiexec(\.exe)?\s+/x|choco\s+uninstall|remove-appxpackage)"), RiskLevel.High, "uninstalls software"),
        (R(@"\b(winget\s+install|choco\s+install|install-module|install-package|msiexec(\.exe)?\s+/i|add-appxpackage|scoop\s+install)"), RiskLevel.High, "installs software"),
        (R(@"\breg(\.exe)?\s+(add|delete|import|restore)\b.*hk(lm|ey_local_machine)|\b(set|new|remove)-itemproperty\b.*hklm:"), RiskLevel.High, "changes machine-wide registry settings"),
        (R(@"\bset-executionpolicy\b|\bdisable-|\benable-|\bset-netadapter|\bnetsh\s+.*\bset\b|\bset-dnsclient|\bnew-netfirewallrule|\bremove-netfirewallrule"), RiskLevel.High, "changes system configuration"),
        (R(@"\bgit\s+(push\s+.*(--force|-f\b)|reset\s+--hard|clean\s+-[a-z]*f|branch\s+-D)"), RiskLevel.High, "rewrites or discards git history"),
        (R(@"\b(send-mailmessage)\b"), RiskLevel.High, "sends email"),
        (R(@"\b(schtasks(\.exe)?\s+/(create|delete|change)|register-scheduledtask|unregister-scheduledtask)\b"), RiskLevel.High, "changes scheduled tasks"),
        (R(@"\b(clear-content|set-content|out-file|move-item|rename-item|copy-item|robocopy|xcopy)\b"), RiskLevel.Medium, "writes files"),
    };

    private static Regex R(string p) => new(p, RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static (RiskLevel risk, string reason) ForCommand(string command)
    {
        var c = SafetyFloor.Collapse(command);
        if (c.Length == 0) return (RiskLevel.Low, "empty");
        var worst = (risk: RiskLevel.Low, reason: "read-only command");
        foreach (var rule in CommandRules)
        {
            if (rule.pattern.IsMatch(c) && rule.risk > worst.risk) worst = (rule.risk, rule.reason);
        }
        if (worst.risk > RiskLevel.Low) return worst;

        // Low only when every segment starts with a known read-only command.
        foreach (var segment in SafetyFloor.Segments(c))
        {
            var s = segment.TrimStart('(', '{', '@', ' ');
            if (s.StartsWith('$') && !s.StartsWith("$psversiontable", StringComparison.Ordinal) && !s.Contains('=')) continue;
            if (!ReadOnlyCommandPrefixes.Any(p => s.StartsWith(p, StringComparison.Ordinal) && (s.Length == p.Length || !char.IsLetterOrDigit(s[p.Length]) || p.EndsWith('-'))))
                return (RiskLevel.Medium, "runs a command that may change things");
        }
        return worst;
    }

    private static readonly Regex CriticalLabels = R(@"\b(pay|pay now|purchase|buy|buy now|place order|checkout|check out|transfer|wire|donate|subscribe|confirm payment|delete account|close account|factory reset)\b");
    private static readonly Regex HighLabels = R(@"\b(delete|remove|erase|uninstall|discard|send|submit|post|publish|share|reply all|forward|merge|deploy|release|approve|reject|format|reset|wipe|empty|overwrite|replace all|sign out|log out|revoke|archive|move to trash|permanently)\b");

    /// <summary>Risk of pressing a control with this label.</summary>
    public static RiskLevel ForPress(string? label)
    {
        if (string.IsNullOrWhiteSpace(label)) return RiskLevel.Medium;
        if (CriticalLabels.IsMatch(label)) return RiskLevel.Critical;
        if (HighLabels.IsMatch(label)) return RiskLevel.High;
        return RiskLevel.Medium;
    }

    /// <summary>Risk of a key chord. Plain navigation keys are medium like any input; closing/quitting chords are high.</summary>
    public static RiskLevel ForChord(string chord)
    {
        var c = chord.ToLowerInvariant().Replace(" ", "");
        if (c.Contains("ctrl+alt+delete") || c.Contains("ctrl+alt+del")) return RiskLevel.High;
        if (c.Contains("alt+f4") || c.Contains("shift+delete") || c.Contains("shift+del")) return RiskLevel.High;
        if (c.Contains("win+l")) return RiskLevel.High;
        return RiskLevel.Medium;
    }

    private static readonly HashSet<string> ProtectedProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "system", "idle", "smss", "csrss", "wininit", "winlogon", "services", "lsass", "lsaiso", "svchost",
        "dwm", "fontdrvhost", "registry", "memory compression", "secure system", "msmpeng", "sgrmbroker",
    };

    public static bool IsProtectedProcess(string name) => ProtectedProcesses.Contains(name.Replace(".exe", "", StringComparison.OrdinalIgnoreCase));
}

public enum ActionClass { Observe, Ui, RawInput, Shell, System }

/// <summary>
/// The structural gate every action passes before anyone is asked to approve it: profile rules,
/// a per-minute rate limit, and a circuit breaker per action shape. Refusing here, before the
/// prompt, matters — a person asked to approve things the robot was never going to do learns
/// that the prompt is noise.
/// </summary>
public sealed class SafetyGate
{
    private readonly object _lock = new();
    private readonly List<(DateTime at, bool risky)> _recent = new();
    private readonly Dictionary<string, (int failures, DateTime? openedAt)> _breakers = new();
    private readonly Func<DateTime> _clock;

    public int FailureThreshold { get; init; } = 5;
    public TimeSpan Cooldown { get; init; } = TimeSpan.FromSeconds(30);

    public SafetyGate(Func<DateTime>? clock = null) => _clock = clock ?? (() => DateTime.UtcNow);

    public string? Evaluate(AccessProfile profile, ActionClass cls, RiskLevel risk, string breakerKey)
    {
        lock (_lock)
        {
            if (cls == ActionClass.Shell && !profile.AllowsShell)
                return $"the {profile.Name} profile does not permit shell commands";
            if (cls == ActionClass.RawInput && !profile.AllowsRawInput)
                return $"the {profile.Name} profile does not permit raw mouse/keyboard input";

            if (_breakers.TryGetValue(breakerKey, out var b) && b.openedAt is DateTime opened)
            {
                var elapsed = _clock() - opened;
                if (elapsed < Cooldown)
                    return $"this action has failed {b.failures} times in a row; the circuit breaker is open for another {(Cooldown - elapsed).TotalSeconds:0}s. Try a different approach";
                _breakers[breakerKey] = (FailureThreshold - 1, null); // half-open: one attempt
            }

            if (cls == ActionClass.Observe) return null;
            var now = _clock();
            _recent.RemoveAll(r => now - r.at > TimeSpan.FromMinutes(1));
            var isRisky = risk > RiskLevel.Low;
            if (isRisky && profile.RiskyActionsPerMinute == 0)
                return $"the {profile.Name} profile does not take actions that change anything";
            if (_recent.Count >= profile.ActionsPerMinute)
                return $"rate limit: more than {profile.ActionsPerMinute} actions in a minute";
            if (isRisky && _recent.Count(r => r.risky) >= profile.RiskyActionsPerMinute)
                return $"rate limit: more than {profile.RiskyActionsPerMinute} state-changing actions in a minute";
            _recent.Add((now, isRisky));
            return null;
        }
    }

    public void Record(string breakerKey, bool succeeded)
    {
        lock (_lock)
        {
            if (succeeded) { _breakers.Remove(breakerKey); return; }
            var b = _breakers.TryGetValue(breakerKey, out var cur) ? cur : (0, null);
            b.failures++;
            if (b.failures >= FailureThreshold && b.openedAt is null) b.openedAt = _clock();
            _breakers[breakerKey] = b;
        }
    }
}
