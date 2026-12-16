using AIRobot.Core;

namespace AIRobot.Core.Tests;

/// <summary>A desktop with one window and a hand-built element list. Records what it was asked to do.</summary>
internal sealed class FakeDesktop : IDesktop
{
    public List<string> Actions { get; } = new();
    public List<UiElement> Elements { get; set; } = new();
    public string PlatformName => "Fake";
    public bool AllowRawInput { get; set; } = true;

    public static UiElement El(string name, string role, bool enabled = true, string? automationId = null) =>
        new() { Name = name, Role = role, IsEnabled = enabled, AutomationId = automationId, Bounds = new Rect(10, 10, 80, 20), WindowHandle = 1 };

    private static readonly WindowInfo Window = new()
    {
        Handle = 1, Title = "Untitled - Notepad", ProcessName = "notepad", ProcessId = 42, Bounds = new Rect(0, 0, 800, 600), IsForeground = true,
    };

    public Task<ComputerState> ObserveAsync(ObserveScope scope, CancellationToken ct)
    {
        // Like the real reader: every observation produces fresh element objects, numbered afresh.
        var snapshot = Elements.Select((e, i) => new UiElement
        {
            Id = "e" + (i + 1), Name = e.Name, Role = e.Role, IsEnabled = e.IsEnabled, AutomationId = e.AutomationId,
            Bounds = e.Bounds, WindowHandle = e.WindowHandle,
        }).ToList();
        return Task.FromResult(new ComputerState
        {
            Windows = new[] { Window },
            Foreground = Window,
            TargetWindow = Window,
            Elements = scope.Kind == ObserveKind.Windows ? Array.Empty<UiElement>() : snapshot,
        });
    }

    private Task<string> Record(string what) { Actions.Add(what); return Task.FromResult(what); }

    public Task<string> ActOnElementAsync(UiElement element, ElementVerb verb, string? argument, CancellationToken ct) => Record($"{verb}:{element.Name}:{argument}");
    public Task<string> TypeTextAsync(string text, CancellationToken ct) => Record($"type:{text}");
    public Task<string> PressKeysAsync(IReadOnlyList<KeyChord> sequence, CancellationToken ct) => Record($"keys:{string.Join(" ", sequence)}");
    public Task<string> OpenUrlAsync(string url, string? application, CancellationToken ct) => Record($"url:{url}");
    public Task<string> SelectMenuAsync(string? application, IReadOnlyList<string> path, CancellationToken ct) => Record($"menu:{string.Join(">", path)}");
    public Task<string> LaunchAsync(string application, string? arguments, CancellationToken ct) => Record($"launch:{application}");
    public Task<string> ClickAtAsync(int x, int y, MouseButton button, int clicks, CancellationToken ct) => Record($"click:{x},{y}");
    public Task<string> MoveMouseAsync(int x, int y, CancellationToken ct) => Record($"move:{x},{y}");
    public Task<string> DragAsync(int fromX, int fromY, int toX, int toY, double seconds, CancellationToken ct) => Record("drag");
    public Task<string> ScrollAsync(UiElement? element, int? x, int? y, string direction, int amount, CancellationToken ct) => Record($"scroll:{direction}");
    public Task<string> WindowCommandAsync(string operation, string target, Rect? bounds, CancellationToken ct) => Record($"window:{operation}:{target}");
    public Task<IReadOnlyList<ProcessInfo>> ListProcessesAsync(string? filter, CancellationToken ct) => Task.FromResult<IReadOnlyList<ProcessInfo>>(new[] { new ProcessInfo(42, "notepad", 10_000_000, "Untitled", null) });
    public Task<string> KillProcessAsync(string target, CancellationToken ct) => Record($"kill:{target}");
    public Task<string?> GetClipboardAsync(CancellationToken ct) => Task.FromResult<string?>("token=ghp_abcdefghijklmnopqrstuvwxyz0123456789AB");
    public Task<string> SetClipboardAsync(string text, CancellationToken ct) => Record($"clip:{text}");
    public Task<ScreenImage> CaptureAsync(Rect? region, int maxLongestEdge, CancellationToken ct) => Task.FromResult(new ScreenImage(new byte[] { 1 }, 10, 10, new Rect(0, 0, 10, 10), 1));
    public Task<IReadOnlyList<OcrLine>> RecognizeTextAsync(Rect? region, CancellationToken ct) => Task.FromResult<IReadOnlyList<OcrLine>>(new[] { new OcrLine("Hello", new Rect(0, 0, 50, 10)) });
    public Task<string> DescribeSystemAsync(CancellationToken ct) => Task.FromResult("Fake PC");
    public Task<IReadOnlyList<string>> DiagnoseAsync(CancellationToken ct) => Task.FromResult<IReadOnlyList<string>>(new[] { "✓ fake" });
}

internal sealed class RecordingApprover : IApprover
{
    public bool Answer { get; set; }
    public List<ApprovalRequest> Asked { get; } = new();
    public Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct) { Asked.Add(request); return Task.FromResult(Answer); }
}
