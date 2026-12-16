using AIRobot.Core;
using FlaUI.Core;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.UIA3;

namespace AIRobot.Win;

/// <summary>
/// UI Automation: Windows' accessibility tree. Reads a window into normalized
/// <see cref="UiElement"/>s (one cross-process round trip, thanks to a cache request) and
/// navigates menus and drop-downs. Works for Win32, WinForms, WPF, UWP/WinUI, Electron, Chrome
/// and Edge pages, Office and Java apps with the access bridge.
/// </summary>
internal sealed class Uia : IDisposable
{
    private const int MaxScan = 6000;
    private static readonly HashSet<string> Noise = new() { "thumb", "separator", "scrollbar" };
    private static readonly HashSet<string> NamedContext = new()
    {
        "text", "image", "group", "document", "window", "pane", "statusbar", "header", "toolbar", "list", "tree",
        "tab", "table", "datagrid", "menubar", "menu", "titlebar", "progressbar", "calendar", "appbar", "custom",
    };

    private readonly Logger _log;
    public UIA3Automation Automation { get; }

    public Uia(Logger log)
    {
        _log = log;
        Automation = new UIA3Automation();
        try
        {
            // An unresponsive application must not hang the robot.
            Automation.ConnectionTimeout = TimeSpan.FromSeconds(4);
            Automation.TransactionTimeout = TimeSpan.FromSeconds(8);
        }
        catch (Exception ex) { _log.Debug("uia", "timeouts not applied: " + ex.Message); }
    }

    public (List<UiElement> elements, int scanned, string? note) ReadWindow(IntPtr hwnd, int maxElements)
    {
        var root = Automation.FromHandle(hwnd);
        var raw = new List<UiElement>();
        var scanned = 0;
        string? note = null;
        var lib = Automation.PropertyLibrary.Element;
        var cache = new CacheRequest { TreeScope = TreeScope.Element };
        foreach (var p in new[] { lib.Name, lib.AutomationId, lib.ClassName, lib.ControlType, lib.BoundingRectangle,
                                  lib.IsEnabled, lib.IsOffscreen, lib.IsPassword, lib.HasKeyboardFocus, lib.HelpText })
            cache.Add(p);
        // Field values and toggle states come in the same round trip. Elements read through a cache
        // can refuse live calls (E_FAIL from WinUI Notepad and the file dialog), so FillStates reads
        // these cached values, and actions find the element again live (see Relocate).
        var pl = Automation.PatternLibrary;
        foreach (var pat in new[] { pl.ValuePattern, pl.TogglePattern, pl.SelectionItemPattern, pl.RangeValuePattern })
        {
            cache.Add(pat);
            cache.Add(pat.AvailabilityProperty);
        }
        var props = Automation.PropertyLibrary;
        foreach (var p in new[] { props.Value.Value, props.Value.IsReadOnly, props.Toggle.ToggleState, props.SelectionItem.IsSelected, props.RangeValue.Value })
            cache.Add(p);

        var cached = false;
        try
        {
            using (cache.Activate())
            {
                var all = root.FindAllDescendants();
                scanned = all.Length;
                foreach (var e in all.Take(MaxScan)) AddIfUseful(raw, e, hwnd);
            }
            cached = true;
        }
        catch (Exception ex)
        {
            // Some providers reject cache requests; read live (slower) rather than fail.
            _log.Debug("uia", "cached read failed, reading live: " + ex.Message);
            raw.Clear();
            var all = root.FindAllDescendants();
            scanned = all.Length;
            foreach (var e in all.Take(2000)) AddIfUseful(raw, e, hwnd);
            if (all.Length > 2000) note = $"large window: only the first 2000 of {all.Length} elements were read";
        }
        if (scanned > MaxScan) note = $"large window: only the first {MaxScan} of {scanned} elements were read";

        var kept = raw.Count > maxElements
            ? raw.Select((e, i) => (e, i)).OrderBy(p => p.e.IsOffscreen).ThenByDescending(p => p.e.IsInteractive).Take(maxElements).OrderBy(p => p.i).Select(p => p.e).ToList()
            : raw;
        for (var i = 0; i < kept.Count; i++) kept[i].Id = "e" + (i + 1);
        if (cached) { using (cache.Activate()) FillStates(kept); }
        else FillStates(kept);
        return (kept, scanned, note);
    }

