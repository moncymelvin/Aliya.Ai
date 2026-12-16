using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;

namespace AIRobot.Core;

/// <summary>A rectangle in physical screen pixels, top-left origin (the process is per-monitor DPI aware).</summary>
public readonly record struct Rect(int X, int Y, int Width, int Height)
{
    public int Right => X + Width;
    public int Bottom => Y + Height;
    public int CenterX => X + Width / 2;
    public int CenterY => Y + Height / 2;
    public bool IsEmpty => Width <= 0 || Height <= 0;
    public bool Contains(int x, int y) => x >= X && x < Right && y >= Y && y < Bottom;
    public override string ToString() => $"{X},{Y} {Width}x{Height}";

    /// <summary>Parses "x,y,width,height" (commas or spaces).</summary>
    public static Rect? Parse(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return null;
        var parts = text.Split(new[] { ',', ' ', 'x' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(p => double.TryParse(p, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? (double?)d : null)
            .ToList();
        if (parts.Count != 4 || parts.Any(p => p is null)) return null;
        var r = new Rect((int)parts[0]!.Value, (int)parts[1]!.Value, (int)parts[2]!.Value, (int)parts[3]!.Value);
        return r.IsEmpty ? null : r;
    }
}

/// <summary>
/// Normalized element roles: UI Automation control-type names, lower-cased ("button", "edit",
/// "menuitem", "hyperlink" …). The finder and the summary speak this vocabulary only.
/// </summary>
public static class Roles
{
    public static readonly IReadOnlySet<string> Interactive = new HashSet<string>
    {
        "button", "splitbutton", "edit", "document", "checkbox", "radiobutton", "combobox",
        "hyperlink", "listitem", "menuitem", "tabitem", "treeitem", "dataitem", "slider",
        "spinner", "headeritem", "scrollbar",
    };

    /// <summary>Roles that hold text a person can type into.</summary>
    public static readonly IReadOnlySet<string> TextEntry = new HashSet<string> { "edit", "document", "combobox" };
}

/// <summary>One element of an application's UI, as read from UI Automation.</summary>
public sealed class UiElement
{
    /// <summary>Snapshot-scoped id ("e12"). Valid until the next observation of that window.</summary>
    public string Id { get; set; } = "";
    public string Name { get; init; } = "";
    public string Role { get; init; } = "unknown";
    public string? AutomationId { get; init; }
    public string? ClassName { get; init; }
    public string? HelpText { get; init; }
    /// <summary>Current value (text of a field). Never filled for password fields.</summary>
    public string? Value { get; set; }
    /// <summary>"on", "off" or "indeterminate" for toggles; null otherwise.</summary>
    public string? ToggleState { get; set; }
    public Rect Bounds { get; init; }
    public bool IsEnabled { get; init; } = true;
    public bool IsOffscreen { get; init; }
    public bool IsFocused { get; init; }
    public bool IsPassword { get; init; }
    /// <summary>Top-level window this element belongs to.</summary>
    public long WindowHandle { get; init; }
    /// <summary>The platform's live handle (a UI Automation element). Never serialized.</summary>
    [JsonIgnore] public object? Native { get; init; }

    public bool IsInteractive => Roles.Interactive.Contains(Role);

    public string Describe()
    {
        var sb = new StringBuilder();
        if (!string.IsNullOrEmpty(Id)) sb.Append('[').Append(Id).Append("] ");
        sb.Append(Role);
        if (!string.IsNullOrWhiteSpace(Name)) sb.Append(" \"").Append(Truncate(Name, 80)).Append('"');
        else if (!string.IsNullOrWhiteSpace(AutomationId)) sb.Append(" #").Append(AutomationId);
        if (IsPassword) sb.Append(" (password)");
        else if (!string.IsNullOrEmpty(Value)) sb.Append(" = \"").Append(Truncate(Value.ReplaceLineEndings(" "), 60)).Append('"');
        if (ToggleState is not null) sb.Append(" [").Append(ToggleState).Append(']');
        if (!IsEnabled) sb.Append(" (disabled)");
        if (IsOffscreen) sb.Append(" (offscreen)");
        if (IsFocused) sb.Append(" (focused)");
        return sb.ToString();
    }

    internal static string Truncate(string s, int max) => s.Length <= max ? s : s[..(max - 1)] + "…";
}

/// <summary>A top-level window.</summary>
public sealed class WindowInfo
{
    public long Handle { get; init; }
    public string Title { get; init; } = "";
    public string ClassName { get; init; } = "";
    public int ProcessId { get; init; }
    public string ProcessName { get; init; } = "";
    public string? ExecutablePath { get; init; }
    public Rect Bounds { get; init; }
    public bool IsMinimized { get; init; }
    public bool IsMaximized { get; init; }
    public bool IsForeground { get; init; }
    /// <summary>True when the owning process runs elevated and this one does not: input to it is blocked by Windows (UIPI).</summary>
    public bool IsElevatedAndUnreachable { get; init; }

    public string Describe()
    {
        var sb = new StringBuilder();
        sb.Append('"').Append(UiElement.Truncate(Title, 90)).Append("\"  [").Append(ProcessName)
          .Append(", pid ").Append(ProcessId).Append(", 0x").Append(Handle.ToString("X")).Append(']');
        if (IsMinimized) sb.Append(" (minimized)");
        else sb.Append("  ").Append(Bounds);
        if (IsMaximized) sb.Append(" (maximized)");
        if (IsElevatedAndUnreachable) sb.Append(" (runs as Administrator: AIRobot cannot control it unless AIRobot is also elevated)");
        return sb.ToString();
    }
}

public enum ObserveKind { Windows, Target, Application }

/// <summary>What to observe: just the window list, the window the user is working in, or one application.</summary>
public sealed record ObserveScope(ObserveKind Kind, string? Application = null, bool Detail = false, int MaxElements = 400)
{
    public static readonly ObserveScope WindowsOnly = new(ObserveKind.Windows);
    public static ObserveScope TargetWindow(bool detail = false) => new(ObserveKind.Target, null, detail);
    public static ObserveScope ForApplication(string app, bool detail = false) => new(ObserveKind.Application, app, detail);
}

/// <summary>An immutable snapshot of the desktop.</summary>
public sealed class ComputerState
{
    public DateTimeOffset CapturedAt { get; init; } = DateTimeOffset.Now;
    public IReadOnlyList<WindowInfo> Windows { get; init; } = Array.Empty<WindowInfo>();
    /// <summary>The window Windows reports as foreground (may be the controlling app, e.g. Claude).</summary>
    public WindowInfo? Foreground { get; init; }
    /// <summary>The window actions are aimed at: the foreground window, or the topmost window that is not the controller.</summary>
    public WindowInfo? TargetWindow { get; init; }
    public UiElement? Focused { get; init; }
    public IReadOnlyList<UiElement> Elements { get; init; } = Array.Empty<UiElement>();
    public int TotalElementsScanned { get; init; }
    public string? Note { get; init; }

    public string Summary(int maxElements = 60)
    {
        var sb = new StringBuilder();
        if (Foreground is not null) sb.Append("Foreground: ").AppendLine(Foreground.Describe());
        if (TargetWindow is not null && TargetWindow.Handle != Foreground?.Handle)
            sb.Append("Target window (topmost that is not the controller): ").AppendLine(TargetWindow.Describe());
        if (Focused is not null) sb.Append("Focused element: ").AppendLine(Focused.Describe());

        sb.Append("Windows (").Append(Windows.Count).AppendLine(", front to back):");
        foreach (var w in Windows.Take(30))
            sb.Append(w.IsForeground ? "  * " : "    ").AppendLine(w.Describe());
        if (Windows.Count > 30) sb.Append("    … ").Append(Windows.Count - 30).AppendLine(" more");

        if (Elements.Count > 0)
        {
            // Interactive, visible elements first: they are what an action can name.
            var ordered = Elements
                .Select((e, index) => (e, index))
                .OrderBy(p => p.e.IsOffscreen)
                .ThenByDescending(p => p.e.IsInteractive)
                .Take(maxElements)
                .OrderBy(p => p.index)
                .Select(p => p.e)
                .ToList();
            sb.Append("Elements of \"").Append(UiElement.Truncate(TargetWindow?.Title ?? "window", 70)).Append("\" (")
              .Append(ordered.Count).Append(" shown of ").Append(Elements.Count).AppendLine("; refer to them by id, e.g. target \"e12\"):");
            foreach (var e in ordered) sb.Append("  ").AppendLine(e.Describe());
        }
        if (!string.IsNullOrEmpty(Note)) sb.Append("Note: ").AppendLine(Note);
        return sb.ToString().TrimEnd();
    }
}

public sealed record ProcessInfo(int Pid, string Name, long WorkingSetBytes, string? WindowTitle, string? Path);

public sealed record ScreenImage(byte[] Png, int PixelWidth, int PixelHeight, Rect Region, double Scale);

public sealed record OcrLine(string Text, Rect Bounds);
