using System.Diagnostics;
using System.Text.RegularExpressions;
using AIRobot.Core;
using static AIRobot.Win.Native;

namespace AIRobot.Win;

/// <summary>Top-level windows: listing in z-order, activation, and the window operations.</summary>
internal sealed class WindowManager
{
    private readonly InputSynthesizer _input;
    private readonly bool _selfElevated;
    private readonly HashSet<string> _controllers;

    public WindowManager(InputSynthesizer input, bool selfElevated, IEnumerable<string> controllerProcesses)
    {
        _input = input;
        _selfElevated = selfElevated;
        _controllers = new HashSet<string>(controllerProcesses, StringComparer.OrdinalIgnoreCase);
    }

    /// <summary>The window AIRobot itself last brought to the front; an explicit choice beats the controller rule.</summary>
    public long LastActivated { get; private set; }

    public IReadOnlyCollection<string> Controllers => _controllers;

    /// <summary>Is this window part of the program driving AIRobot (Claude Desktop, a terminal running Claude Code…)?</summary>
    public bool IsController(WindowInfo w) => _controllers.Contains(w.ProcessName) && w.Handle != LastActivated;

    /// <summary>The windows a person would see in Alt+Tab, front to back.</summary>
    public List<WindowInfo> List()
    {
        var handles = new List<IntPtr>();
        EnumWindows((h, _) => { handles.Add(h); return true; }, IntPtr.Zero);
        var foreground = GetForegroundWindow();
        var names = new Dictionary<int, (string name, string? path, bool? elevated)>();
        var result = new List<WindowInfo>();
        foreach (var h in handles)
        {
            if (!IsAltTabWindow(h)) continue;
            var info = Describe(h, foreground, names);
            if (info is not null) result.Add(info);
        }
        return result;
    }

    public WindowInfo? Describe(IntPtr h) => IsWindow(h) ? Describe(h, GetForegroundWindow(), new()) : null;

    private WindowInfo? Describe(IntPtr h, IntPtr foreground, Dictionary<int, (string name, string? path, bool? elevated)> cache)
    {
        var title = WindowText(h);
        var cls = ClassName(h);
        GetWindowThreadProcessId(h, out var pidU);
        var pid = (int)pidU;
        // Store apps live in ApplicationFrameHost; the real process owns the CoreWindow child.
        if (cls == "ApplicationFrameWindow")
        {
            EnumChildWindows(h, (child, _) =>
            {
                if (ClassName(child) == "Windows.UI.Core.CoreWindow")
                {
                    GetWindowThreadProcessId(child, out var childPid);
                    if (childPid != 0) pid = (int)childPid;
                    return false;
                }
                return true;
            }, IntPtr.Zero);
        }
        if (!cache.TryGetValue(pid, out var proc))
        {
            string name;
            try { using var p = Process.GetProcessById(pid); name = p.ProcessName; } catch { name = "?"; }
            var elevated = _selfElevated ? false : IsProcessElevated(pid);
            proc = (name, ExecutablePath(pid), elevated);
            cache[pid] = proc;
        }
        return new WindowInfo
        {
            Handle = h.ToInt64(),
            Title = title,
            ClassName = cls,
            ProcessId = pid,
            ProcessName = proc.name,
            ExecutablePath = proc.path,
            Bounds = WindowBounds(h),
            IsMinimized = IsIconic(h),
            IsMaximized = IsZoomed(h),
            IsForeground = h == foreground,
            IsElevatedAndUnreachable = !_selfElevated && proc.elevated == true,
        };
    }

    private static bool IsAltTabWindow(IntPtr h)
    {
        if (!IsWindowVisible(h) || IsCloaked(h)) return false;
        if (GetWindowTextLengthW(h) == 0) return false;
        var ex = GetWindowLongPtr(h, GWL_EXSTYLE).ToInt64();
        if ((ex & WS_EX_TOOLWINDOW) != 0 && (ex & WS_EX_APPWINDOW) == 0) return false;
        var owner = GetWindow(h, GW_OWNER);
        if (owner != IntPtr.Zero && IsWindowVisible(owner) && (ex & WS_EX_APPWINDOW) == 0) return false;
        var cls = ClassName(h);
        return cls is not ("Progman" or "WorkerW" or "Shell_TrayWnd" or "Shell_SecondaryTrayWnd");
    }

    /// <summary>
    /// The window actions should go to: the foreground window, unless that is the controller
    /// (e.g. Claude Desktop, where the user is typing), in which case the topmost other window.
    /// </summary>
    public WindowInfo? Target(List<WindowInfo> windows)
    {
        var fg = windows.FirstOrDefault(w => w.IsForeground);
        if (fg is not null && !IsController(fg)) return fg;
        return windows.FirstOrDefault(w => !IsController(w) && !w.IsMinimized) ?? fg ?? windows.FirstOrDefault();
    }