    private static void AddIfUseful(List<UiElement> list, AutomationElement e, IntPtr hwnd)
    {
        var el = Convert(e, hwnd.ToInt64());
        if (el is null || Noise.Contains(el.Role)) return;
        var named = !string.IsNullOrWhiteSpace(el.Name);
        if (el.IsInteractive) { if (!el.Bounds.IsEmpty || named) list.Add(el); return; }
        if (named && NamedContext.Contains(el.Role) && !el.IsOffscreen) list.Add(el);
    }

    public static UiElement? Convert(AutomationElement e, long windowHandle)
    {
        try
        {
            var p = e.Properties;
            var r = p.BoundingRectangle.ValueOrDefault;
            return new UiElement
            {
                Name = (p.Name.ValueOrDefault ?? "").Trim(),
                Role = p.ControlType.ValueOrDefault.ToString().ToLowerInvariant(),
                AutomationId = NullIfEmpty(p.AutomationId.ValueOrDefault),
                ClassName = NullIfEmpty(p.ClassName.ValueOrDefault),
                HelpText = NullIfEmpty(p.HelpText.ValueOrDefault),
                Bounds = new Rect(r.X, r.Y, r.Width, r.Height),
                IsEnabled = p.IsEnabled.ValueOrDefault,
                IsOffscreen = p.IsOffscreen.ValueOrDefault,
                IsPassword = p.IsPassword.ValueOrDefault,
                IsFocused = p.HasKeyboardFocus.ValueOrDefault,
                WindowHandle = windowHandle,
                Native = e,
            };
        }
        catch
        {
            return null; // element vanished mid-read
        }
    }

    /// <summary>
    /// The element again, read live: an element from a cached read may refuse pattern calls, and the
    /// window may have changed since. Matches by automation id or name, then role, then the closest
    /// bounds; falls back to what is under the element's centre. Null when it cannot be found.
    /// </summary>
    public AutomationElement? Relocate(UiElement el)
    {
        if (el.WindowHandle == 0) return null;
        try
        {
            var root = Automation.FromHandle(new IntPtr(el.WindowHandle));
            var cf = Automation.ConditionFactory;
            var condition = el.AutomationId is { } id ? cf.ByAutomationId(id)
                : !string.IsNullOrEmpty(el.Name) ? cf.ByName(el.Name)
                : null;
            if (condition is not null)
            {
                var best = root.FindAllDescendants(condition)
                    .Select(c => (c, el: Convert(c, el.WindowHandle)))
                    .Where(p => p.el is not null && p.el.Role == el.Role)
                    .OrderBy(p => Distance(p.el!.Bounds, el.Bounds))
                    .Select(p => p.c)
                    .FirstOrDefault();
                if (best is not null) return best;
            }
            if (!el.Bounds.IsEmpty)
            {
                var at = Automation.FromPoint(new System.Drawing.Point((int)(el.Bounds.X + el.Bounds.Width / 2), (int)(el.Bounds.Y + el.Bounds.Height / 2)));
                for (var i = 0; i < 4 && at is not null; i++)
                {
                    var c = Convert(at, el.WindowHandle);
                    if (c is not null && c.Role == el.Role && c.Name == el.Name) return at;
                    try { at = at.Parent; } catch { break; }
                }
            }
        }
        catch (Exception ex) { _log.Debug("uia", "relocate failed: " + ex.Message); }
        return null;
    }

    private static double Distance(Rect a, Rect b) =>
        Math.Abs(a.X - b.X) + Math.Abs(a.Y - b.Y) + Math.Abs(a.Width - b.Width) + Math.Abs(a.Height - b.Height);

    private static string? NullIfEmpty(string? s) => string.IsNullOrWhiteSpace(s) ? null : s;

