using System.Text;
using System.Text.Json.Nodes;

namespace AIRobot.Core;

public sealed record ToolReply(string Text, bool IsError = false, string? ImagePngBase64 = null)
{
    public static ToolReply Fail(string text) => new(text, true);
}

public sealed class Tool
{
    public required string Name { get; init; }
    public required string Description { get; init; }
    public required Func<JsonObject> Schema { get; init; }
    public required Func<JsonObject?, CancellationToken, Task<ToolReply>> Run { get; init; }
}

/// <summary>
/// The tools offered to the model. Semantic first: name what is on screen ("press Save"), and the
/// robot works out how. Coordinates exist only in <c>pointer</c>, for surfaces UI Automation
/// cannot describe. Every state-changing tool goes through <see cref="RobotService.ExecuteAsync"/>.
/// </summary>
public sealed class ToolRegistry
{
    private readonly RobotService _robot;
    private readonly Dictionary<string, Tool> _tools = new(StringComparer.Ordinal);

    public TaskManager Tasks { get; }
    public SkillStore Skills { get; }
    public RobotService Robot => _robot;

    public ToolRegistry(RobotService robot, SkillStore skills)
    {
        _robot = robot;
        Skills = skills;
        Tasks = new TaskManager(this, skills, robot.Log);
        foreach (var tool in Build()) _tools[tool.Name] = tool;
    }

    public IReadOnlyList<Tool> All => _tools.Values.ToList();

    public bool Has(string name) => _tools.ContainsKey(name);

    public async Task<ToolReply> InvokeAsync(string name, JsonObject? args, CancellationToken ct)
    {
        if (!_tools.TryGetValue(name, out var tool)) return ToolReply.Fail($"No tool named \"{name}\".");
        try
        {
            var reply = await tool.Run(args, ct).ConfigureAwait(false);
            return reply with { Text = SecretRedactor.Redact(reply.Text) };
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            _robot.Log.Warn("tool", $"{name} threw: {ex}");
            return ToolReply.Fail($"{name} failed: {SecretRedactor.Redact(ex.Message)}");
        }
    }

    // ---- schema helpers ----

    private static JsonObject Schema(IEnumerable<(string name, JsonObject schema)> props, params string[] required)
    {
        var properties = new JsonObject();
        foreach (var (name, schema) in props) properties[name] = schema;
        var o = new JsonObject { ["type"] = "object", ["properties"] = properties, ["additionalProperties"] = false };
        if (required.Length > 0) o["required"] = new JsonArray(required.Select(r => (JsonNode)JsonValue.Create(r)!).ToArray());
        return o;
    }

