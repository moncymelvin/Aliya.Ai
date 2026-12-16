using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using AIRobot.Core;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using Microsoft.Win32;
using static AIRobot.Win.Native;

namespace AIRobot.Win;

/// <summary>
/// <see cref="IDesktop"/> for Windows. UI work is serialized (one action at a time, so two
/// requests never interleave keystrokes) and runs off the caller's thread with a timeout, so an
/// application that stops responding cannot hang the robot.
/// </summary>
public sealed class WindowsDesktop : IDesktop, IDisposable
{
    private readonly Logger _log;
    private readonly InputSynthesizer _input = new();
    private readonly WindowManager _windows;
    private readonly Uia _uia;
    private readonly AppLauncher _launcher;
    private readonly SemaphoreSlim _ui = new(1, 1);

    public string PlatformName => "Windows";
    public bool AllowRawInput { get; set; } = true;
    public bool IsElevated { get; }
    public IReadOnlyCollection<string> Controllers => _windows.Controllers;

    /// <summary>Processes that never count as controllers even when they are our ancestors.</summary>
    private static readonly HashSet<string> NotControllers = new(StringComparer.OrdinalIgnoreCase)
    {
        "explorer", "svchost", "services", "wininit", "winlogon", "sihost", "runtimebroker", "startmenuexperiencehost",
        "shellexperiencehost", "taskhostw", "userinit", "system", "smss", "csrss", "airobot", "dllhost",
    };

    public WindowsDesktop(Logger log, ShellHost shells)
    {
        _log = log;
        using (var identity = WindowsIdentity.GetCurrent())
            IsElevated = new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        _windows = new WindowManager(_input, IsElevated, DiscoverControllers());
        _uia = new Uia(log);
        _launcher = new AppLauncher(_windows, shells, log);
        _log.Info("desktop", $"elevated={IsElevated}; controllers={string.Join(",", _windows.Controllers)}");
    }

    /// <summary>
    /// The programs driving AIRobot: Claude Desktop, plus every windowed ancestor of this process
    /// (e.g. the terminal running Claude Code), plus AIROBOT_CONTROLLERS. Their windows are never
    /// the default target for typing or element lookups, so text cannot land in the chat box.
    /// </summary>
    private IEnumerable<string> DiscoverControllers()
    {
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "claude" };
        foreach (var n in (Environment.GetEnvironmentVariable("AIROBOT_CONTROLLERS") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            names.Add(Path.GetFileNameWithoutExtension(n));
        try
        {
            var table = ProcessTable();
            var pid = Environment.ProcessId;
            for (var depth = 0; depth < 12 && table.TryGetValue(pid, out var entry); depth++)
            {
                if (depth > 0)
                {
                    var name = Path.GetFileNameWithoutExtension(entry.exe);
                    if (!NotControllers.Contains(name)) names.Add(name);
                }
                if (entry.parent == pid || entry.parent == 0) break;
                pid = entry.parent;
            }
        }
        catch (Exception ex) { _log.Debug("desktop", "process tree unavailable: " + ex.Message); }
        return names;
    }

    private async Task<T> OnUi<T>(Func<T> work, CancellationToken ct, int timeoutSeconds = 30)
    {
        await _ui.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            return await Task.Run(work, ct).WaitAsync(TimeSpan.FromSeconds(timeoutSeconds), ct).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            throw new TimeoutException($"the operation did not finish within {timeoutSeconds}s — the application may not be responding");
        }
        finally { _ui.Release(); }
    }

    private void RequireRaw(string what)
    {
        if (!AllowRawInput) throw new InvalidOperationException($"{what} needs real mouse/keyboard input, which the access profile does not permit");
    }

    private void EnsureReachable(IntPtr hwnd)
    {
        if (IsElevated || hwnd == IntPtr.Zero) return;
        var w = _windows.Describe(hwnd);
        if (w is { IsElevatedAndUnreachable: true })
            throw new InvalidOperationException($"\"{w.Title}\" ({w.ProcessName}) runs as Administrator. Windows blocks input from a non-elevated program to it (UIPI). Run AIRobot as Administrator to control it.");
    }

    // ---- perception ----