    /// <summary>Values of fields and states of toggles — live reads, so only for the elements that matter.</summary>
    private static void FillStates(List<UiElement> elements)
    {
        var budget = 60;
        foreach (var el in elements)
        {
            if (budget <= 0) break;
            if (el.Native is not AutomationElement e || el.IsOffscreen) continue;
            try
            {
                switch (el.Role)
                {
                    case "edit" or "combobox" or "document" or "spinner" when !el.IsPassword:
                        budget--;
                        if (e.Patterns.Value.TryGetPattern(out var vp))
                        {
                            var v = vp.Value.ValueOrDefault;
                            if (!string.IsNullOrEmpty(v)) el.Value = v.Length > 500 ? v[..500] + "…" : v;
                        }
                        break;
                    case "slider":
                        budget--;
                        if (e.Patterns.RangeValue.TryGetPattern(out var rv)) el.Value = rv.Value.ValueOrDefault.ToString("0.##");
                        break;
                    case "checkbox" or "button":
                        if (el.Role == "button" && budget < 20) break;
                        budget--;
                        if (e.Patterns.Toggle.TryGetPattern(out var tp)) el.ToggleState = tp.ToggleState.ValueOrDefault.ToString().ToLowerInvariant();
                        break;
                    case "radiobutton" or "tabitem" or "listitem":
                        budget--;
                        if (e.Patterns.SelectionItem.TryGetPattern(out var sp) && sp.IsSelected.ValueOrDefault) el.ToggleState = "selected";
                        break;
                }
            }
            catch { /* a value we could not read is just not shown */ }
        }
    }

    public UiElement? Focused()
    {
        try
        {
            var e = Automation.FocusedElement();
            if (e is null) return null;
            var el = Convert(e, 0);
            if (el is not null && !el.IsPassword && e.Patterns.Value.TryGetPattern(out var vp))
            {
                var v = vp.Value.ValueOrDefault;
                if (!string.IsNullOrEmpty(v)) el.Value = v.Length > 200 ? v[..200] + "…" : v;
            }
            return el;
        }
        catch { return null; }
    }

    // ---- menus ----

    /// <summary>
    /// Walks a menu path: expands each item, then invokes the last. Handles classic Win32 menus,
    /// WinForms/WPF menus and ribbon-less modern apps that expose MenuItems; submenus that pop up as
    /// separate top-level windows are searched too.
    /// </summary>
    public string SelectMenu(IntPtr hwnd, IReadOnlyList<string> path, Action<int, int> click)
    {
        var root = Automation.FromHandle(hwnd);
        AutomationElement? current = null;
        for (var i = 0; i < path.Count; i++)
        {
            var name = path[i];
            var candidates = new List<AutomationElement>();
            if (current is not null) candidates.AddRange(SafeFind(current, ControlType.MenuItem));
            candidates.AddRange(PopupMenuItems());
            if (i == 0 || candidates.Count == 0) candidates.AddRange(SafeFind(root, ControlType.MenuItem));
            var best = candidates
                .Select(c => (c, score: SemanticFinder.TextScore(SafeName(c), name)))
                .Where(p => p.score >= 0.6)
                .OrderByDescending(p => p.score)
                .FirstOrDefault().c;
            if (best is null)
            {
                var seen = candidates.Select(SafeName).Where(n => n.Length > 0).Distinct().Take(20);
                throw new InvalidOperationException($"menu item \"{name}\" not found" + (i > 0 ? $" under \"{path[i - 1]}\"" : "")
                    + $". Visible menu items: {string.Join(", ", seen)}");
            }
            var last = i == path.Count - 1;
            if (!last && best.Patterns.ExpandCollapse.TryGetPattern(out var ec)) ec.Expand();
            else if (best.Patterns.Invoke.TryGetPattern(out var inv)) inv.Invoke();
            else if (best.Patterns.SelectionItem.TryGetPattern(out var sel)) sel.Select();
            else if (best.Patterns.LegacyIAccessible.TryGetPattern(out var la)) la.DoDefaultAction();
            else if (best.TryGetClickablePoint(out var pt)) click(pt.X, pt.Y);
            else throw new InvalidOperationException($"menu item \"{name}\" cannot be activated");
            current = best;
            Thread.Sleep(last ? 150 : 350);
        }
        return $"chose {string.Join(" > ", path)} via UI Automation";
    }