    private static (string, JsonObject) S(string name, string description) => (name, new JsonObject { ["type"] = "string", ["description"] = description });
    private static (string, JsonObject) I(string name, string description) => (name, new JsonObject { ["type"] = "integer", ["description"] = description });
    private static (string, JsonObject) N(string name, string description) => (name, new JsonObject { ["type"] = "number", ["description"] = description });
    private static (string, JsonObject) B(string name, string description) => (name, new JsonObject { ["type"] = "boolean", ["description"] = description });
    private static (string, JsonObject) E(string name, string description, params string[] values) =>
        (name, new JsonObject { ["type"] = "string", ["description"] = description, ["enum"] = new JsonArray(values.Select(v => (JsonNode)JsonValue.Create(v)!).ToArray()) });
    private static (string, JsonObject) A(string name, string description) =>
        (name, new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" }, ["description"] = description });

    private static ToolReply Reply(ActionOutcome outcome, string? note = null)
    {
        if (!outcome.Success) return ToolReply.Fail(outcome.Text);
        var text = outcome.Text.StartsWith("Done", StringComparison.Ordinal) ? outcome.Text : "Done: " + outcome.Text;
        if (note is not null) text += "\n" + note;
        return new ToolReply(text);
    }

    internal static string Preview(string text, int max = 120)
    {
        var oneLine = text.ReplaceLineEndings(" ⏎ ");
        return "\"" + (oneLine.Length <= max ? oneLine : oneLine[..max] + "…") + "\"" + (text.Length > max ? $" ({text.Length} chars)" : "");
    }

    private static RiskLevel Max(RiskLevel a, RiskLevel b) => a > b ? a : b;

    private IEnumerable<Tool> Build()
    {
        yield return ComputerState();
        yield return Find();
        yield return Perform();
        yield return LaunchApplication();
        yield return Window();
        yield return PowerShell();
        yield return Terminal();
        yield return WaitFor();
        yield return Process();
        yield return Clipboard();
        yield return SystemInfo();
        yield return ReadScreen();
        yield return Pointer();
        if (_robot.AllowScreenshots) yield return Screenshot();
        yield return TaskStart();
        yield return TaskStatus();
        yield return TaskCancel();
        yield return SkillList();
        yield return SkillRun();
        yield return SkillSave();
    }

    // ---- perception ----

    private Tool ComputerState() => new()
    {
        Name = "computer_state",
        Description = "A compact, semantic snapshot of the Windows desktop: the foreground window, every open window (front to back), "
            + "and the interactive elements of the window being worked in, each with an id (e.g. e12) you can pass as a target. "
            + "Use this to see what is on screen before deciding what to do. Cheap; prefer it to a screenshot.",
        Schema = () => Schema(new[]
        {
            S("application", "Restrict to one application, by name, process name or window title. Omit for the window in front."),
            B("detail", "List up to 250 elements instead of 40. Default false."),
        }),
        Run = async (a, ct) =>
        {
            var app = Args.Str(a, "application");
            var detail = Args.Bool(a, "detail") ?? false;
            var scope = app is null ? ObserveScope.TargetWindow(detail) : ObserveScope.ForApplication(app, detail);
            var state = await _robot.ObserveAsync(scope, ct, publishIds: true).ConfigureAwait(false);
            return new ToolReply(state.Summary(detail ? 250 : 40));
        },
    };

    private Tool Find() => new()
    {
        Name = "find",
        Description = "Resolve a plain-words description of a UI target — \"the Send button\", \"search field\", \"e12\" — to the elements "
            + "that match, with scores. Use it to check something exists, or which of several things a phrase means. It does not click anything.",
        Schema = () => Schema(new[]
        {
            S("query", "What to look for, in plain words."),
            S("application", "Restrict to one application/window. Omit for the window in front."),
        }, "query"),
        Run = async (a, ct) =>
        {
            var query = Args.Str(a, "query");
            if (string.IsNullOrWhiteSpace(query)) return ToolReply.Fail("`query` is required.");
            var r = await _robot.ResolveAsync(query, Args.Str(a, "application"), ct, publishIds: true).ConfigureAwait(false);
            if (r.Element is null) return new ToolReply(r.NotFoundMessage());
            var lines = r.Matches.Take(8).Select((m, i) => $"{(i == 0 ? "→" : " ")} {m.Score:0.00} {m.Element.Describe()}  @{m.Element.Bounds}");
            return new ToolReply(string.Join("\n", lines));
        },
    };

    // ---- acting ----

    private Tool Perform() => new()
    {
        Name = "perform",
        Description = "Carry out one semantic action and report whether it worked. This is the main way to act. Name things as they "
            + "appear on screen (or by id from computer_state) — not coordinates. AIRobot picks the method (UI Automation patterns first, "
            + "real mouse/keyboard input as a fallback), asks the user before risky actions, and verifies where it can. "
            + "Actions: press, type, key, open_url, menu, scroll, focus_element, select, toggle, expand, collapse, right_click, double_click, hover. "
            + "A refusal (safety policy or the user said no) is not a failure to retry.",
        Schema = () => Schema(new[]
        {
            E("action", "What to do.", "press", "type", "key", "open_url", "menu", "scroll", "focus_element", "select", "toggle",
              "expand", "collapse", "right_click", "double_click", "hover"),
            S("target", "The element, in plain words (\"Save\", \"the email field\") or an id (\"e12\"). Required for element actions; optional for type and scroll."),
            S("text", "Text to type (type). With a target, the field's content is replaced; without, it is typed at the keyboard focus."),
            S("chord", "Keys for `key`: \"ctrl+s\", \"enter\", \"win+r\", \"alt+f4\", or a sequence \"ctrl+k ctrl+s\"."),
            S("url", "URL for open_url."),
            S("option", "For select: the option to choose in a combo box or list (e.g. \"Large\")."),
            S("application", "Application/window to act in (for menu, open_url, or to aim element lookups). Omit for the window in front."),
            A("path", "Menu path for `menu`, e.g. [\"File\", \"Save As...\"]."),
            E("direction", "Scroll direction.", "up", "down", "left", "right"),
            I("amount", "Scroll amount in wheel notches. Default 3."),
        }, "action"),
        Run = async (a, ct) =>
        {
            var action = Args.Str(a, "action")?.Trim().ToLowerInvariant();
            var target = Args.Str(a, "target");
            var app = Args.Str(a, "application");
            switch (action)
            {
                case "press": return await ElementAct(ElementVerb.Press, target, app, null, ct);
                case "focus_element": case "focus": return await ElementAct(ElementVerb.Focus, target, app, null, ct);
                case "toggle": return await ElementAct(ElementVerb.Toggle, target, app, null, ct);
                case "expand": return await ElementAct(ElementVerb.Expand, target, app, null, ct);
                case "collapse": return await ElementAct(ElementVerb.Collapse, target, app, null, ct);
                case "right_click": return await ElementAct(ElementVerb.RightClick, target, app, null, ct);
                case "double_click": return await ElementAct(ElementVerb.DoubleClick, target, app, null, ct);
                case "hover": return await ElementAct(ElementVerb.Hover, target, app, null, ct);
                case "select": return await ElementAct(ElementVerb.Select, target, app, Args.Str(a, "option") ?? Args.Str(a, "text"), ct);
                case "type":
                {
                    var text = Args.Str(a, "text");
                    if (text is null) return ToolReply.Fail("`text` is required for type.");
                    var violation = SafetyFloor.Violation(text);
                    if (violation is not null) return ToolReply.Fail($"Refused: {violation}. Typed text is checked like a command, because typing into a terminal runs it.");
                    if (target is not null) return await ElementAct(ElementVerb.SetText, target, app, text, ct);
                    var outcome = await _robot.ExecuteAsync(new RobotAction(
                        $"type {Preview(text)} at the keyboard focus", RiskLevel.Medium, ActionClass.RawInput, "type",
                        c => _robot.Desktop.TypeTextAsync(text, c)), ct);
                    return Reply(outcome);
                }
                case "key":
                {
                    var chordText = Args.Str(a, "chord") ?? Args.Str(a, "text");
                    var chords = chordText is null ? new List<KeyChord>() : KeyChord.ParseSequence(chordText);
                    if (chords.Count == 0) return ToolReply.Fail("`chord` is required for key, e.g. \"ctrl+s\" or \"enter\".");
                    var outcome = await _robot.ExecuteAsync(new RobotAction(
                        $"press {string.Join(" then ", chords)}", RiskClassifier.ForChord(chordText!), ActionClass.RawInput, "key:" + chordText,
                        c => _robot.Desktop.PressKeysAsync(chords, c)), ct);
                    return Reply(outcome);
                }
                case "open_url":
                {
                    var url = Args.Str(a, "url") ?? target;
                    if (string.IsNullOrWhiteSpace(url)) return ToolReply.Fail("`url` is required for open_url.");
                    url = url.Trim();
                    if (!url.Contains("://") && !url.Contains(':')) url = "https://" + url;
                    if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return ToolReply.Fail($"\"{url}\" is not a valid URL.");
                    if (uri.Scheme is "javascript" or "vbscript" or "data") return ToolReply.Fail($"Refused: {uri.Scheme}: URLs are not opened.");
                    var outcome = await _robot.ExecuteAsync(new RobotAction(
                        $"open {uri}" + (app is null ? "" : $" in {app}"), RiskLevel.Medium, ActionClass.Ui, "open_url",
                        c => _robot.Desktop.OpenUrlAsync(uri.ToString(), app, c)), ct);
                    return Reply(outcome);
                }
                case "menu":
                {
                    var path = Args.StrList(a, "path") ?? (target is null ? null : Args.StrList(new JsonObject { ["p"] = target }, "p"));
                    if (path is null || path.Count == 0) return ToolReply.Fail("`path` is required for menu, e.g. [\"File\", \"Save As...\"].");
                    var outcome = await _robot.ExecuteAsync(new RobotAction(
                        $"choose menu {string.Join(" > ", path)}" + (app is null ? "" : $" in {app}"),
                        Max(RiskLevel.Medium, RiskClassifier.ForPress(path[^1])), ActionClass.Ui, "menu:" + string.Join(">", path),
                        c => _robot.Desktop.SelectMenuAsync(app, path, c)), ct);
                    return Reply(outcome);
                }
                case "scroll":
                {
                    var direction = (Args.Str(a, "direction") ?? "down").ToLowerInvariant();
                    var amount = Math.Clamp(Args.Int(a, "amount") ?? 3, 1, 50);
                    UiElement? element = null;
                    if (target is not null)
                    {
                        var r = await _robot.ResolveAsync(target, app, ct);
                        if (r.Element is null) return ToolReply.Fail(r.NotFoundMessage());
                        element = r.Element;
                    }
                    var outcome = await _robot.ExecuteAsync(new RobotAction(
                        $"scroll {direction} {amount}" + (element is null ? "" : $" in {element.Describe()}"), RiskLevel.Low, ActionClass.Ui, "scroll",
                        c => _robot.Desktop.ScrollAsync(element, null, null, direction, amount, c)), ct);
                    return Reply(outcome);
                }
                default:
                    return ToolReply.Fail($"Unknown action \"{action}\". Use press, type, key, open_url, menu, scroll, focus_element, select, toggle, expand, collapse, right_click, double_click or hover.");
            }
        },
    };

    private async Task<ToolReply> ElementAct(ElementVerb verb, string? target, string? app, string? argument, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(target)) return ToolReply.Fail($"`target` is required for {verb.ToString().ToLowerInvariant()}.");
        var r = await _robot.ResolveAsync(target, app, ct).ConfigureAwait(false);
        if (r.Element is null) return ToolReply.Fail(r.NotFoundMessage());
        var el = r.Element;
        var window = r.State.TargetWindow?.Title ?? "the window";

        var risk = verb switch
        {
            ElementVerb.Press or ElementVerb.DoubleClick => RiskClassifier.ForPress(el.Name),
            ElementVerb.Select => Max(RiskLevel.Medium, RiskClassifier.ForPress(argument ?? el.Name)),
            ElementVerb.Focus or ElementVerb.Hover or ElementVerb.Expand or ElementVerb.Collapse or ElementVerb.ScrollIntoView => RiskLevel.Low,
            _ => RiskLevel.Medium,
        };
        var cls = verb is ElementVerb.RightClick or ElementVerb.DoubleClick or ElementVerb.Hover ? ActionClass.RawInput : ActionClass.Ui;
        var what = verb switch
        {
            ElementVerb.SetText => $"set {el.Describe()} to {(el.IsPassword ? "(hidden)" : Preview(argument ?? ""))}",
            ElementVerb.Select => $"select {Preview(argument ?? el.Name)} in {el.Describe()}",
            ElementVerb.Focus => $"focus {el.Describe()}",
            _ => $"{verb.ToString().ToLowerInvariant()} {el.Describe()}",
        };

        string? note = null;
        if (r.Matches.Count > 1 && Math.Abs(r.Matches[0].Score - r.Matches[1].Score) < 0.005 && r.Matches[1].Element != el)
            note = $"Note: \"{target}\" matched several elements equally; acted on the first. Others: "
                   + string.Join("; ", r.Matches.Skip(1).Take(3).Select(m => m.Element.Describe())) + ". Use an id to be exact.";

        var outcome = await _robot.ExecuteAsync(new RobotAction(
            $"{what} in \"{window}\"", risk, cls, $"{verb}:{el.Name}",
            c => _robot.Desktop.ActOnElementAsync(el, verb, argument, c)), ct).ConfigureAwait(false);
        return Reply(outcome, note);
    }