    public Task<ComputerState> ObserveAsync(ObserveScope scope, CancellationToken ct) => OnUi(() =>
    {
        var windows = _windows.List();
        var fg = windows.FirstOrDefault(w => w.IsForeground) ?? _windows.Describe(GetForegroundWindow());
        WindowInfo? target = scope.Kind switch
        {
            ObserveKind.Application => _windows.Find(scope.Application!, windows)
                ?? throw new InvalidOperationException($"no open window belongs to \"{scope.Application}\". Launch it first (launch_application), or check the window list (window list)."),
            ObserveKind.Target => _windows.Target(windows),
            _ => null,
        };
        IReadOnlyList<UiElement> elements = Array.Empty<UiElement>();
        var scanned = 0;
        string? note = null;
        if (target is not null && scope.Kind != ObserveKind.Windows)
        {
            if (target.IsMinimized) note = $"\"{target.Title}\" is minimized; restore it (window restore) to read its controls";
            else
            {
                (var list, scanned, note) = _uia.ReadWindow(new IntPtr(target.Handle), scope.Detail ? 800 : scope.MaxElements);
                elements = list;
            }
            if (target.IsElevatedAndUnreachable)
                note = (note is null ? "" : note + "; ") + $"{target.ProcessName} runs as Administrator: AIRobot can read it but Windows blocks input to it unless AIRobot is elevated";
        }
        return new ComputerState
        {
            Windows = windows,
            Foreground = fg,
            TargetWindow = target,
            Focused = scope.Kind == ObserveKind.Windows ? null : _uia.Focused(),
            Elements = elements,
            TotalElementsScanned = scanned,
            Note = note,
        };
    }, ct, 25);

    // ---- elements ----

    public Task<string> ActOnElementAsync(UiElement el, ElementVerb verb, string? argument, CancellationToken ct) => OnUi(() =>
    {
        var e = _uia.Relocate(el) ?? el.Native as AutomationElement
            ?? throw new InvalidOperationException($"{el.Describe()} is no longer on screen; read the window again with computer_state");
        var hwnd = new IntPtr(el.WindowHandle);
        var beforeFg = GetForegroundWindow();
        var beforeTitle = WindowText(beforeFg);

        string result;
        try
        {
            result = verb switch
            {
                ElementVerb.Press => Press(e, el),
                ElementVerb.Focus => Focus(e, el),
                ElementVerb.SetText => SetText(e, el, argument ?? ""),
                ElementVerb.Select => argument is null ? Press(e, el) : _uia.SelectOption(e, argument, (x, y) => RawClick(hwnd, x, y, MouseButton.Left, 1)),
                ElementVerb.Toggle => e.Patterns.Toggle.TryGetPattern(out var t) ? DoToggle(t) : Press(e, el),
                ElementVerb.Expand => e.Patterns.ExpandCollapse.TryGetPattern(out var x1) ? Do(() => x1.Expand(), "expanded via UI Automation") : Press(e, el),
                ElementVerb.Collapse => e.Patterns.ExpandCollapse.TryGetPattern(out var x2) ? Do(() => x2.Collapse(), "collapsed via UI Automation") : throw new InvalidOperationException("this element cannot collapse"),
                ElementVerb.RightClick => ClickElement(e, el, MouseButton.Right, 1),
                ElementVerb.DoubleClick => ClickElement(e, el, MouseButton.Left, 2),
                ElementVerb.Hover => HoverElement(e, el),
                ElementVerb.ScrollIntoView => e.Patterns.ScrollItem.TryGetPattern(out var si) ? Do(() => si.ScrollIntoView(), "scrolled into view") : throw new InvalidOperationException("this element cannot scroll into view"),
                _ => throw new ArgumentOutOfRangeException(nameof(verb)),
            };
        }
        catch (COMException ex)
        {
            throw new InvalidOperationException($"the element is no longer available ({ex.Message.Trim()}); read the window again with computer_state");
        }

        Thread.Sleep(250);
        return result + Observed(beforeFg, beforeTitle);
    }, ct, 30);

    private static string Do(Action action, string description) { action(); return description; }

    private static string DoToggle(FlaUI.Core.Patterns.ITogglePattern t)
    {
        t.Toggle();
        Thread.Sleep(80);
        return $"toggled via UI Automation (now {t.ToggleState.ValueOrDefault.ToString().ToLowerInvariant()})";
    }

