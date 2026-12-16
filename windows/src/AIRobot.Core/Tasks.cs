using System.Collections.Concurrent;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace AIRobot.Core;

public enum TaskPhase { Running, Finished, Failed, Cancelled }

public sealed record StepRecord(string Description, bool Ok, string Detail);

public sealed class TaskRecord
{
    public required string Id { get; init; }
    public required string Goal { get; init; }
    public TaskPhase Phase { get; set; } = TaskPhase.Running;
    public List<StepRecord> Steps { get; } = new();
    public DateTimeOffset StartedAt { get; } = DateTimeOffset.Now;
    public DateTimeOffset? FinishedAt { get; set; }
    public string? Outcome { get; set; }
    internal CancellationTokenSource Cts { get; } = new();
    internal TaskCompletionSource Done { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}

public sealed record PlannedStep(string Tool, JsonObject Arguments, string Description);

/// <summary>
/// Runs goals in the background. A goal is either the name of an active skill or a list of simple
/// steps the <see cref="GoalParser"/> understands. Nothing here reasons: the model connected over
/// MCP is the brain, and a goal this cannot parse fails honestly instead of guessing.
/// Tasks live as long as the AIRobot process.
/// </summary>
public sealed class TaskManager
{
    private readonly ToolRegistry _tools;
    private readonly SkillStore _skills;
    private readonly Logger _log;
    private readonly ConcurrentDictionary<string, TaskRecord> _tasks = new();
    private int _counter;

    public TaskManager(ToolRegistry tools, SkillStore skills, Logger log)
    {
        _tools = tools;
        _skills = skills;
        _log = log;
    }

    public TaskRecord Start(string goal)
    {
        var id = $"t{Interlocked.Increment(ref _counter)}-{Guid.NewGuid().ToString("N")[..6]}";
        var task = new TaskRecord { Id = id, Goal = goal };
        _tasks[id] = task;
        _ = Task.Run(() => RunAsync(task));
        return task;
    }

    public IReadOnlyList<TaskRecord> List() => _tasks.Values.OrderBy(t => t.StartedAt).ToList();

    public bool Cancel(string id)
    {
        if (!_tasks.TryGetValue(id, out var t) || t.Phase != TaskPhase.Running) return false;
        t.Cts.Cancel();
        return true;
    }

    public async Task<TaskRecord?> AwaitAsync(string id, TimeSpan wait, CancellationToken ct)
    {
        if (!_tasks.TryGetValue(id, out var t)) return null;
        if (wait > TimeSpan.Zero && t.Phase == TaskPhase.Running)
        {
            try { await t.Done.Task.WaitAsync(wait, ct).ConfigureAwait(false); } catch (TimeoutException) { }
        }
        return t;
    }

    /// <summary>Runs a goal to completion in the caller's context (CLI "run").</summary>
    public async Task<TaskRecord> RunNowAsync(string goal, CancellationToken ct)
    {
        var t = Start(goal);
        using var reg = ct.Register(() => t.Cts.Cancel());
        await t.Done.Task.ConfigureAwait(false);
        return t;
    }

    private async Task RunAsync(TaskRecord task)
    {
        var ct = task.Cts.Token;
        try
        {
            List<PlannedStep> plan;
            var skill = _skills.FindActive(task.Goal);
            if (skill is not null)
            {
                plan = skill.Steps.Select(s => new PlannedStep(s.Tool, (JsonObject)s.Arguments.DeepClone(), s.Description ?? s.Tool)).ToList();
                task.Steps.Add(new StepRecord($"matched skill \"{skill.Name}\"", true, $"{plan.Count} steps"));
            }
            else
            {
                var parsed = GoalParser.Parse(task.Goal);
                if (parsed.Error is not null)
                {
                    Finish(task, TaskPhase.Failed, parsed.Error);
                    return;
                }
                plan = parsed.Steps;
            }

            var ok = await ExecutePlanAsync(task, plan, ct).ConfigureAwait(false);
            if (skill is not null) _skills.RecordRun(skill, ok);
            Finish(task, ok ? TaskPhase.Finished : TaskPhase.Failed, ok ? $"All {plan.Count} step(s) completed." : "Stopped at the first failed step.");
        }
        catch (OperationCanceledException)
        {
            Finish(task, TaskPhase.Cancelled, "Cancelled before the next step.");
        }
        catch (Exception ex)
        {
            _log.Error("task", ex.ToString());
            Finish(task, TaskPhase.Failed, ex.Message);
        }
    }