    /// <summary>Finds a window by handle ("0x1A2B"), title, process name or executable name.</summary>
    public WindowInfo? Find(string target, List<WindowInfo>? windows = null)
    {
        windows ??= List();
        var t = target.Trim();
        var hex = Regex.Match(t, @"^(?:0x)?([0-9a-f]{3,16})$", RegexOptions.IgnoreCase);
        if (hex.Success && t.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
        {
            var handle = Convert.ToInt64(hex.Groups[1].Value, 16);
            var byHandle = windows.FirstOrDefault(w => w.Handle == handle) ?? Describe(new IntPtr(handle));
            if (byHandle is not null) return byHandle;
        }
        var best = windows
            .Select(w => (w, score: Math.Max(
                Math.Max(SemanticFinder.TextScore(w.ProcessName, t), SemanticFinder.TextScore(Path.GetFileNameWithoutExtension(w.ExecutablePath ?? ""), t)),
                Math.Max(SemanticFinder.TextScore(w.Title, t) * 0.97, AppNameFromTitle(w.Title, t)))))
            .Where(p => p.score >= 0.6)
            .OrderByDescending(p => p.score)
            .ThenBy(p => p.w.IsMinimized)
            .FirstOrDefault();
        return best.w;
    }

    /// <summary>"Document1 - Word" names Word; scores the part after the last dash.</summary>
    private static double AppNameFromTitle(string title, string target)
    {
        var parts = title.Split(new[] { " - ", " — ", " – " }, StringSplitOptions.RemoveEmptyEntries);
        return parts.Length > 1 ? SemanticFinder.TextScore(parts[^1], target) : 0;
    }

    /// <summary>
    /// Brings a window to the front. Windows only lets the process that produced the last input
    /// change the foreground, so this first synthesizes a no-op input, then falls back to attaching
    /// to the foreground thread's input queue.
    /// </summary>
    public bool Activate(IntPtr h)
    {
        if (!IsWindow(h)) return false;
        LastActivated = h.ToInt64();
        if (IsIconic(h)) ShowWindow(h, SW_RESTORE);
        if (GetForegroundWindow() == h) return true;

        try { _input.Nudge(); } catch { /* blocked input (UAC desktop) — keep trying the other ways */ }
        SetForegroundWindow(h);
        if (WaitForeground(h, 250)) return true;

        var fg = GetForegroundWindow();
        var fgThread = GetWindowThreadProcessId(fg, out _);
        var targetThread = GetWindowThreadProcessId(h, out _);
        var me = GetCurrentThreadId();
        var attachedFg = fgThread != me && AttachThreadInput(me, fgThread, true);
        var attachedTarget = targetThread != me && targetThread != fgThread && AttachThreadInput(me, targetThread, true);
        try
        {
            BringWindowToTop(h);
            ShowWindow(h, IsZoomed(h) ? SW_MAXIMIZE : SW_SHOW);
            SetForegroundWindow(h);
        }
        finally
        {
            if (attachedFg) AttachThreadInput(me, fgThread, false);
            if (attachedTarget) AttachThreadInput(me, targetThread, false);
        }
        if (WaitForeground(h, 300)) return true;

        // Last resort: a minimize/restore cycle, which the shell honours.
        ShowWindow(h, SW_MINIMIZE);
        ShowWindow(h, SW_RESTORE);
        SetForegroundWindow(h);
        return WaitForeground(h, 400);
    }

    private static bool WaitForeground(IntPtr h, int ms)
    {
        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < ms)
        {
            if (GetForegroundWindow() == h) return true;
            Thread.Sleep(25);
        }
        return GetForegroundWindow() == h;
    }

    public string Command(string op, WindowInfo w, Rect? bounds)
    {
        var h = new IntPtr(w.Handle);
        switch (op)
        {
            case "focus":
                if (w.IsElevatedAndUnreachable && !Activate(h))
                    throw new InvalidOperationException($"{w.ProcessName} runs as Administrator; Windows will not let a non-elevated AIRobot bring it forward or control it.");
                if (!Activate(h)) throw new InvalidOperationException($"Windows refused to bring \"{w.Title}\" to the front.");
                return $"\"{w.Title}\" is now in front";
            case "minimize":
                ShowWindow(h, SW_MINIMIZE);
                return $"minimized \"{w.Title}\"";
            case "maximize":
                ShowWindow(h, SW_MAXIMIZE);
                Activate(h);
                return $"maximized \"{w.Title}\"";
            case "restore":
                ShowWindow(h, SW_RESTORE);
                Activate(h);
                return $"restored \"{w.Title}\"";
            case "close":
                PostMessageW(h, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
                Thread.Sleep(400);
                return IsWindow(h) && IsWindowVisible(h)
                    ? $"asked \"{w.Title}\" to close; it is still open — it may be asking to save (check computer_state)"
                    : $"closed \"{w.Title}\"";
            case "move":
            case "resize":
            {
                if (bounds is not { } b) throw new ArgumentException("x, y, width and/or height are required");
                if (IsIconic(h) || IsZoomed(h)) ShowWindow(h, SW_RESTORE);
                var cur = w.Bounds;
                var x = b.X == int.MinValue ? cur.X : b.X;
                var y = b.Y == int.MinValue ? cur.Y : b.Y;
                var width = b.Width > 0 ? b.Width : cur.Width;
                var height = b.Height > 0 ? b.Height : cur.Height;
                if (!SetWindowPos(h, IntPtr.Zero, x, y, width, height, SWP_NOZORDER | SWP_NOACTIVATE))
                    throw new InvalidOperationException($"Windows refused to move \"{w.Title}\"");
                return $"\"{w.Title}\" is now at {WindowBounds(h)}";
            }
            default:
                throw new ArgumentException($"unknown window operation \"{op}\"");
        }
    }
}