    private static readonly HashSet<string> ScriptHosts = new(StringComparer.OrdinalIgnoreCase)
    {
        "powershell", "pwsh", "cmd", "wscript", "cscript", "mshta", "rundll32", "regsvr32", "wsl", "bash", "msiexec", "reg", "schtasks", "sc",
    };

    private Tool LaunchApplication() => new()
    {
        Name = "launch_application",
        Description = "Launch an application, or bring it to the front if it is already running. Give a name as it appears in the Start menu "
            + "(\"Notepad\", \"Visual Studio Code\", \"Settings\", \"Microsoft Edge\"), an executable, a path, or a URI such as ms-settings:display. "
            + "Store (UWP) apps work too. Waits for the window and reports its title.",
        Schema = () => Schema(new[]
        {
            S("application", "The application name, executable, path or URI."),
            S("arguments", "Optional command-line arguments (desktop apps only)."),
        }, "application"),
        Run = async (a, ct) =>
        {
            var app = Args.Str(a, "application");
            if (string.IsNullOrWhiteSpace(app)) return ToolReply.Fail("`application` is required.");
            var arguments = Args.Str(a, "arguments");
            var combined = app + " " + (arguments ?? "");
            var violation = SafetyFloor.Violation(combined);
            if (violation is not null) return ToolReply.Fail($"Refused: {violation}.");
            var exe = Path.GetFileNameWithoutExtension(app.Trim('"'));
            var isScriptHost = ScriptHosts.Contains(exe) && !string.IsNullOrWhiteSpace(arguments);
            var (risk, reason) = isScriptHost ? RiskClassifier.ForCommand(arguments!) : (string.IsNullOrWhiteSpace(arguments) ? RiskLevel.Low : RiskLevel.Medium, "starts a program");
            if (isScriptHost) risk = Max(risk, RiskLevel.Medium);
            var outcome = await _robot.ExecuteAsync(new RobotAction(
                $"launch {app}" + (arguments is null ? "" : $" with arguments {Preview(arguments)}"), risk,
                isScriptHost ? ActionClass.Shell : ActionClass.Ui, "launch:" + app,
                c => _robot.Desktop.LaunchAsync(app, arguments, c), reason), ct);
            return Reply(outcome);
        },
    };

