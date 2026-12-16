using System.Text.RegularExpressions;

namespace AIRobot.Core;

public enum ElementVerb { Press, Focus, SetText, Select, Toggle, Expand, Collapse, RightClick, DoubleClick, Hover, ScrollIntoView }

public enum MouseButton { Left, Right, Middle }

/// <summary>
/// Everything the robot needs from an operating system. The Windows implementation lives in
/// AIRobot.Win; tests supply a fake. Methods return a short human-readable account of what was
/// done and how ("invoked via UI Automation", "clicked at 640,410"), and throw on failure.
/// </summary>
public interface IDesktop
{
    string PlatformName { get; }
    /// <summary>Whether falling back to synthesized mouse/keyboard input is allowed (set from the access profile).</summary>
    bool AllowRawInput { get; set; }

    Task<ComputerState> ObserveAsync(ObserveScope scope, CancellationToken ct);
    Task<string> ActOnElementAsync(UiElement element, ElementVerb verb, string? argument, CancellationToken ct);
    Task<string> TypeTextAsync(string text, CancellationToken ct);
    Task<string> PressKeysAsync(IReadOnlyList<KeyChord> sequence, CancellationToken ct);
    Task<string> OpenUrlAsync(string url, string? application, CancellationToken ct);
    Task<string> SelectMenuAsync(string? application, IReadOnlyList<string> path, CancellationToken ct);
    Task<string> LaunchAsync(string application, string? arguments, CancellationToken ct);
    Task<string> ClickAtAsync(int x, int y, MouseButton button, int clicks, CancellationToken ct);
    Task<string> MoveMouseAsync(int x, int y, CancellationToken ct);
    Task<string> DragAsync(int fromX, int fromY, int toX, int toY, double seconds, CancellationToken ct);
    Task<string> ScrollAsync(UiElement? element, int? x, int? y, string direction, int amount, CancellationToken ct);
    Task<string> WindowCommandAsync(string operation, string target, Rect? bounds, CancellationToken ct);
    Task<IReadOnlyList<ProcessInfo>> ListProcessesAsync(string? filter, CancellationToken ct);
    Task<string> KillProcessAsync(string target, CancellationToken ct);
    Task<string?> GetClipboardAsync(CancellationToken ct);
    Task<string> SetClipboardAsync(string text, CancellationToken ct);
    Task<ScreenImage> CaptureAsync(Rect? region, int maxLongestEdge, CancellationToken ct);
    Task<IReadOnlyList<OcrLine>> RecognizeTextAsync(Rect? region, CancellationToken ct);
    Task<string> DescribeSystemAsync(CancellationToken ct);
    Task<IReadOnlyList<string>> DiagnoseAsync(CancellationToken ct);
}

/// <summary>The human at the desk, asked before a risky action.</summary>
public interface IApprover
{
    Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct);
}

public sealed record ApprovalRequest(string Action, RiskLevel Risk, string Reason);

/// <summary>Approves nothing. For read-only use and for tests.</summary>
public sealed class DenyAllApprover : IApprover
{
    public Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct) => Task.FromResult(false);
}

/// <summary>Approves everything. Tests only.</summary>
public sealed class AllowAllApprover : IApprover
{
    public Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct) => Task.FromResult(true);
}

/// <summary>Asks on the console (y/N). For interactive CLI use.</summary>
public sealed class ConsoleApprover : IApprover
{
    private readonly SemaphoreSlim _one = new(1, 1);

    public async Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct)
    {
        await _one.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            Console.Error.WriteLine();
            Console.Error.WriteLine($"AIRobot wants to: {request.Action}");
            Console.Error.WriteLine($"Risk: {request.Risk} — {request.Reason}");
            Console.Error.Write("Allow? [y/N] ");
            var line = await Task.Run(Console.ReadLine, ct).ConfigureAwait(false);
            return line?.Trim().ToLowerInvariant() is "y" or "yes";
        }
        finally { _one.Release(); }
    }
}

/// <summary>A key chord: modifiers plus one key, with names normalized ("cmd" means ctrl on Windows).</summary>
public sealed record KeyChord(IReadOnlyList<string> Modifiers, string Key)
{
    public override string ToString() => string.Join("+", Modifiers.Append(Key));

    private static readonly Dictionary<string, string> ModifierNames = new(StringComparer.OrdinalIgnoreCase)
    {
        ["ctrl"] = "ctrl", ["control"] = "ctrl", ["ctl"] = "ctrl", ["cmd"] = "ctrl", ["command"] = "ctrl", ["⌘"] = "ctrl",
        ["alt"] = "alt", ["option"] = "alt", ["opt"] = "alt", ["menu"] = "alt", ["⌥"] = "alt",
        ["shift"] = "shift", ["⇧"] = "shift",
        ["win"] = "win", ["windows"] = "win", ["super"] = "win", ["meta"] = "win", ["start"] = "win",
    };