    private async Task<bool> ExecutePlanAsync(TaskRecord task, List<PlannedStep> plan, CancellationToken ct)
    {
        foreach (var step in plan)
        {
            ct.ThrowIfCancellationRequested();
            if (step.Tool == GoalParser.SleepTool)
            {
                var seconds = Args.Dbl(step.Arguments, "seconds") ?? 1;
                await Task.Delay(TimeSpan.FromSeconds(Math.Clamp(seconds, 0, 600)), ct).ConfigureAwait(false);
                task.Steps.Add(new StepRecord(step.Description, true, "waited"));
                continue;
            }
            var reply = await _tools.InvokeAsync(step.Tool, step.Arguments, ct).ConfigureAwait(false);
            task.Steps.Add(new StepRecord(step.Description, !reply.IsError, reply.Text));
            if (reply.IsError) return false;
            // Give the UI a moment to settle between steps: the next step usually reads it.
            await Task.Delay(250, ct).ConfigureAwait(false);
        }
        return true;
    }

    public async Task<(bool ok, string log)> RunSkillAsync(Skill skill, CancellationToken ct)
    {
        var record = new TaskRecord { Id = "skill", Goal = skill.Name };
        var plan = skill.Steps.Select(s => new PlannedStep(s.Tool, (JsonObject)s.Arguments.DeepClone(), s.Description ?? s.Tool)).ToList();
        var ok = await ExecutePlanAsync(record, plan, ct).ConfigureAwait(false);
        _skills.RecordRun(skill, ok);
        record.Phase = ok ? TaskPhase.Finished : TaskPhase.Failed;
        record.Outcome = ok ? $"Skill \"{skill.Name}\" completed ({skill.Status}, {skill.SuccessCount}✓/{skill.FailureCount}✗)." : $"Skill \"{skill.Name}\" failed.";
        return (ok, Describe(record));
    }

    private static void Finish(TaskRecord task, TaskPhase phase, string outcome)
    {
        task.Phase = phase;
        task.Outcome = outcome;
        task.FinishedAt = DateTimeOffset.Now;
        task.Done.TrySetResult();
    }

    public static string Describe(TaskRecord t)
    {
        var sb = new StringBuilder();
        sb.Append($"Task {t.Id} [{t.Phase.ToString().ToLowerInvariant()}]: {t.Goal}\n");
        for (var i = 0; i < t.Steps.Count; i++)
        {
            var s = t.Steps[i];
            sb.Append($"  {i + 1}. {(s.Ok ? "✓" : "✗")} {s.Description}");
            var detail = s.Detail.ReplaceLineEndings(" ").Trim();
            if (detail.Length > 0) sb.Append(" — ").Append(detail.Length > 300 ? detail[..300] + "…" : detail);
            sb.Append('\n');
        }
        if (t.Outcome is not null) sb.Append(t.Outcome);
        return sb.ToString().TrimEnd();
    }
}

/// <summary>
/// Turns simple imperative steps into tool calls: "open Notepad", "type 'hi' into the search box",
/// "press ctrl+s", "click Save", "run `Get-Process`", "wait for OK", "wait 2 seconds",
/// "switch to Outlook", "close Paint", "scroll down", "choose File > Save As".
/// </summary>
public static class GoalParser
{
    public const string SleepTool = "_sleep";

    public sealed record Result(List<PlannedStep> Steps, string? Error);

    private const RegexOptions O = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant;
    private const string Q = "[\"'“”‘’`]";

    public static Result Parse(string goal)
    {
        var steps = new List<PlannedStep>();
        foreach (var raw in Split(goal))
        {
            var segment = raw.Trim().TrimEnd('.', '!').Trim();
            if (segment.Length == 0) continue;
            var step = ParseStep(segment);
            if (step is null)
                return new Result(steps, $"I could not turn \"{segment}\" into a step. task_start understands simple steps (open, type, press, click, "
                    + "select, choose X > Y, run `command`, wait for, wait N seconds, switch to, close, scroll, run skill). "
                    + "Drive this one yourself with perform / powershell.");
            steps.Add(step);
        }
        return steps.Count == 0 ? new Result(steps, "The goal is empty.") : new Result(steps, null);
    }