    private string Press(AutomationElement e, UiElement el)
    {
        if (!el.IsEnabled) throw new InvalidOperationException($"{el.Describe()} is disabled");
        if (e.Patterns.Invoke.TryGetPattern(out var inv))
        {
            // Invoking a Win32 button that opens a modal dialog does not return until the dialog
            // closes. The click has happened by then; do not wait for it.
            var call = Task.Run(() => inv.Invoke());
            if (!call.Wait(TimeSpan.FromSeconds(3))) return "invoked via UI Automation (the application is busy — it probably opened a dialog)";
            if (call.IsFaulted) throw call.Exception!.GetBaseException();
            return "invoked via UI Automation";
        }
        if (e.Patterns.Toggle.TryGetPattern(out var tog)) return DoToggle(tog);
        if (e.Patterns.SelectionItem.TryGetPattern(out var sel)) { sel.Select(); return "selected via UI Automation"; }
        if (e.Patterns.ExpandCollapse.TryGetPattern(out var ec))
        {
            if (ec.ExpandCollapseState.ValueOrDefault == ExpandCollapseState.Expanded) { ec.Collapse(); return "collapsed via UI Automation"; }
            ec.Expand();
            return "expanded via UI Automation";
        }
        if (e.Patterns.LegacyIAccessible.TryGetPattern(out var la) && !string.IsNullOrWhiteSpace(la.DefaultAction.ValueOrDefault))
        {
            la.DoDefaultAction();
            return $"performed its default action \"{la.DefaultAction.ValueOrDefault}\" via MSAA";
        }
        return ClickElement(e, el, MouseButton.Left, 1) + " (no UI Automation action was available)";
    }

    private string Focus(AutomationElement e, UiElement el)
    {
        try { e.Focus(); } catch { }
        Thread.Sleep(120);
        if (e.Properties.HasKeyboardFocus.ValueOrDefault) return "focused via UI Automation";
        return ClickElement(e, el, MouseButton.Left, 1) + " to focus it";
    }

    private string SetText(AutomationElement e, UiElement el, string text)
    {
        if (!el.IsEnabled) throw new InvalidOperationException($"{el.Describe()} is disabled");
        string framework = "";
        try { framework = e.Properties.FrameworkId.ValueOrDefault ?? ""; } catch { }
        // Web pages (Chrome, Edge, Electron) often ignore a programmatic value: their scripts listen for keystrokes.
        var preferTyping = AllowRawInput && framework.Equals("Chrome", StringComparison.OrdinalIgnoreCase);

        if (!preferTyping && !el.IsPassword && e.Patterns.Value.TryGetPattern(out var vp) && !vp.IsReadOnly.ValueOrDefault)
        {
            try
            {
                vp.SetValue(text);
                Thread.Sleep(120);
                if (vp.Value.ValueOrDefault == text) return "set the value via UI Automation (verified)";
            }
            catch (Exception ex) { _log.Debug("desktop", "SetValue failed, typing instead: " + ex.Message); }
        }

        RequireRaw("typing into this field");
        var hwnd = new IntPtr(el.WindowHandle);
        EnsureReachable(hwnd);
        if (hwnd != IntPtr.Zero && GetForegroundWindow() != hwnd && !_windows.Activate(hwnd))
            throw new InvalidOperationException("Windows refused to bring the field's window to the front, so typing is not safe");
        try { e.Focus(); } catch { }
        Thread.Sleep(80);
        if (!e.Properties.HasKeyboardFocus.ValueOrDefault) ClickElement(e, el, MouseButton.Left, 1);
        _input.Chord(new KeyChord(new[] { "ctrl" }, "a"));
        Thread.Sleep(40);
        if (text.Length == 0) _input.Chord(new KeyChord(Array.Empty<string>(), "delete"));
        else _input.Type(text, CancellationToken.None);
        Thread.Sleep(150);

        if (el.IsPassword) return $"typed {text.Length} characters into the password field";
        if (e.Patterns.Value.TryGetPattern(out var after))
        {
            var now = after.Value.ValueOrDefault ?? "";
            return now == text ? "typed into the field (verified)"
                : $"typed into the field, but it now reads {ToolPreview(now)} — the app may have reformatted or autocompleted it";
        }
        return "typed into the field (its value cannot be read back to verify)";
    }

    private static string ToolPreview(string s) => "\"" + (s.Length > 80 ? s[..80] + "…" : s) + "\"";