    private static readonly Dictionary<string, string> KeyNames = new(StringComparer.OrdinalIgnoreCase)
    {
        ["return"] = "enter", ["enter"] = "enter", ["esc"] = "escape", ["escape"] = "escape", ["del"] = "delete",
        ["delete"] = "delete", ["ins"] = "insert", ["insert"] = "insert", ["bksp"] = "backspace", ["backspace"] = "backspace",
        ["back"] = "backspace", ["space"] = "space", ["spacebar"] = "space", ["tab"] = "tab", ["home"] = "home", ["end"] = "end",
        ["pgup"] = "pageup", ["pageup"] = "pageup", ["page_up"] = "pageup", ["pgdn"] = "pagedown", ["pagedown"] = "pagedown",
        ["page_down"] = "pagedown", ["up"] = "up", ["down"] = "down", ["left"] = "left", ["right"] = "right",
        ["arrowup"] = "up", ["arrowdown"] = "down", ["arrowleft"] = "left", ["arrowright"] = "right",
        ["prtsc"] = "printscreen", ["printscreen"] = "printscreen", ["print_screen"] = "printscreen",
        ["capslock"] = "capslock", ["numlock"] = "numlock", ["scrolllock"] = "scrolllock", ["pause"] = "pause",
        ["apps"] = "apps", ["contextmenu"] = "apps", ["context_menu"] = "apps",
        ["volumeup"] = "volumeup", ["volumedown"] = "volumedown", ["volumemute"] = "volumemute", ["mute"] = "volumemute",
        ["playpause"] = "playpause", ["mediaplaypause"] = "playpause", ["nexttrack"] = "nexttrack", ["prevtrack"] = "prevtrack",
        ["plus"] = "plus", ["minus"] = "minus", ["comma"] = "comma", ["period"] = "period", ["dot"] = "period",
        ["slash"] = "slash", ["backslash"] = "backslash", ["semicolon"] = "semicolon", ["quote"] = "quote",
        ["backtick"] = "backtick", ["grave"] = "backtick", ["equals"] = "equals", ["equal"] = "equals",
        ["bracketleft"] = "bracketleft", ["bracketright"] = "bracketright",
    };

    public static bool IsKnownKeyName(string key)
    {
        var k = key.Trim();
        return KeyNames.ContainsKey(k) || Regex.IsMatch(k, @"^(f([1-9]|1\d|2[0-4])|numpad\d)$", RegexOptions.IgnoreCase);
    }

    /// <summary>Parses "ctrl+shift+p", "Enter", "win+r". Returns null when there is no key.</summary>
    public static KeyChord? Parse(string text)
    {
        var raw = text.Trim();
        if (raw.Length == 0) return null;
        // A literal "+" key: "ctrl++" or "+".
        var parts = raw == "+" ? new List<string> { "+" } : raw.Replace("++", "+plus").Split('+', StringSplitOptions.TrimEntries).ToList();
        var modifiers = new List<string>();
        string? key = null;
        foreach (var p in parts.Where(p => p.Length > 0))
        {
            if (ModifierNames.TryGetValue(p, out var m) && key is null) { if (!modifiers.Contains(m)) modifiers.Add(m); continue; }
            key = NormalizeKey(p);
        }
        if (key is null)
        {
            // "ctrl" alone: press and release the modifier itself.
            if (modifiers.Count == 0) return null;
            key = modifiers[^1];
            modifiers.RemoveAt(modifiers.Count - 1);
        }
        return new KeyChord(modifiers, key);
    }

    /// <summary>Parses a sequence such as "ctrl+k ctrl+s" or "alt, f, s" into chords pressed in order.</summary>
    public static List<KeyChord> ParseSequence(string text)
    {
        var t = Regex.Replace(text.Trim(), @"\bpage\s+(up|down)\b", "page$1", RegexOptions.IgnoreCase);
        t = Regex.Replace(t, @"\bprint\s+screen\b", "printscreen", RegexOptions.IgnoreCase);
        t = Regex.Replace(t, @"\s*\+\s*", "+");
        var chords = new List<KeyChord>();
        foreach (var piece in t.Split(new[] { ' ', ',' }, StringSplitOptions.RemoveEmptyEntries))
        {
            var chord = Parse(piece);
            if (chord is not null) chords.Add(chord);
        }
        return chords;
    }

    private static string NormalizeKey(string p)
    {
        if (KeyNames.TryGetValue(p, out var k)) return k;
        if (ModifierNames.TryGetValue(p, out var m)) return m;
        return p.Length == 1 ? p.ToLowerInvariant() : p.ToLowerInvariant();
    }
}