    private IEnumerable<AutomationElement> PopupMenuItems()
    {
        try
        {
            var desktop = Automation.GetDesktop();
            return desktop.FindAllChildren(cf => cf.ByControlType(ControlType.Menu))
                .SelectMany(m => SafeFind(m, ControlType.MenuItem))
                .ToList();
        }
        catch { return Array.Empty<AutomationElement>(); }
    }

    private static IEnumerable<AutomationElement> SafeFind(AutomationElement root, ControlType type)
    {
        try { return root.FindAllDescendants(cf => cf.ByControlType(type)); }
        catch { return Array.Empty<AutomationElement>(); }
    }

    public static string SafeName(AutomationElement e)
    {
        try { return e.Properties.Name.ValueOrDefault ?? ""; } catch { return ""; }
    }

    // ---- drop-downs and lists ----

    /// <summary>Opens a combo box (or list) and chooses the option whose text best matches.</summary>
    public string SelectOption(AutomationElement box, string option, Action<int, int> click)
    {
        if (box.Patterns.ExpandCollapse.TryGetPattern(out var ec))
        {
            try { ec.Expand(); } catch { }
            Thread.Sleep(350);
        }
        var items = new List<AutomationElement>();
        items.AddRange(SafeFind(box, ControlType.ListItem));
        items.AddRange(SafeFind(box, ControlType.MenuItem));
        items.AddRange(SafeFind(box, ControlType.TreeItem));
        items.AddRange(SafeFind(box, ControlType.DataItem));
        if (items.Count == 0)
        {
            try
            {
                var desktop = Automation.GetDesktop();
                foreach (var popup in desktop.FindAllChildren())
                {
                    var t = popup.Properties.ControlType.ValueOrDefault;
                    if (t is ControlType.List or ControlType.Menu or ControlType.Window or ControlType.Pane)
                    {
                        items.AddRange(SafeFind(popup, ControlType.ListItem));
                        items.AddRange(SafeFind(popup, ControlType.MenuItem));
                    }
                    if (items.Count > 0) break;
                }
            }
            catch { }
        }
        var best = items
            .Select(i => (i, score: SemanticFinder.TextScore(SafeName(i), option)))
            .Where(p => p.score >= 0.6)
            .OrderByDescending(p => p.score)
            .FirstOrDefault().i;

        if (best is null)
        {
            // An editable combo box takes typed values.
            if (box.Patterns.Value.TryGetPattern(out var vp) && !vp.IsReadOnly.ValueOrDefault)
            {
                vp.SetValue(option);
                return $"typed \"{option}\" into the combo box via UI Automation";
            }
            var seen = items.Select(SafeName).Where(n => n.Length > 0).Distinct().Take(25);
            if (ec is not null) { try { ec.Collapse(); } catch { } }
            throw new InvalidOperationException($"option \"{option}\" not found. Options: {string.Join(", ", seen)}");
        }

        string how;
        if (best.Patterns.SelectionItem.TryGetPattern(out var sel)) { sel.Select(); how = "selected"; }
        else if (best.Patterns.Invoke.TryGetPattern(out var inv)) { inv.Invoke(); how = "invoked"; }
        else if (best.TryGetClickablePoint(out var pt)) { click(pt.X, pt.Y); how = "clicked"; }
        else throw new InvalidOperationException($"option \"{SafeName(best)}\" cannot be chosen");
        Thread.Sleep(150);
        if (ec is not null)
        {
            try { if (ec.ExpandCollapseState.ValueOrDefault == ExpandCollapseState.Expanded) ec.Collapse(); } catch { }
        }
        return $"{how} option \"{SafeName(best)}\" via UI Automation";
    }

    public void Dispose() => Automation.Dispose();
}