    private string ClickElement(AutomationElement e, UiElement el, MouseButton button, int clicks)
    {
        RequireRaw("clicking");
        var hwnd = new IntPtr(el.WindowHandle);
        EnsureReachable(hwnd);
        if (el.IsOffscreen && e.Patterns.ScrollItem.TryGetPattern(out var si)) { try { si.ScrollIntoView(); Thread.Sleep(150); } catch { } }
        if (hwnd != IntPtr.Zero && GetForegroundWindow() != hwnd) _windows.Activate(hwnd);
        var (x, y) = PointOf(e, el);
        _input.Click(x, y, button, clicks);
        var what = button == MouseButton.Right ? "right-clicked" : clicks == 2 ? "double-clicked" : "clicked";
        return $"{what} at {x},{y}";
    }

    private string HoverElement(AutomationElement e, UiElement el)
    {
        RequireRaw("hovering");
        var (x, y) = PointOf(e, el);
        _input.MoveTo(x, y);
        Thread.Sleep(400);
        return $"moved the pointer over it at {x},{y}";
    }

    private static (int x, int y) PointOf(AutomationElement e, UiElement el)
    {
        try { if (e.TryGetClickablePoint(out var p)) return (p.X, p.Y); } catch { }
        System.Drawing.Rectangle r;
        try { r = e.BoundingRectangle; } catch { r = new System.Drawing.Rectangle(el.Bounds.X, el.Bounds.Y, el.Bounds.Width, el.Bounds.Height); }
        if (r.Width <= 0 || r.Height <= 0) throw new InvalidOperationException("the element has no position on screen (it may be hidden or offscreen)");
        return (r.X + r.Width / 2, r.Y + r.Height / 2);
    }

    private void RawClick(IntPtr hwnd, int x, int y, MouseButton button, int clicks)
    {
        RequireRaw("clicking");
        EnsureReachable(hwnd);
        _input.Click(x, y, button, clicks);
    }

    private string Observed(IntPtr beforeFg, string beforeTitle)
    {
        var fg = GetForegroundWindow();
        var title = WindowText(fg);
        if (fg != beforeFg) return $"\nNow in front: \"{title}\"";
        if (title != beforeTitle) return $"\nThe window title changed to \"{title}\"";
        return "";
    }

    // ---- keyboard ----

    /// <summary>The window keystrokes will reach: the foreground, unless that is the controller.</summary>
    private WindowInfo PrepareKeyboardTarget()
    {
        var windows = _windows.List();
        var target = _windows.Target(windows) ?? throw new InvalidOperationException("there is no window to type into");
        EnsureReachable(new IntPtr(target.Handle));
        if (!target.IsForeground && !_windows.Activate(new IntPtr(target.Handle)))
            throw new InvalidOperationException($"Windows refused to bring \"{target.Title}\" to the front, so the keystrokes would go to the wrong window. Focus it with window focus first.");
        return target;
    }

    public Task<string> TypeTextAsync(string text, CancellationToken ct) => OnUi(() =>
    {
        RequireRaw("typing");
        var target = PrepareKeyboardTarget();
        var focused = _uia.Focused();
        _input.Type(text, ct);
        return $"typed {text.Length} characters into \"{target.Title}\"" + (focused is null ? "" : $" ({focused.Describe()})");
    }, ct, Math.Max(30, text.Length / 50));

    public Task<string> PressKeysAsync(IReadOnlyList<KeyChord> sequence, CancellationToken ct) => OnUi(() =>
    {
        RequireRaw("pressing keys");
        var global = sequence.All(c => c.Modifiers.Contains("win"));
        var target = global ? null : PrepareKeyboardTarget();
        var beforeFg = GetForegroundWindow();
        var beforeTitle = WindowText(beforeFg);
        foreach (var chord in sequence)
        {
            ct.ThrowIfCancellationRequested();
            _input.Chord(chord);
            Thread.Sleep(70);
        }
        Thread.Sleep(200);
        return $"pressed {string.Join(", ", sequence)}" + (target is null ? "" : $" in \"{target.Title}\"") + Observed(beforeFg, beforeTitle);
    }, ct);

    // ---- apps, urls, menus ----