    private Tool Window() => new()
    {
        Name = "window",
        Description = "Manage top-level windows: list, focus (bring to front), minimize, maximize, restore, close, move or resize. "
            + "Target a window by title, application/process name, or handle (\"0x1A2B\") as shown by computer_state.",
        Schema = () => Schema(new[]
        {
            E("operation", "What to do.", "list", "focus", "minimize", "maximize", "restore", "close", "move", "resize"),
            S("target", "Window title, application name, or handle. Not needed for list."),
            I("x", "Left edge in screen pixels (move/resize)."),
            I("y", "Top edge in screen pixels (move/resize)."),
            I("width", "Width in pixels (move/resize)."),
            I("height", "Height in pixels (move/resize)."),
        }, "operation"),
        Run = async (a, ct) =>
        {
            var op = (Args.Str(a, "operation") ?? "list").ToLowerInvariant();
            if (op == "list")
            {
                var state = await _robot.ObserveAsync(ObserveScope.WindowsOnly, ct);
                return new ToolReply(state.Windows.Count == 0 ? "No windows." : string.Join("\n", state.Windows.Select(w => (w.IsForeground ? "* " : "  ") + w.Describe())));
            }
            var target = Args.Str(a, "target");
            if (string.IsNullOrWhiteSpace(target)) return ToolReply.Fail("`target` is required.");
            Rect? bounds = null;
            if (op is "move" or "resize")
            {
                var x = Args.Int(a, "x"); var y = Args.Int(a, "y"); var w = Args.Int(a, "width"); var h = Args.Int(a, "height");
                bounds = new Rect(x ?? int.MinValue, y ?? int.MinValue, w ?? 0, h ?? 0);
            }
            var risk = op == "close" ? RiskLevel.Medium : RiskLevel.Low;
            var outcome = await _robot.ExecuteAsync(new RobotAction($"{op} window {Preview(target)}", risk, ActionClass.Ui, $"window:{op}:{target}",
                c => _robot.Desktop.WindowCommandAsync(op, target, bounds, c)), ct);
            return Reply(outcome);
        },
    };

    // ---- shells ----

    private Tool PowerShell() => new()
    {
        Name = "powershell",
        Description = "Run a PowerShell (default), pwsh or cmd command and return its exit code, output and errors. Each call is a fresh process; "
            + "use `terminal` for a persistent session. This is the way to manage files, the registry, services, network, packages (winget), "
            + "scheduled tasks, WMI/CIM and anything else Windows exposes. elevated=true runs it as Administrator after the user accepts "
            + "Windows' UAC prompt. Goes through the safety policy: machine-destroying commands are refused outright, and risky ones need the user's approval.",
        Schema = () => Schema(new[]
        {
            S("command", "The command or script. Multi-line is fine."),
            E("shell", "Which shell. Default powershell (Windows PowerShell 5.1).", "powershell", "pwsh", "cmd"),
            S("working_directory", "Directory to run in. Default: the user's profile folder."),
            I("timeout_seconds", "Kill the command after this long. Default 120, max 3600."),
            B("elevated", "Run as Administrator (shows a UAC prompt). Default false."),
        }, "command"),
        Run = async (a, ct) =>
        {
            var command = Args.Str(a, "command");
            if (string.IsNullOrWhiteSpace(command)) return ToolReply.Fail("`command` is required.");
            var kind = Shells.Parse(Args.Str(a, "shell")) ?? Shells.DefaultKind;
            var elevated = Args.Bool(a, "elevated") ?? false;
            var timeout = TimeSpan.FromSeconds(Math.Clamp(Args.Int(a, "timeout_seconds") ?? 120, 1, 3600));
            var cwd = Args.Str(a, "working_directory");

            var violation = SafetyFloor.Violation(command);
            if (violation is not null) return ToolReply.Fail($"Refused: {violation}. No approval is offered for this.");
            var (risk, reason) = RiskClassifier.ForCommand(command);
            if (elevated) { risk = Max(risk, RiskLevel.High); reason += "; runs as Administrator"; }

            var outcome = await _robot.ExecuteAsync(new RobotAction(
                $"run in {kind}{(elevated ? " as Administrator" : "")}: {Preview(command, 300)}", risk, ActionClass.Shell, $"shell:{kind}",
                async c =>
                {
                    var result = elevated
                        ? await _robot.Shells.RunElevatedAsync(command, kind, cwd, timeout, c)
                        : await _robot.Shells.RunAsync(command, kind, cwd, timeout, c);
                    return result.Render();
                }, reason), ct);
            return outcome.Success ? new ToolReply(outcome.Text) : ToolReply.Fail(outcome.Text);
        },
    };

