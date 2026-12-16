using System.Diagnostics;
using System.Text.Json;
using AIRobot.Core;

namespace AIRobot.Win;

/// <summary>
/// Resolves "an application" the way a person means it, and starts it: a running window first,
/// then well-known names, paths and URIs, then the Start menu's own app list (which covers Store
/// apps), then Start-menu shortcuts, then whatever ShellExecute can find on PATH / App Paths.
/// </summary>
internal sealed class AppLauncher
{
    private readonly WindowManager _windows;
    private readonly ShellHost _shell;
    private readonly Logger _log;
    private List<(string name, string appId)>? _startApps;
    private DateTime _startAppsAt;

    private static readonly Dictionary<string, (string file, string? args)> Aliases = new(StringComparer.OrdinalIgnoreCase)
    {
        ["settings"] = ("ms-settings:", null), ["windows settings"] = ("ms-settings:", null),
        ["file explorer"] = ("explorer.exe", null), ["explorer"] = ("explorer.exe", null), ["files"] = ("explorer.exe", null),
        ["task manager"] = ("taskmgr.exe", null), ["control panel"] = ("control.exe", null),
        ["command prompt"] = ("cmd.exe", null), ["cmd"] = ("cmd.exe", null),
        ["powershell"] = ("powershell.exe", null), ["windows powershell"] = ("powershell.exe", null), ["pwsh"] = ("pwsh.exe", null),
        ["terminal"] = ("wt.exe", null), ["windows terminal"] = ("wt.exe", null),
        ["edge"] = ("msedge", null), ["microsoft edge"] = ("msedge", null), ["chrome"] = ("chrome", null), ["google chrome"] = ("chrome", null),
        ["firefox"] = ("firefox", null), ["vs code"] = ("code", null), ["vscode"] = ("code", null), ["visual studio code"] = ("code", null),
        ["notepad"] = ("notepad.exe", null), ["paint"] = ("mspaint.exe", null), ["calculator"] = ("calc.exe", null), ["calc"] = ("calc.exe", null),
        ["registry editor"] = ("regedit.exe", null), ["regedit"] = ("regedit.exe", null), ["snipping tool"] = ("ms-screenclip:", null),
        ["device manager"] = ("devmgmt.msc", null), ["services"] = ("services.msc", null), ["event viewer"] = ("eventvwr.msc", null),
        ["disk management"] = ("diskmgmt.msc", null), ["word"] = ("winword", null), ["excel"] = ("excel", null),
        ["powerpoint"] = ("powerpnt", null), ["outlook"] = ("outlook", null), ["teams"] = ("ms-teams:", null),
    };

    public AppLauncher(WindowManager windows, ShellHost shell, Logger log)
    {
        _windows = windows;
        _shell = shell;
        _log = log;
    }

    public async Task<string> LaunchAsync(string application, string? arguments, CancellationToken ct)
    {
        var app = application.Trim().Trim('"');
        var before = _windows.List();

        // 1. Already running and no arguments: bring it forward.
        if (string.IsNullOrWhiteSpace(arguments) && !LooksLikePathOrUri(app))
        {
            // Match on the process, not the title: a browser tab titled "Outlook" is not Outlook.
            var exeName = Aliases.TryGetValue(app, out var al) ? Path.GetFileNameWithoutExtension(al.file) : null;
            var running = before.FirstOrDefault(w => !_windows.IsController(w) && (
                SemanticFinder.TextScore(w.ProcessName, app) >= 0.9
                || SemanticFinder.TextScore(Path.GetFileNameWithoutExtension(w.ExecutablePath ?? ""), app) >= 0.9
                || (exeName is not null && SemanticFinder.TextScore(w.ProcessName, exeName) >= 0.9)
                || SemanticFinder.Normalize(w.Title) == SemanticFinder.Normalize(app)));
            if (running is not null)
            {
                var focused = _windows.Activate(new IntPtr(running.Handle));
                return focused ? $"{running.ProcessName} was already running; \"{running.Title}\" is now in front"
                               : $"{running.ProcessName} is already running (\"{running.Title}\") but Windows refused to bring it forward";
            }
        }

        string how;
        string? expectedProcess = null;
        if (Aliases.TryGetValue(app, out var alias))
        {
            Start(alias.file, arguments ?? alias.args);
            how = $"started {alias.file}";
            expectedProcess = Path.GetFileNameWithoutExtension(alias.file);
        }
        else if (LooksLikePathOrUri(app))
        {
            Start(app, arguments);
            how = $"opened {app}";
            expectedProcess = File.Exists(app) ? Path.GetFileNameWithoutExtension(app) : null;
        }
        else if (await FindStartAppAsync(app, ct) is { } startApp && string.IsNullOrWhiteSpace(arguments))
        {
            Start("explorer.exe", $"shell:AppsFolder\\{startApp.appId}");
            how = $"started \"{startApp.name}\" from the Start menu";
        }
        else if (FindShortcut(app) is { } lnk)
        {
            Start(lnk, arguments);
            how = $"started shortcut {Path.GetFileNameWithoutExtension(lnk)}";
        }
        else
        {
            try
            {
                Start(app, arguments);
                how = $"started {app}";
                expectedProcess = Path.GetFileNameWithoutExtension(app);
            }
            catch (Exception ex)
            {
                throw new InvalidOperationException($"could not find an application called \"{app}\" (Start menu, shortcuts, PATH and App Paths were searched): {ex.Message}");
            }
        }

        var window = await WaitForNewWindowAsync(before, expectedProcess, app, TimeSpan.FromSeconds(15), ct);
        if (window is null) return how + "; no new window appeared within 15s (it may run in the background, or reuse a window that was already open)";
        var front = _windows.Activate(new IntPtr(window.Handle));
        return how + $"; window \"{window.Title}\" ({window.ProcessName}) is {(front ? "in front" : "open but Windows kept another window in front")}";
    }