    public async Task<string> OpenUrlAsync(string url, string? application, CancellationToken ct)
    {
        if (application is not null) return await LaunchAsync(application, url, ct).ConfigureAwait(false);
        Process.Start(new ProcessStartInfo(url) { UseShellExecute = true })?.Dispose();
        await Task.Delay(1500, ct).ConfigureAwait(false);
        return $"opened {url} in the default handler" + Observed(IntPtr.Zero, "");
    }

    public async Task<string> LaunchAsync(string application, string? arguments, CancellationToken ct)
    {
        await _ui.WaitAsync(ct).ConfigureAwait(false);
        try { return await _launcher.LaunchAsync(application, arguments, ct).ConfigureAwait(false); }
        finally { _ui.Release(); }
    }

    public Task<string> SelectMenuAsync(string? application, IReadOnlyList<string> path, CancellationToken ct) => OnUi(() =>
    {
        var windows = _windows.List();
        var w = (application is null ? _windows.Target(windows) : _windows.Find(application, windows))
                ?? throw new InvalidOperationException(application is null ? "there is no window to use" : $"no open window belongs to \"{application}\"");
        var hwnd = new IntPtr(w.Handle);
        if (GetForegroundWindow() != hwnd) _windows.Activate(hwnd);
        return _uia.SelectMenu(hwnd, path, (x, y) => RawClick(hwnd, x, y, MouseButton.Left, 1)) + $" in \"{w.Title}\"";
    }, ct);

    // ---- pointer ----

    private IntPtr RootWindowAt(int x, int y) => GetAncestor(WindowFromPoint(new POINT { X = x, Y = y }), GA_ROOT);

    public Task<string> ClickAtAsync(int x, int y, MouseButton button, int clicks, CancellationToken ct) => OnUi(() =>
    {
        RequireRaw("clicking");
        var root = RootWindowAt(x, y);
        EnsureReachable(root);
        var beforeFg = GetForegroundWindow();
        var beforeTitle = WindowText(beforeFg);
        _input.Click(x, y, button, clicks);
        Thread.Sleep(200);
        return $"{(clicks == 2 ? "double-" : "")}{button.ToString().ToLowerInvariant()}-clicked at {x},{y} on \"{WindowText(root)}\"" + Observed(beforeFg, beforeTitle);
    }, ct);

    public Task<string> MoveMouseAsync(int x, int y, CancellationToken ct) => OnUi(() =>
    {
        RequireRaw("moving the pointer");
        _input.MoveTo(x, y);
        return $"pointer at {x},{y} over \"{WindowText(RootWindowAt(x, y))}\"";
    }, ct);

    public Task<string> DragAsync(int fromX, int fromY, int toX, int toY, double seconds, CancellationToken ct) => OnUi(() =>
    {
        RequireRaw("dragging");
        EnsureReachable(RootWindowAt(fromX, fromY));
        _input.Drag(fromX, fromY, toX, toY, seconds, ct);
        return $"dragged from {fromX},{fromY} to {toX},{toY}";
    }, ct, (int)seconds + 30);

    public Task<string> ScrollAsync(UiElement? element, int? x, int? y, string direction, int amount, CancellationToken ct) => OnUi(() =>
    {
        if (element is not null && (_uia.Relocate(element) ?? element.Native as AutomationElement) is { } e)
        {
            // The element itself or its nearest scrollable ancestor.
            var node = e;
            for (var i = 0; i < 6 && node is not null; i++, node = SafeParent(node))
            {
                if (node.Patterns.Scroll.TryGetPattern(out var sc))
                {
                    var (h, v) = direction switch
                    {
                        "up" => (ScrollAmount.NoAmount, ScrollAmount.SmallDecrement),
                        "left" => (ScrollAmount.SmallDecrement, ScrollAmount.NoAmount),
                        "right" => (ScrollAmount.SmallIncrement, ScrollAmount.NoAmount),
                        _ => (ScrollAmount.NoAmount, ScrollAmount.SmallIncrement),
                    };
                    try
                    {
                        for (var n = 0; n < amount; n++) sc.Scroll(h, v);
                        return $"scrolled {direction} {amount} via UI Automation";
                    }
                    catch { break; } // e.g. already at the end in that direction: fall through to the wheel
                }
            }
            RequireRaw("scrolling");
            var (px, py) = PointOf(e, element);
            EnsureReachable(new IntPtr(element.WindowHandle));
            _input.Wheel(px, py, direction, amount);
            return $"scrolled {direction} {amount} notches at {px},{py}";
        }
        RequireRaw("scrolling");
        int wx, wy;
        if (x is not null && y is not null) { wx = x.Value; wy = y.Value; }
        else
        {
            var target = _windows.Target(_windows.List()) ?? throw new InvalidOperationException("there is no window to scroll");
            if (!target.IsForeground) _windows.Activate(new IntPtr(target.Handle));
            wx = target.Bounds.CenterX; wy = target.Bounds.CenterY;
        }
        EnsureReachable(RootWindowAt(wx, wy));
        _input.Wheel(wx, wy, direction, amount);
        return $"scrolled {direction} {amount} notches at {wx},{wy}";
    }, ct);