    private Tool Terminal() => new()
    {
        Name = "terminal",
        Description = "A persistent shell that AIRobot keeps open between calls, so the working directory, variables and loaded modules survive. "
            + "Operations: open, run (a command; waits up to wait_seconds, then returns what it has), read (new output from a long command), "
            + "interrupt (stops the command; restarts the shell in the same directory), close, list. Same safety policy as powershell. "
            + "The shell does not inherit the user's secrets from the environment.",
        Schema = () => Schema(new[]
        {
            E("operation", "What to do.", "open", "run", "read", "interrupt", "close", "list"),
            S("session", "Session name. Default \"default\"; use distinct names for parallel shells."),
            S("command", "The command, for run."),
            E("shell", "Shell for a new session. Default powershell.", "powershell", "pwsh", "cmd"),
            S("working_directory", "Starting directory for a new session."),
            I("wait_seconds", "For run: how long to wait for the command to finish before returning. Default 30, max 600."),
        }, "operation"),
        Run = async (a, ct) =>
        {
            var op = (Args.Str(a, "operation") ?? "").ToLowerInvariant();
            var name = Args.Str(a, "session") ?? "default";
            var kind = Shells.Parse(Args.Str(a, "shell")) ?? Shells.DefaultKind;
            var cwd = Args.Str(a, "working_directory");
            switch (op)
            {
                case "list":
                {
                    var sessions = _robot.Shells.List();
                    return new ToolReply(sessions.Count == 0 ? "No sessions." : string.Join("\n", sessions.Select(s =>
                        $"{s.Name}  [{s.Kind}]  {(s.IsBusy ? "running: " + Preview(s.CurrentCommand ?? "", 60) : "idle")}  cwd {s.WorkingDirectory}")));
                }
                case "open":
                {
                    var outcome = await _robot.ExecuteAsync(new RobotAction($"open {kind} session \"{name}\"", RiskLevel.Low, ActionClass.Shell, "terminal:open",
                        _ => { var s = _robot.Shells.Open(name, kind, cwd); return Task.FromResult($"session \"{s.Name}\" ({s.Kind}) ready in {s.WorkingDirectory}"); }), ct);
                    return Reply(outcome);
                }
                case "run":
                {
                    var command = Args.Str(a, "command");
                    if (string.IsNullOrWhiteSpace(command)) return ToolReply.Fail("`command` is required for run.");
                    var violation = SafetyFloor.Violation(command);
                    if (violation is not null) return ToolReply.Fail($"Refused: {violation}. No approval is offered for this.");
                    var (risk, reason) = RiskClassifier.ForCommand(command);
                    var wait = TimeSpan.FromSeconds(Math.Clamp(Args.Int(a, "wait_seconds") ?? 30, 1, 600));
                    var outcome = await _robot.ExecuteAsync(new RobotAction($"run in session \"{name}\": {Preview(command, 300)}", risk, ActionClass.Shell, $"terminal:{name}",
                        async c =>
                        {
                            var s = _robot.Shells.Get(name) ?? _robot.Shells.Open(name, kind, cwd);
                            var r = await s.RunAsync(command, wait, c);
                            var body = string.IsNullOrWhiteSpace(r.Output) ? "(no output)" : r.Output.TrimEnd();
                            return r.Finished
                                ? $"[exit {r.ExitCode}] cwd {s.WorkingDirectory}\n{body}"
                                : $"(still running after {wait.TotalSeconds:0}s — use operation read to collect more, or interrupt)\n{body}";
                        }, reason), ct);
                    return outcome.Success ? new ToolReply(outcome.Text) : ToolReply.Fail(outcome.Text);
                }
                case "read":
                {
                    var s = _robot.Shells.Get(name);
                    if (s is null) return ToolReply.Fail($"No session \"{name}\". Open one first.");
                    var text = s.ReadNew();
                    var status = s.IsBusy ? $"(still running: {Preview(s.CurrentCommand ?? "", 60)})" : $"(idle, last exit {s.LastExitCode?.ToString() ?? "-"}, cwd {s.WorkingDirectory})";
                    return new ToolReply((string.IsNullOrWhiteSpace(text) ? "(no new output)" : text.TrimEnd()) + "\n" + status);
                }
                case "interrupt":
                {
                    var s = _robot.Shells.Get(name);
                    if (s is null) return ToolReply.Fail($"No session \"{name}\".");
                    var outcome = await _robot.ExecuteAsync(new RobotAction($"interrupt session \"{name}\"", RiskLevel.Low, ActionClass.Shell, "terminal:interrupt",
                        _ => { s.Restart(); return Task.FromResult($"interrupted; the shell was restarted in {s.WorkingDirectory} (session variables were lost)"); }), ct);
                    return Reply(outcome);
                }
                case "close":
                    return _robot.Shells.Close(name) ? new ToolReply($"Closed session \"{name}\".") : ToolReply.Fail($"No session \"{name}\".");
                default:
                    return ToolReply.Fail("Unknown operation. Use open, run, read, interrupt, close or list.");
            }
        },
    };

    // ---- waiting ----