    private static PlannedStep? ParseStep(string s)
    {
        Match m;

        if ((m = Regex.Match(s, @"^(?:run|execute)\s+(?:the\s+)?skill\s+" + Q + "?(.+?)" + Q + "?$", O)).Success)
            return new PlannedStep("skill_run", new JsonObject { ["skill_id"] = m.Groups[1].Value }, s);

        if ((m = Regex.Match(s, @"^(?:run|execute)\s+(?:(powershell|pwsh|cmd)\s*:?\s*)?`(.+)`(?:\s+in\s+(powershell|pwsh|cmd))?$", O)).Success
            || (m = Regex.Match(s, @"^(?:run|execute)\s+(?:(powershell|pwsh|cmd)\s*(?:command)?\s*:?\s*)" + Q + "(.+)" + Q + "()$", O)).Success)
        {
            var args = new JsonObject { ["command"] = m.Groups[2].Value };
            var shell = m.Groups[1].Success && m.Groups[1].Length > 0 ? m.Groups[1].Value : (m.Groups.Count > 3 && m.Groups[3].Success ? m.Groups[3].Value : null);
            if (!string.IsNullOrEmpty(shell)) args["shell"] = shell.ToLowerInvariant();
            return new PlannedStep("powershell", args, s);
        }

        if ((m = Regex.Match(s, @"^(?:open|go to|visit|browse to|navigate to|load)\s+((?:https?://|www\.)\S+)(?:\s+in\s+(.+))?$", O)).Success)
        {
            var args = new JsonObject { ["action"] = "open_url", ["url"] = m.Groups[1].Value };
            if (m.Groups[2].Success) args["application"] = m.Groups[2].Value;
            return new PlannedStep("perform", args, s);
        }

        if ((m = Regex.Match(s, @"^type\s+" + Q + "(.+)" + Q + @"(?:\s+(?:in|into)\s+(?:the\s+)?(.+))?$", O)).Success)
        {
            var args = new JsonObject { ["action"] = "type", ["text"] = m.Groups[1].Value };
            if (m.Groups[2].Success) args["target"] = m.Groups[2].Value;
            return new PlannedStep("perform", args, s);
        }

        if ((m = Regex.Match(s, @"^(?:wait|pause|sleep)\s+(?:for\s+)?(\d+(?:\.\d+)?)\s*(?:s|sec|secs|seconds?)$", O)).Success)
            return new PlannedStep(SleepTool, new JsonObject { ["seconds"] = double.Parse(m.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture) }, s);

        if ((m = Regex.Match(s, @"^wait\s+(?:for|until)\s+(?:the\s+)?(.+?)(?:\s+(?:to\s+)?(?:appear|appears|shows?|is shown|exists?))?$", O)).Success)
            return new PlannedStep("wait_for", new JsonObject { ["element"] = m.Groups[1].Value }, s);

        if ((m = Regex.Match(s, @"^(?:open|launch|start|run)\s+(?:the\s+)?(?:app\s+|application\s+|program\s+)?(.+?)(?:\s+app)?$", O)).Success)
            return new PlannedStep("launch_application", new JsonObject { ["application"] = m.Groups[1].Value.Trim('"', '\'') }, s);

        if ((m = Regex.Match(s, @"^(?:switch to|focus|activate|bring up|go to)\s+(?:the\s+)?(.+?)(?:\s+window)?$", O)).Success)
            return new PlannedStep("window", new JsonObject { ["operation"] = "focus", ["target"] = m.Groups[1].Value }, s);

        if ((m = Regex.Match(s, @"^(close|minimize|minimise|maximize|maximise|restore)\s+(?:the\s+)?(.+?)(?:\s+window)?$", O)).Success)
        {
            var op = m.Groups[1].Value.ToLowerInvariant().Replace("ise", "ize");
            return new PlannedStep("window", new JsonObject { ["operation"] = op, ["target"] = m.Groups[2].Value }, s);
        }

        if ((m = Regex.Match(s, @"^(?:choose|select|click|use)\s+(?:the\s+)?(?:menu\s+)?(.+?>.+?)(?:\s+(?:in|from)\s+(?:the\s+)?(.+?))?$", O)).Success)
        {
            var path = new JsonArray(m.Groups[1].Value.Split('>', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).Select(p => (JsonNode)JsonValue.Create(p)!).ToArray());
            var args = new JsonObject { ["action"] = "menu", ["path"] = path };
            if (m.Groups[2].Success) args["application"] = m.Groups[2].Value;
            return new PlannedStep("perform", args, s);
        }

        if ((m = Regex.Match(s, @"^select\s+" + Q + "?(.+?)" + Q + @"?\s+(?:in|from)\s+(?:the\s+)?(.+)$", O)).Success)
            return new PlannedStep("perform", new JsonObject { ["action"] = "select", ["option"] = m.Groups[1].Value, ["target"] = m.Groups[2].Value }, s);

        if ((m = Regex.Match(s, @"^scroll\s+(up|down|left|right)(?:\s+(\d+))?(?:\s+(?:times|notches))?(?:\s+in\s+(?:the\s+)?(.+))?$", O)).Success)
        {
            var args = new JsonObject { ["action"] = "scroll", ["direction"] = m.Groups[1].Value.ToLowerInvariant() };
            if (m.Groups[2].Success) args["amount"] = int.Parse(m.Groups[2].Value);
            if (m.Groups[3].Success) args["target"] = m.Groups[3].Value;
            return new PlannedStep("perform", args, s);
        }

        if ((m = Regex.Match(s, @"^(?:press|hit)\s+(?:the\s+)?(.+?)(?:\s+key)?$", O)).Success)
        {
            var what = m.Groups[1].Value.Trim().Trim('"', '\'');
            if (LooksLikeKeys(what))
                return new PlannedStep("perform", new JsonObject { ["action"] = "key", ["chord"] = what }, s);
            return new PlannedStep("perform", new JsonObject { ["action"] = "press", ["target"] = what }, s);
        }

        if ((m = Regex.Match(s, @"^(right[- ]click|double[- ]click)\s+(?:on\s+)?(?:the\s+)?(.+)$", O)).Success)
        {
            var action = m.Groups[1].Value.ToLowerInvariant().StartsWith("right") ? "right_click" : "double_click";
            return new PlannedStep("perform", new JsonObject { ["action"] = action, ["target"] = m.Groups[2].Value.Trim('"', '\'') }, s);
        }

        if ((m = Regex.Match(s, @"^(?:click|tap|choose|select|check|uncheck|toggle)\s+(?:on\s+)?(?:the\s+)?(.+)$", O)).Success)
        {
            var verb = s.Split(' ')[0].ToLowerInvariant();
            var action = verb is "check" or "uncheck" or "toggle" ? "toggle" : "press";
            return new PlannedStep("perform", new JsonObject { ["action"] = action, ["target"] = m.Groups[1].Value.Trim('"', '\'') }, s);
        }

        if ((m = Regex.Match(s, @"^(?:copy|put)\s+" + Q + "(.+)" + Q + @"\s+(?:to|on)\s+(?:the\s+)?clipboard$", O)).Success)
            return new PlannedStep("clipboard", new JsonObject { ["operation"] = "set", ["text"] = m.Groups[1].Value }, s);

        return null;
    }