    private static AutomationElement? SafeParent(AutomationElement e)
    {
        try { return e.Parent; } catch { return null; }
    }

    // ---- windows and processes ----

    public Task<string> WindowCommandAsync(string operation, string target, Rect? bounds, CancellationToken ct) => OnUi(() =>
    {
        var w = _windows.Find(target) ?? throw new InvalidOperationException($"no window matches \"{target}\". Use window list to see them.");
        return _windows.Command(operation, w, bounds);
    }, ct);

    public Task<IReadOnlyList<ProcessInfo>> ListProcessesAsync(string? filter, CancellationToken ct) => Task.Run<IReadOnlyList<ProcessInfo>>(() =>
    {
        var list = new List<ProcessInfo>();
        foreach (var p in Process.GetProcesses())
        {
            using (p)
            {
                try
                {
                    var title = "";
                    try { title = p.MainWindowTitle; } catch { }
                    if (filter is not null && !p.ProcessName.Contains(filter, StringComparison.OrdinalIgnoreCase)
                        && !title.Contains(filter, StringComparison.OrdinalIgnoreCase)) continue;
                    list.Add(new ProcessInfo(p.Id, p.ProcessName, p.WorkingSet64, title, null));
                }
                catch { /* exited while listing */ }
            }
        }
        return list.OrderByDescending(p => p.WorkingSetBytes).ToList();
    }, ct);

    public Task<string> KillProcessAsync(string target, CancellationToken ct) => Task.Run(() =>
    {
        var t = target.Trim();
        var victims = int.TryParse(t, out var pid)
            ? new List<Process> { Process.GetProcessById(pid) }
            : Process.GetProcessesByName(Path.GetFileNameWithoutExtension(t)).ToList();
        if (victims.Count == 0) throw new InvalidOperationException($"no process matches \"{target}\"");
        var killed = 0;
        var errors = new List<string>();
        foreach (var p in victims)
        {
            using (p)
            {
                if (p.Id == Environment.ProcessId) { errors.Add("refused to kill AIRobot itself"); continue; }
                if (RiskClassifier.IsProtectedProcess(p.ProcessName)) { errors.Add($"{p.ProcessName} is a core Windows process"); continue; }
                try { p.Kill(); p.WaitForExit(3000); killed++; }
                catch (Exception ex) { errors.Add($"{p.ProcessName} ({p.Id}): {ex.Message}" + (IsElevated ? "" : " — it may need Administrator rights (powershell elevated: Stop-Process)")); }
            }
        }
        var text = $"killed {killed} of {victims.Count} process(es) matching \"{target}\"";
        if (errors.Count > 0) text += "; " + string.Join("; ", errors);
        if (killed == 0) throw new InvalidOperationException(text);
        return text;
    }, ct);

    public Task<string?> GetClipboardAsync(CancellationToken ct) => ClipboardAccess.GetText();

    public async Task<string> SetClipboardAsync(string text, CancellationToken ct)
    {
        await ClipboardAccess.SetText(text).ConfigureAwait(false);
        return $"the clipboard now holds {text.Length} characters";
    }

    // ---- pixels ----

    private Rect DefaultRegion()
    {
        var target = _windows.Target(_windows.List());
        return target is { IsMinimized: false } && !target.Bounds.IsEmpty ? target.Bounds : VirtualScreen();
    }

    public Task<ScreenImage> CaptureAsync(Rect? region, int maxLongestEdge, CancellationToken ct) => Task.Run(() =>
    {
        // Rect with X == int.MinValue is the tools' way of saying "every monitor".
        var r = region is { X: int.MinValue } ? VirtualScreen() : region ?? DefaultRegion();
        return ScreenReader.Capture(r, maxLongestEdge);
    }, ct);

