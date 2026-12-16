using System.Text;

namespace AIRobot.Core;

/// <summary>One thing the robot is about to do: what, how risky, and the code that does it.</summary>
public sealed record RobotAction(
    string Description,
    RiskLevel Risk,
    ActionClass Class,
    string BreakerKey,
    Func<CancellationToken, Task<string>> Run,
    string? Reason = null);

public sealed record ActionOutcome(bool Success, string Text, bool Refused = false);

/// <summary>The result of turning a plain-words target into an element.</summary>
public sealed record Resolution(UiElement? Element, IReadOnlyList<ElementMatch> Matches, ComputerState State, ElementQuery Query)
{
    public string NotFoundMessage()
    {
        var sb = new StringBuilder();
        if (Query.Id is not null)
        {
            sb.Append($"Element {Query.Id} is not in the latest snapshot (ids change every time a window is read). Call computer_state again and use a fresh id, or name the element in words.");
            return sb.ToString();
        }
        sb.Append($"No element matched \"{Query.Original}\" in \"{State.TargetWindow?.Title ?? "the target window"}\".");
        var near = SemanticFinder.Find(State.Elements, Query, 0.25).Take(6).ToList();
        if (near.Count > 0)
        {
            sb.Append(" Closest:");
            foreach (var m in near) sb.Append("\n  ").Append(m.Score.ToString("0.00")).Append(' ').Append(m.Element.Describe());
        }
        else
        {
            var some = State.Elements.Where(e => e.IsInteractive && !e.IsOffscreen).Take(15).ToList();
            if (some.Count > 0)
            {
                sb.Append(" Some controls that are there:");
                foreach (var e in some) sb.Append("\n  ").Append(e.Describe());
            }
            else sb.Append(" The window exposes no interactive elements to UI Automation — consider read_screen and pointer.");
        }
        if (!string.IsNullOrEmpty(State.Note)) sb.Append("\nNote: ").Append(State.Note);
        return sb.ToString();
    }
}

/// <summary>
/// The robot: perception, the safety gate, the approval prompt, execution, and the breaker's
/// memory of failures. Every tool goes through <see cref="ExecuteAsync"/>; nothing reaches the
/// desktop or a shell by another path.
/// </summary>
public sealed class RobotService : IDisposable
{
    private readonly object _lock = new();
    private ComputerState? _last;      // the snapshot whose element ids the model has been shown

    public IDesktop Desktop { get; }
    public ShellHost Shells { get; }
    public AccessProfile Profile { get; }
    public IApprover Approver { get; }
    public Logger Log { get; }
    public SafetyGate Gate { get; } = new();
    public bool AllowScreenshots { get; init; }

    public RobotService(IDesktop desktop, ShellHost shells, AccessProfile profile, IApprover approver, Logger log)
    {
        Desktop = desktop;
        Shells = shells;
        Profile = profile;
        Approver = approver;
        Log = log;
        desktop.AllowRawInput = profile.AllowsRawInput;
    }

    public ComputerState? LastState { get { lock (_lock) return _last; } }

    /// <summary>
    /// Reads the desktop. <paramref name="publishIds"/> marks this as the snapshot whose element ids
    /// ("e12") the model is shown — only computer_state and find do that. Internal reads (wait_for
    /// polling, resolving a target by name) must not renumber the ids the model is holding, or
    /// "e12" could silently come to mean a different control.
    /// </summary>
    public async Task<ComputerState> ObserveAsync(ObserveScope scope, CancellationToken ct, bool publishIds = false)
    {
        var state = await Desktop.ObserveAsync(scope, ct).ConfigureAwait(false);
        if (publishIds && scope.Kind != ObserveKind.Windows)
        {
            lock (_lock) _last = state;
        }
        return state;
    }

    public async Task<Resolution> ResolveAsync(string target, string? application, CancellationToken ct, bool publishIds = false)
    {
        var query = ElementQuery.Parse(target);
        if (query.Id is not null)
        {
            var last = LastState ?? new ComputerState();
            var element = last.Elements.FirstOrDefault(e => string.Equals(e.Id, query.Id, StringComparison.OrdinalIgnoreCase));
            var matches = element is null ? new List<ElementMatch>() : new List<ElementMatch> { new(element, 1.0) };
            return new Resolution(element, matches, last, query);
        }
        var scope = application is null ? ObserveScope.TargetWindow(detail: true) : ObserveScope.ForApplication(application, detail: true);
        var state = await ObserveAsync(scope, ct, publishIds).ConfigureAwait(false);
        var found = SemanticFinder.Find(state.Elements, query);
        return new Resolution(found.FirstOrDefault()?.Element, found, state, query);
    }

    /// <summary>Gate, ask, run, learn. Refusals come back as outcomes, never as exceptions.</summary>
    public async Task<ActionOutcome> ExecuteAsync(RobotAction action, CancellationToken ct)
    {
        var refusal = Gate.Evaluate(Profile, action.Class, action.Risk, action.BreakerKey);
        if (refusal is not null)
        {
            Log.Warn("safety", $"refused: {action.Description}: {refusal}");
            return new ActionOutcome(false, $"Refused: {refusal}. The action was: {action.Description}. This is a safety decision, not a failure to carry it out — do not retry it unchanged.", Refused: true);
        }

        if (Profile.NeedsApproval(action.Risk))
        {
            var request = new ApprovalRequest(action.Description, action.Risk, action.Reason ?? DefaultReason(action.Risk));
            bool approved;
            try { approved = await Approver.ApproveAsync(request, ct).ConfigureAwait(false); }
            catch (Exception ex) { Log.Warn("approval", $"prompt failed: {ex.Message}"); approved = false; }
            if (!approved)
            {
                Log.Info("approval", $"declined: {action.Description}");
                return new ActionOutcome(false, $"Refused: the user did not approve this {action.Risk.ToString().ToLowerInvariant()}-risk action ({action.Description}). Ask them how they want to proceed; do not retry it unchanged.", Refused: true);
            }
            Log.Info("approval", $"approved: {action.Description}");
        }

        try
        {
            var text = await action.Run(ct).ConfigureAwait(false);
            Gate.Record(action.BreakerKey, true);
            Log.Info("action", $"ok: {action.Description}");
            return new ActionOutcome(true, SecretRedactor.Redact(text));
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            Gate.Record(action.BreakerKey, false);
            Log.Warn("action", $"failed: {action.Description}: {ex.Message}");
            return new ActionOutcome(false, $"Failed: {action.Description}: {SecretRedactor.Redact(ex.Message)}");
        }
    }

    private static string DefaultReason(RiskLevel risk) => risk switch
    {
        RiskLevel.Critical => "critical actions are never performed without asking",
        RiskLevel.High => "this is hard to undo or visible to other people",
        _ => "the current access profile asks before actions that change things",
    };

    public void Dispose() => Shells.Dispose();
}