    private static bool LooksLikePathOrUri(string s) =>
        s.Contains('\\') || s.Contains('/') || (s.Length > 2 && s[1] == ':') || (s.Contains(':') && !s.Contains(' ') && s.IndexOf(':') > 1);

    private void Start(string file, string? args)
    {
        _log.Info("launch", $"{file} {args}");
        var psi = new ProcessStartInfo(file) { UseShellExecute = true };
        if (!string.IsNullOrWhiteSpace(args)) psi.Arguments = args;
        Process.Start(psi)?.Dispose();
    }

    private async Task<(string name, string appId)?> FindStartAppAsync(string app, CancellationToken ct)
    {
        if (_startApps is null || DateTime.UtcNow - _startAppsAt > TimeSpan.FromMinutes(10))
        {
            try
            {
                var r = await _shell.RunAsync("Get-StartApps | Select-Object Name, AppID | ConvertTo-Json -Compress", ShellKind.PowerShell, null, TimeSpan.FromSeconds(20), ct);
                var list = new List<(string, string)>();
                if (r.ExitCode == 0 && r.Stdout.Trim().Length > 0)
                {
                    using var doc = JsonDocument.Parse(r.Stdout.Trim());
                    IEnumerable<JsonElement> items = doc.RootElement.ValueKind == JsonValueKind.Array ? doc.RootElement.EnumerateArray() : new[] { doc.RootElement };
                    foreach (var item in items)
                    {
                        var name = item.TryGetProperty("Name", out var n) ? n.GetString() : null;
                        var id = item.TryGetProperty("AppID", out var i) ? i.GetString() : null;
                        if (!string.IsNullOrEmpty(name) && !string.IsNullOrEmpty(id)) list.Add((name, id));
                    }
                }
                _startApps = list;
                _startAppsAt = DateTime.UtcNow;
            }
            catch (Exception ex)
            {
                _log.Warn("launch", "Get-StartApps failed: " + ex.Message);
                _startApps = new();
                _startAppsAt = DateTime.UtcNow;
            }
        }
        var best = _startApps
            .Select(a => (a, score: SemanticFinder.TextScore(a.name, app)))
            .Where(p => p.score >= 0.75)
            .OrderByDescending(p => p.score)
            .ThenBy(p => p.a.name.Length)
            .FirstOrDefault();
        return best.score > 0 ? best.a : null;
    }

    private static string? FindShortcut(string app)
    {
        var roots = new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.CommonStartMenu),
            Environment.GetFolderPath(Environment.SpecialFolder.StartMenu),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory),
            Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
        };
        (string path, double score) best = ("", 0);
        foreach (var root in roots.Where(Directory.Exists))
        {
            IEnumerable<string> files;
            try { files = Directory.EnumerateFiles(root, "*.lnk", SearchOption.AllDirectories); } catch { continue; }
            foreach (var f in files)
            {
                var name = Path.GetFileNameWithoutExtension(f);
                if (name.Contains("uninstall", StringComparison.OrdinalIgnoreCase)) continue;
                var score = SemanticFinder.TextScore(name, app);
                if (score > best.score || (Math.Abs(score - best.score) < 0.001 && name.Length < Path.GetFileNameWithoutExtension(best.path).Length))
                    best = (f, score);
            }
        }
        return best.score >= 0.75 ? best.path : null;
    }

    private async Task<WindowInfo?> WaitForNewWindowAsync(List<WindowInfo> before, string? expectedProcess, string app, TimeSpan timeout, CancellationToken ct)
    {
        var known = before.Select(w => w.Handle).ToHashSet();
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            await Task.Delay(300, ct);
            var now = _windows.List();
            var fresh = now.Where(w => !known.Contains(w.Handle) && !_windows.IsController(w)).ToList();
            var match = fresh.FirstOrDefault(w => expectedProcess is not null && SemanticFinder.TextScore(w.ProcessName, expectedProcess) >= 0.8)
                        ?? fresh.FirstOrDefault(w => SemanticFinder.TextScore(w.ProcessName, app) >= 0.6 || SemanticFinder.TextScore(w.Title, app) >= 0.6)
                        ?? (fresh.Count > 0 && DateTime.UtcNow > deadline - timeout + TimeSpan.FromSeconds(2) ? fresh[0] : null);
            if (match is not null) return match;
            // A single-instance app may reuse an existing window and bring it forward instead.
            var fg = now.FirstOrDefault(w => w.IsForeground);
            if (fg is not null && !_windows.IsController(fg) && (SemanticFinder.TextScore(fg.ProcessName, app) >= 0.75 || SemanticFinder.TextScore(fg.Title, app) >= 0.75))
                return fg;
        }
        return null;
    }
}