    public async Task<IReadOnlyList<OcrLine>> RecognizeTextAsync(Rect? region, CancellationToken ct)
    {
        var r = region ?? DefaultRegion();
        return await ScreenReader.RecognizeAsync(r).WaitAsync(TimeSpan.FromSeconds(30), ct).ConfigureAwait(false);
    }

    // ---- facts ----

    public Task<string> DescribeSystemAsync(CancellationToken ct) => Task.Run(() =>
    {
        var sb = new StringBuilder();
        string product = RuntimeInformation.OSDescription;
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion");
            var name = key?.GetValue("ProductName") as string;
            var display = key?.GetValue("DisplayVersion") as string;
            var build = key?.GetValue("CurrentBuild") as string;
            if (name is not null)
            {
                // Windows 11 still reports "Windows 10" in ProductName; the build number tells them apart.
                if (int.TryParse(build, out var b) && b >= 22000) name = name.Replace("Windows 10", "Windows 11");
                product = $"{name} {display} (build {build})";
            }
        }
        catch { }
        sb.AppendLine($"Computer: {Environment.MachineName}; user {Environment.UserDomainName}\\{Environment.UserName}");
        sb.AppendLine($"OS: {product}, {RuntimeInformation.OSArchitecture}");
        sb.AppendLine($"AIRobot elevated (Administrator): {(IsElevated ? "yes" : "no — elevated apps cannot be controlled; powershell elevated=true asks via UAC")}");
        sb.AppendLine($"Uptime: {TimeSpan.FromMilliseconds(Environment.TickCount64):d\\.hh\\:mm}; CPUs: {Environment.ProcessorCount}; memory: {GC.GetGCMemoryInfo().TotalAvailableMemoryBytes / 1073741824.0:0.0} GB");
        try
        {
            foreach (var s in System.Windows.Forms.Screen.AllScreens)
                sb.AppendLine($"Display {s.DeviceName}: {s.Bounds.X},{s.Bounds.Y} {s.Bounds.Width}x{s.Bounds.Height}{(s.Primary ? " (primary)" : "")}");
        }
        catch { }
        foreach (var d in DriveInfo.GetDrives())
        {
            try { if (d.IsReady) sb.AppendLine($"Drive {d.Name} {d.DriveFormat} {d.DriveType}: {d.AvailableFreeSpace / 1073741824.0:0.0} GB free of {d.TotalSize / 1073741824.0:0.0} GB"); }
            catch { }
        }
        try
        {
            var power = System.Windows.Forms.SystemInformation.PowerStatus;
            if (power.BatteryChargeStatus != System.Windows.Forms.BatteryChargeStatus.NoSystemBattery)
                sb.AppendLine($"Battery: {power.BatteryLifePercent:P0}, {power.PowerLineStatus}");
        }
        catch { }
        sb.AppendLine($"PowerShell: Windows PowerShell 5.1{(Shells.FindPwsh() is { } pw ? $"; PowerShell 7 at {pw}" : "; PowerShell 7 not installed")}");
        sb.Append($"Controller programs (never typed into by default): {string.Join(", ", Controllers)}");
        return sb.ToString();
    }, ct);

    public async Task<IReadOnlyList<string>> DiagnoseAsync(CancellationToken ct)
    {
        var lines = new List<string>();
        void Check(bool ok, string text) => lines.Add((ok ? "✓ " : "✗ ") + text);

        Check(true, $"{RuntimeInformation.OSDescription} {RuntimeInformation.OSArchitecture}, .NET {Environment.Version}");
        Check(true, IsElevated ? "running as Administrator: can control elevated apps too" : "running as a standard user: apps running as Administrator cannot be controlled (UIPI)");
        try
        {
            var sw = Stopwatch.StartNew();
            var state = await ObserveAsync(ObserveScope.TargetWindow(), ct).ConfigureAwait(false);
            Check(state.Windows.Count > 0, $"window list: {state.Windows.Count} windows");
            Check(state.TargetWindow is not null, $"UI Automation: read {state.Elements.Count} elements of \"{state.TargetWindow?.Title}\" in {sw.ElapsedMilliseconds} ms");
        }
        catch (Exception ex) { Check(false, "UI Automation failed: " + ex.Message); }
        try
        {
            var shell = new ShellHost(_log);
            var r = await shell.RunAsync("$PSVersionTable.PSVersion.ToString()", ShellKind.PowerShell, null, TimeSpan.FromSeconds(20), ct).ConfigureAwait(false);
            Check(r.ExitCode == 0, $"Windows PowerShell {r.Stdout.Trim()}");
            var pwsh = Shells.FindPwsh();
            Check(true, pwsh is null ? "PowerShell 7 (pwsh): not installed (optional — winget install Microsoft.PowerShell)" : $"PowerShell 7: {pwsh}");
        }
        catch (Exception ex) { Check(false, "PowerShell failed: " + ex.Message); }
        try
        {
            var img = await CaptureAsync(new Rect(VirtualScreen().X, VirtualScreen().Y, 64, 64), 64, ct).ConfigureAwait(false);
            Check(img.Png.Length > 0, "screen capture works");
        }
        catch (Exception ex) { Check(false, "screen capture failed: " + ex.Message); }
        var langs = ScreenReader.OcrLanguages();
        Check(langs.Count > 0, langs.Count > 0 ? $"OCR languages: {string.Join(", ", langs)}" : "no OCR language installed (Settings > Time & language > Language > add a language with OCR)");
        try { await GetClipboardAsync(ct).ConfigureAwait(false); Check(true, "clipboard readable"); }
        catch (Exception ex) { Check(false, "clipboard: " + ex.Message); }
        Check(true, $"controller programs: {string.Join(", ", Controllers)} (set AIROBOT_CONTROLLERS to add more)");
        return lines;
    }

    public void Dispose()
    {
        _uia.Dispose();
        _ui.Dispose();
    }
}