    private Tool WaitFor() => new()
    {
        Name = "wait_for",
        Description = "Wait until something is true — an element appears or disappears, an application comes to the front, a window with "
            + "some title opens — or a timeout elapses. Use it after an action that takes a moment, instead of polling computer_state.",
        Schema = () => Schema(new[]
        {
            S("element", "Wait for an element matching this description to appear (in the window in front, or `application`)."),
            S("element_gone", "Wait for an element matching this description to disappear."),
            S("application_frontmost", "Wait for this application/window to be in front."),
            S("window_title", "Wait for any window whose title contains this text."),
            S("application", "Where to look for element / element_gone."),
            I("timeout_seconds", "How long to wait. Default 15, max 300."),
        }),
        Run = async (a, ct) =>
        {
            var element = Args.Str(a, "element");
            var gone = Args.Str(a, "element_gone");
            var front = Args.Str(a, "application_frontmost");
            var title = Args.Str(a, "window_title");
            var app = Args.Str(a, "application");
            if (element is null && gone is null && front is null && title is null)
                return ToolReply.Fail("Give one of element, element_gone, application_frontmost or window_title.");
            var timeout = TimeSpan.FromSeconds(Math.Clamp(Args.Int(a, "timeout_seconds") ?? 15, 1, 300));
            var deadline = DateTime.UtcNow + timeout;
            string last = "";
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                if (element is not null || gone is not null)
                {
                    var r = await _robot.ResolveAsync(element ?? gone!, app, ct);
                    var present = r.Matches.FirstOrDefault() is { Score: >= 0.6 };
                    if (element is not null && present) return new ToolReply($"Condition met: {r.Matches[0].Element.Describe()} is there.");
                    if (gone is not null && !present) return new ToolReply($"Condition met: nothing matching \"{gone}\" remains.");
                    last = r.State.TargetWindow?.Title ?? "";
                }
                else
                {
                    var s = await _robot.ObserveAsync(ObserveScope.WindowsOnly, ct);
                    if (front is not null && s.Foreground is { } fg &&
                        (SemanticFinder.TextScore(fg.ProcessName, front) >= 0.75 || SemanticFinder.TextScore(fg.Title, front) >= 0.65))
                        return new ToolReply($"Condition met: {fg.Describe()} is in front.");
                    if (title is not null && s.Windows.FirstOrDefault(w => w.Title.Contains(title, StringComparison.OrdinalIgnoreCase)
                                                                         || SemanticFinder.TextScore(w.Title, title) >= 0.75) is { } match)
                        return new ToolReply($"Condition met: {match.Describe()}.");
                    last = s.Foreground?.Title ?? "";
                }
                if (DateTime.UtcNow >= deadline) break;
                await Task.Delay(500, ct);
            }
            return ToolReply.Fail($"Timed out after {timeout.TotalSeconds:0}s. The window in front is \"{last}\".");
        },
    };

    // ---- system ----

    private Tool Process() => new()
    {
        Name = "process",
        Description = "List running processes (by memory use, optionally filtered), or kill one by pid or name. Killing asks the user first; "
            + "core Windows processes are never killed.",
        Schema = () => Schema(new[]
        {
            E("operation", "What to do.", "list", "kill"),
            S("filter", "For list: only processes whose name or window title contains this."),
            S("target", "For kill: a pid or process name (all instances)."),
        }, "operation"),
        Run = async (a, ct) =>
        {
            var op = (Args.Str(a, "operation") ?? "list").ToLowerInvariant();
            if (op == "list")
            {
                var list = await _robot.Desktop.ListProcessesAsync(Args.Str(a, "filter"), ct);
                if (list.Count == 0) return new ToolReply("No matching processes.");
                var sb = new StringBuilder("pid      MB  name  — window\n");
                foreach (var p in list.Take(80))
                    sb.Append($"{p.Pid,6} {p.WorkingSetBytes / 1048576,6}  {p.Name}").Append(string.IsNullOrWhiteSpace(p.WindowTitle) ? "" : $"  — {p.WindowTitle}").Append('\n');
                return new ToolReply(sb.ToString().TrimEnd());
            }
            if (op != "kill") return ToolReply.Fail("Unknown operation. Use list or kill.");
            var target = Args.Str(a, "target");
            if (string.IsNullOrWhiteSpace(target)) return ToolReply.Fail("`target` is required for kill.");
            if (RiskClassifier.IsProtectedProcess(target.Trim()))
                return ToolReply.Fail($"Refused: {target} is a core Windows process; killing it would crash or log off the machine.");
            var outcome = await _robot.ExecuteAsync(new RobotAction($"kill process {target}", RiskLevel.High, ActionClass.System, "kill:" + target,
                c => _robot.Desktop.KillProcessAsync(target, c), "unsaved work in that program is lost"), ct);
            return Reply(outcome);
        },
    };

    private Tool Clipboard() => new()
    {
        Name = "clipboard",
        Description = "Read the clipboard's text, or put text on it (then paste with perform key ctrl+v). Secrets in clipboard text are redacted.",
        Schema = () => Schema(new[]
        {
            E("operation", "What to do.", "get", "set"),
            S("text", "For set: the text."),
        }, "operation"),
        Run = async (a, ct) =>
        {
            var op = (Args.Str(a, "operation") ?? "get").ToLowerInvariant();
            if (op == "get")
            {
                var text = await _robot.Desktop.GetClipboardAsync(ct);
                return new ToolReply(string.IsNullOrEmpty(text) ? "(the clipboard holds no text)" : text);
            }
            var value = Args.Str(a, "text");
            if (value is null) return ToolReply.Fail("`text` is required for set.");
            var outcome = await _robot.ExecuteAsync(new RobotAction($"put {Preview(value)} on the clipboard", RiskLevel.Low, ActionClass.Ui, "clipboard",
                c => _robot.Desktop.SetClipboardAsync(value, c)), ct);
            return Reply(outcome);
        },
    };

    private Tool SystemInfo() => new()
    {
        Name = "system_info",
        Description = "Facts about this PC: Windows version, user, whether AIRobot runs elevated, displays, drives, memory, battery, uptime, and the access profile in force.",
        Schema = () => Schema(Array.Empty<(string, JsonObject)>()),
        Run = async (_, ct) =>
        {
            var text = await _robot.Desktop.DescribeSystemAsync(ct);
            return new ToolReply(text + $"\nAIRobot access profile: {_robot.Profile.Name} (asks before actions above {_robot.Profile.AutoApproveUpTo.ToString().ToLowerInvariant()} risk; critical always asks)");
        },
    };

    private Tool ReadScreen() => new()
    {
        Name = "read_screen",
        Description = "Read the text on screen with Windows' built-in OCR, with the screen position of each line — for things UI Automation cannot "
            + "describe (games, canvases, remote desktops, some custom-drawn apps). Positions can be used with `pointer`. Prefer computer_state.",
        Schema = () => Schema(new[] { S("region", "Optional \"x,y,width,height\" in screen pixels. Omit for the window in front.") }),
        Run = async (a, ct) =>
        {
            var region = Rect.Parse(Args.Str(a, "region"));
            var lines = await _robot.Desktop.RecognizeTextAsync(region, ct);
            if (lines.Count == 0) return new ToolReply("No text was recognised.");
            return new ToolReply(string.Join("\n", lines.Select(l => $"{l.Text}    @{l.Bounds.CenterX},{l.Bounds.CenterY} ({l.Bounds})")));
        },
    };

    private Tool Pointer() => new()
    {
        Name = "pointer",
        Description = "Mouse input at exact screen coordinates (physical pixels, top-left origin): click, double_click, right_click, move, drag, scroll. "
            + "The tier below the semantic tools — use it only for surfaces with nothing UI Automation can name (a canvas, a game, a remote desktop). "
            + "Get coordinates from read_screen or a screenshot.",
        Schema = () => Schema(new[]
        {
            E("action", "What to do.", "click", "double_click", "right_click", "middle_click", "move", "drag", "scroll"),
            N("x", "X in screen pixels."),
            N("y", "Y in screen pixels."),
            N("to_x", "Drag end X."),
            N("to_y", "Drag end Y."),
            I("clicks", "Number of clicks for click. Default 1."),
            N("seconds", "Drag duration. Default 0.4."),
            E("direction", "Scroll direction.", "up", "down", "left", "right"),
            I("amount", "Scroll notches. Default 3."),
        }, "action", "x", "y"),
        Run = async (a, ct) =>
        {
            var x = Args.Dbl(a, "x"); var y = Args.Dbl(a, "y");
            if (x is null || y is null) return ToolReply.Fail("x and y are required.");
            int X = (int)Math.Round(x.Value), Y = (int)Math.Round(y.Value);
            var action = (Args.Str(a, "action") ?? "click").ToLowerInvariant();
            Func<CancellationToken, Task<string>> run;
            var risk = RiskLevel.Medium;
            switch (action)
            {
                case "move": run = c => _robot.Desktop.MoveMouseAsync(X, Y, c); risk = RiskLevel.Low; break;
                case "double_click": run = c => _robot.Desktop.ClickAtAsync(X, Y, MouseButton.Left, 2, c); break;
                case "right_click": run = c => _robot.Desktop.ClickAtAsync(X, Y, MouseButton.Right, 1, c); break;
                case "middle_click": run = c => _robot.Desktop.ClickAtAsync(X, Y, MouseButton.Middle, 1, c); break;
                case "scroll":
                    var dir = (Args.Str(a, "direction") ?? "down").ToLowerInvariant();
                    var amount = Math.Clamp(Args.Int(a, "amount") ?? 3, 1, 50);
                    run = c => _robot.Desktop.ScrollAsync(null, X, Y, dir, amount, c); risk = RiskLevel.Low; break;
                case "drag":
                    var tx = Args.Dbl(a, "to_x"); var ty = Args.Dbl(a, "to_y");
                    if (tx is null || ty is null) return ToolReply.Fail("drag needs to_x and to_y.");
                    var secs = Math.Clamp(Args.Dbl(a, "seconds") ?? 0.4, 0.05, 10);
                    run = c => _robot.Desktop.DragAsync(X, Y, (int)Math.Round(tx.Value), (int)Math.Round(ty.Value), secs, c); break;
                default:
                    var clicks = Math.Clamp(Args.Int(a, "clicks") ?? 1, 1, 3);
                    run = c => _robot.Desktop.ClickAtAsync(X, Y, MouseButton.Left, clicks, c); break;
            }
            var outcome = await _robot.ExecuteAsync(new RobotAction($"{action} at {X},{Y}", risk, ActionClass.RawInput, $"pointer:{action}", run), ct);
            return Reply(outcome);
        },
    };

    private Tool Screenshot() => new()
    {
        Name = "screenshot",
        Description = "Capture an image of the screen. Use only when nothing structured can describe a genuinely visual situation — it may show "
            + "information that structured reads would redact. The reply says how image pixels map to screen coordinates.",
        Schema = () => Schema(new[]
        {
            S("region", "Optional \"x,y,width,height\" in screen pixels. Omit for the window in front; \"screen\" for all monitors."),
            I("max_edge", "Longest image edge in pixels. Default 1280."),
        }),
        Run = async (a, ct) =>
        {
            var regionText = Args.Str(a, "region");
            Rect? region = regionText?.Trim().ToLowerInvariant() is "screen" or "all" or "desktop" ? new Rect(int.MinValue, 0, 0, 0) : Rect.Parse(regionText);
            var img = await _robot.Desktop.CaptureAsync(region, Math.Clamp(Args.Int(a, "max_edge") ?? 1280, 200, 4096), ct);
            var text = $"Captured {img.PixelWidth}x{img.PixelHeight} of screen region {img.Region}. "
                       + $"Screen X = {img.Region.X} + imageX / {img.Scale:0.####}; Screen Y = {img.Region.Y} + imageY / {img.Scale:0.####}.";
            return new ToolReply(text, false, Convert.ToBase64String(img.Png));
        },
    };

    // ---- tasks and skills ----

    private Tool TaskStart() => new()
    {
        Name = "task_start",
        Description = "Hand AIRobot a simple multi-step goal to run on its own, and get a task id back immediately. It understands steps such as "
            + "\"open Notepad, then type 'hello', then press ctrl+s\", \"run `Get-Service`\", \"wait for Save\", \"switch to Outlook\", "
            + "and the names of learned skills. Steps go through the same safety policy. Poll with task_status. For anything that needs judgment, "
            + "drive the steps yourself with the other tools.",
        Schema = () => Schema(new[] { S("goal", "What to do, as steps separated by \"then\", \";\" or new lines.") }, "goal"),
        Run = (a, _) =>
        {
            var goal = Args.Str(a, "goal");
            if (string.IsNullOrWhiteSpace(goal)) return Task.FromResult(ToolReply.Fail("`goal` is required."));
            var t = Tasks.Start(goal);
            return Task.FromResult(new ToolReply($"Started task {t.Id}.\nGoal: {goal}\nPoll task_status with this id."));
        },
    };

    private Tool TaskStatus() => new()
    {
        Name = "task_status",
        Description = "Check a task started with task_start: its phase and its step-by-step record. Omit the id to list all tasks.",
        Schema = () => Schema(new[]
        {
            S("task_id", "The task id. Omit to list every task."),
            I("wait_seconds", "Block up to this long for the task to finish. Default 0."),
        }),
        Run = async (a, ct) =>
        {
            var id = Args.Str(a, "task_id");
            if (id is null)
            {
                var all = Tasks.List();
                return new ToolReply(all.Count == 0 ? "No tasks." : string.Join("\n", all.Select(t => $"{t.Id}  [{t.Phase}]  {t.Goal}")));
            }
            var task = await Tasks.AwaitAsync(id, TimeSpan.FromSeconds(Math.Clamp(Args.Int(a, "wait_seconds") ?? 0, 0, 600)), ct);
            return task is null ? ToolReply.Fail($"No task with id {id}.") : new ToolReply(TaskManager.Describe(task), task.Phase == TaskPhase.Failed);
        },
    };

    private Tool TaskCancel() => new()
    {
        Name = "task_cancel",
        Description = "Ask a running task to stop. It stops before its next step.",
        Schema = () => Schema(new[] { S("task_id", "The task id.") }, "task_id"),
        Run = (a, _) =>
        {
            var id = Args.Str(a, "task_id");
            return Task.FromResult(id is not null && Tasks.Cancel(id) ? new ToolReply($"Asked task {id} to stop.") : ToolReply.Fail($"No running task with id {id}."));
        },
    };

    private Tool SkillList() => new()
    {
        Name = "skill_list",
        Description = "List the workflows AIRobot has stored and can replay. Only `active` skills run automatically from task_start; a `candidate` becomes active after two clean runs.",
        Schema = () => Schema(new[] { S("status", "Filter: active, candidate, deprecated.") }),
        Run = (a, _) =>
        {
            var skills = Skills.List(Args.Str(a, "status"));
            return Task.FromResult(new ToolReply(skills.Count == 0 ? "No skills stored." : string.Join("\n", skills.Select(s =>
                $"{s.Id}  [{s.Status}]  {s.Name}  ({s.SuccessCount}✓/{s.FailureCount}✗, {s.Steps.Count} steps)" + (string.IsNullOrEmpty(s.Description) ? "" : $" — {s.Description}")))));
        },
    };

    private Tool SkillRun() => new()
    {
        Name = "skill_run",
        Description = "Run a stored skill by id or name. Each step is an ordinary tool call and goes through the safety policy.",
        Schema = () => Schema(new[] { S("skill_id", "The skill id or name, from skill_list.") }, "skill_id"),
        Run = async (a, ct) =>
        {
            var id = Args.Str(a, "skill_id");
            var skill = id is null ? null : Skills.Get(id);
            if (skill is null) return ToolReply.Fail($"No skill \"{id}\".");
            var (ok, log) = await Tasks.RunSkillAsync(skill, ct);
            return new ToolReply(log, !ok);
        },
    };

    private Tool SkillSave() => new()
    {
        Name = "skill_save",
        Description = "Save a sequence of tool calls as a reusable skill, e.g. after working out how to do something. Steps are "
            + "[{\"tool\": \"launch_application\", \"arguments\": {\"application\": \"Notepad\"}}, …]. It starts as a candidate.",
        Schema = () =>
        {
            var steps = new JsonObject
            {
                ["type"] = "array",
                ["description"] = "The steps: objects with `tool` (a tool name) and `arguments` (that tool's arguments).",
                ["items"] = new JsonObject
                {
                    ["type"] = "object",
                    ["properties"] = new JsonObject
                    {
                        ["tool"] = new JsonObject { ["type"] = "string" },
                        ["arguments"] = new JsonObject { ["type"] = "object" },
                        ["description"] = new JsonObject { ["type"] = "string" },
                    },
                    ["required"] = new JsonArray("tool"),
                },
            };
            return Schema(new[]
            {
                S("name", "A short name, e.g. \"export report to pdf\"."),
                S("description", "What it does."),
                ("steps", steps),
                A("trigger_phrases", "Goals that should run this skill from task_start once it is active."),
            }, "name", "steps");
        },
        Run = (a, _) =>
        {
            var name = Args.Str(a, "name");
            if (string.IsNullOrWhiteSpace(name)) return Task.FromResult(ToolReply.Fail("`name` is required."));
            if (a?["steps"] is not JsonArray arr || arr.Count == 0) return Task.FromResult(ToolReply.Fail("`steps` must be a non-empty array."));
            var steps = new List<SkillStep>();
            foreach (var node in arr)
            {
                if (node is not JsonObject o || Args.Str(o, "tool") is not { } tool) return Task.FromResult(ToolReply.Fail("Every step needs a `tool`."));
                if (!Has(tool) || tool.StartsWith("skill_", StringComparison.Ordinal) || tool.StartsWith("task_", StringComparison.Ordinal))
                    return Task.FromResult(ToolReply.Fail($"\"{tool}\" cannot be a skill step."));
                steps.Add(new SkillStep { Tool = tool, Arguments = (o["arguments"] as JsonObject)?.DeepClone() as JsonObject ?? new JsonObject(), Description = Args.Str(o, "description") });
            }
            var skill = Skills.Save(name, Args.Str(a, "description") ?? "", steps, Args.StrList(a, "trigger_phrases") ?? new List<string>());
            return Task.FromResult(new ToolReply($"Saved skill {skill.Id} \"{skill.Name}\" ({steps.Count} steps) as a candidate."));
        },
    };
}