    private static bool LooksLikeKeys(string text)
    {
        if (text.Contains('+')) return true;
        var chords = KeyChord.ParseSequence(text);
        return chords.Count > 0 && chords.All(c => c.Modifiers.Count > 0 || KeyChord.IsKnownKeyName(c.Key));
    }

    /// <summary>Splits on new lines, ";", "then", ", and" — never inside quotes or backticks.</summary>
    internal static List<string> Split(string goal)
    {
        var protectedText = new StringBuilder();
        var placeholders = new List<string>();
        var i = 0;
        while (i < goal.Length)
        {
            var c = goal[i];
            var close = c switch { '"' => '"', '\'' => '\'', '`' => '`', '“' => '”', '‘' => '’', _ => '\0' };
            // An apostrophe inside a word ("don't") is not a quote.
            var isQuote = close != '\0' && !(c == '\'' && i > 0 && char.IsLetter(goal[i - 1]));
            if (isQuote)
            {
                var end = goal.IndexOf(close, i + 1);
                if (end > i)
                {
                    placeholders.Add(goal.Substring(i, end - i + 1));
                    protectedText.Append('\u0001').Append(placeholders.Count - 1).Append('\u0002');
                    i = end + 1;
                    continue;
                }
            }
            protectedText.Append(c);
            i++;
        }
        var parts = Regex.Split(protectedText.ToString(), @"\s*(?:\r?\n|;|,\s*and then\s+|\s+and then\s+|,\s*then\s+|\s+then\s+|,\s*and\s+(?=(?:open|type|press|click|wait|run|switch|close|select|choose|scroll|launch|go)\b))\s*", O);
        return parts
            .Select(p => Regex.Replace(p, "\u0001(\\d+)\u0002", mm => placeholders[int.Parse(mm.Groups[1].Value)]))
            .Select(p => Regex.Replace(p, @"^(?:then|and)\s+", "", O).Trim())
            .Where(p => p.Length > 0)
            .ToList();
    }
}