/// <summary>Asks the person at the desk with a topmost Windows dialog. No answer within the timeout counts as no.</summary>
public sealed class MessageBoxApprover : IApprover
{
    private readonly SemaphoreSlim _one = new(1, 1);
    private readonly TimeSpan _timeout;
    private int _counter;

    public MessageBoxApprover(TimeSpan? timeout = null) => _timeout = timeout ?? TimeSpan.FromMinutes(2);

    public async Task<bool> ApproveAsync(ApprovalRequest request, CancellationToken ct)
    {
        await _one.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var title = $"AIRobot — allow this action? (#{Interlocked.Increment(ref _counter)})";
            var text = $"AIRobot (driven by your AI assistant) wants to:\n\n{request.Action}\n\n"
                       + $"Risk: {request.Risk.ToString().ToUpperInvariant()} — {request.Reason}\n\n"
                       + $"OK = allow once.   Cancel = refuse.\n(No answer within {_timeout.TotalMinutes:0} minutes counts as Cancel.)";
            var previous = GetForegroundWindow();
            var answer = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
            var thread = new Thread(() =>
            {
                try { answer.TrySetResult(MessageBoxW(IntPtr.Zero, text, title, MB_OKCANCEL | MB_ICONWARNING | MB_DEFBUTTON2 | MB_TOPMOST | MB_SETFOREGROUND | MB_SYSTEMMODAL)); }
                catch (Exception ex) { answer.TrySetException(ex); }
            }) { IsBackground = true };
            thread.Start();

            var finished = await Task.WhenAny(answer.Task, Task.Delay(_timeout, ct)).ConfigureAwait(false) == answer.Task;
            if (!finished)
            {
                var h = FindWindowW(null, title);
                if (h != IntPtr.Zero) PostMessageW(h, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
                return false;
            }
            var ok = await answer.Task.ConfigureAwait(false) == IDOK;
            // Give the keyboard back to whatever had it, so the approved action goes where it was aimed.
            if (previous != IntPtr.Zero && IsWindow(previous))
            {
                SetForegroundWindow(previous);
                await Task.Delay(150, CancellationToken.None).ConfigureAwait(false);
            }
            return ok;
        }
        finally { _one.Release(); }
    }
}

/// <summary>Process-wide setup that must happen before any window or input call.</summary>
public static class WindowsPlatform
{
    /// <summary>
    /// Per-monitor DPI awareness, so UI Automation bounds, mouse coordinates and screenshots are
    /// all the same physical pixels on every monitor (the app manifest asks for this too).
    /// </summary>
    public static void Initialize()
    {
        try { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2); } catch { }
    }
}
