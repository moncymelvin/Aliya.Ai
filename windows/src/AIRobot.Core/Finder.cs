using System.Text;
using System.Text.RegularExpressions;

namespace AIRobot.Core;

/// <summary>
/// A plain-words description of a UI target — "the Send button", "search field", "e12" — parsed
/// into the text to match and the roles it implies. No model involved.
/// </summary>
public sealed record ElementQuery(string Text, IReadOnlySet<string> Roles, string? Id, string Original)
{
    private static readonly Regex IdPattern = new(@"^#?(e\d+)$", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex LabelledPattern = new(
        @"^(?<pre>.*?)\b(?:labell?ed|named|called|titled|that says|with (?:the )?(?:label|text|name|title))\s+(?<name>.+)$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex RoleSuffix = new(
        @"^(?<t>.*?)\s*\b(?<r>text field|text box|textbox|text area|input field|input box|edit box|field|input|box|"
        + @"button|btn|check ?box|tick ?box|toggle|switch|radio button|radio|drop ?down|combo ?box|select|picker|"
        + @"hyperlink|link|tab|menu item|menuitem|menu|list item|item|row|option|entry|tree item|node|icon|image|picture|"
        + @"label|slider|window|dialog)$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex Article = new(@"^(?:the|a|an)\s+", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static ElementQuery Parse(string phrase)
    {
        var original = phrase.Trim();
        var s = StripQuotes(original);

        var id = IdPattern.Match(s);
        if (id.Success) return new ElementQuery("", new HashSet<string>(), id.Groups[1].Value.ToLowerInvariant(), original);

        string text = s;
        string rolePart = s;
        var labelled = LabelledPattern.Match(s);
        if (labelled.Success)
        {
            text = StripQuotes(labelled.Groups["name"].Value);
            rolePart = labelled.Groups["pre"].Value.Trim();
        }

        var roles = new HashSet<string>();
        var suffix = RoleSuffix.Match(Article.Replace(rolePart, ""));
        if (suffix.Success)
        {
            foreach (var r in RolesFor(suffix.Groups["r"].Value)) roles.Add(r);
            if (!labelled.Success) text = suffix.Groups["t"].Value;
        }

        text = StripQuotes(Article.Replace(text.Trim(), "").Trim());
        return new ElementQuery(text, roles, null, original);
    }

    private static string StripQuotes(string s) => s.Trim().Trim('"', '\'', '“', '”', '‘', '’', '`').Trim();

    internal static IEnumerable<string> RolesFor(string word)
    {
        switch (Regex.Replace(word.ToLowerInvariant(), @"\s+", " "))
        {
            case "text field": case "text box": case "textbox": case "text area": case "input field":
            case "input box": case "edit box": case "field": case "input": case "box":
                return new[] { "edit", "document", "combobox" };
            case "button": case "btn":
                return new[] { "button", "splitbutton" };
            case "check box": case "checkbox": case "tick box": case "tickbox": case "toggle": case "switch":
                return new[] { "checkbox", "button" };
            case "radio button": case "radio":
                return new[] { "radiobutton" };
            case "drop down": case "dropdown": case "combo box": case "combobox": case "select": case "picker":
                return new[] { "combobox", "splitbutton" };
            case "hyperlink": case "link":
                return new[] { "hyperlink" };
            case "tab":
                return new[] { "tabitem" };
            case "menu item": case "menuitem": case "menu":
                return new[] { "menuitem", "menu" };
            case "list item": case "item": case "row": case "option": case "entry":
                return new[] { "listitem", "dataitem", "treeitem", "menuitem" };
            case "tree item": case "node":
                return new[] { "treeitem" };
            case "icon": case "image": case "picture":
                return new[] { "image", "button", "listitem" };
            case "label":
                return new[] { "text" };
            case "slider":
                return new[] { "slider" };
            case "window": case "dialog":
                return new[] { "window", "pane" };
            default:
                return Array.Empty<string>();
        }
    }
}

public sealed record ElementMatch(UiElement Element, double Score);

/// <summary>Scores elements against a query. Deterministic, local, cheap.</summary>
public static class SemanticFinder
{
    public const double DefaultMinimum = 0.5;

    public static List<ElementMatch> Find(IEnumerable<UiElement> elements, ElementQuery query, double minimum = DefaultMinimum)
    {
        var list = elements.ToList();
        var scored = new List<(ElementMatch m, int index)>();
        for (var i = 0; i < list.Count; i++)
        {
            var score = Score(list[i], query);
            if (score >= minimum) scored.Add((new ElementMatch(list[i], score), i));
        }
        return scored
            .OrderByDescending(p => Math.Round(p.m.Score, 3))
            .ThenByDescending(p => p.m.Element.IsInteractive)
            .ThenBy(p => p.m.Element.IsOffscreen)
            .ThenBy(p => p.index)
            .Select(p => p.m)
            .ToList();
    }

    public static double Score(UiElement e, ElementQuery q)
    {
        if (q.Id is not null) return string.Equals(e.Id, q.Id, StringComparison.OrdinalIgnoreCase) ? 1.0 : 0.0;

        double t;
        if (string.IsNullOrWhiteSpace(q.Text))
        {
            t = q.Roles.Count > 0 ? 0.6 : 0;
        }
        else
        {
            t = Math.Max(
                Math.Max(TextScore(e.Name, q.Text), TextScore(e.AutomationId, q.Text) * 0.85),
                Math.Max(TextScore(e.HelpText, q.Text) * 0.75, e.IsPassword ? 0 : TextScore(e.Value, q.Text) * 0.6));
        }
        if (t <= 0) return 0;

        if (q.Roles.Count > 0)
            t = q.Roles.Contains(e.Role) ? Math.Min(1.0, t + 0.08) : t * 0.75;
        if (!e.IsEnabled) t *= 0.85;
        if (e.IsOffscreen) t *= 0.75;
        if (e.Bounds.IsEmpty) t *= 0.9;
        if (e.IsInteractive) t = Math.Min(1.0, t + 0.02);
        return t;
    }

    public static double TextScore(string? candidate, string query)
    {
        var c = Normalize(candidate);
        var q = Normalize(query);
        if (c.Length == 0 || q.Length == 0) return 0;
        if (c == q) return 1.0;

        double best = 0;
        if (c.StartsWith(q, StringComparison.Ordinal)) best = Math.Max(best, q.Length >= 3 ? 0.85 : 0.6);
        if (Regex.IsMatch(c, $@"(^|\s){Regex.Escape(q)}(\s|$)")) best = Math.Max(best, 0.8);
        else if (c.Contains(q, StringComparison.Ordinal) && q.Length >= 3) best = Math.Max(best, 0.65);

        var ct = c.Split(' ', StringSplitOptions.RemoveEmptyEntries).ToHashSet();
        var qt = q.Split(' ', StringSplitOptions.RemoveEmptyEntries).ToList();
        if (qt.Count > 0)
        {
            var hits = qt.Count(ct.Contains);
            if (hits == qt.Count) best = Math.Max(best, 0.75);
            else best = Math.Max(best, 0.6 * hits / qt.Count);
        }

        var longer = Math.Max(c.Length, q.Length);
        if (Math.Abs(c.Length - q.Length) <= Math.Max(2, longer / 4))
        {
            var ratio = 1.0 - (double)Levenshtein(c, q) / longer;
            if (ratio >= 0.8) best = Math.Max(best, 0.7 * ratio);
        }
        return best;
    }

    public static string Normalize(string? s)
    {
        if (string.IsNullOrWhiteSpace(s)) return "";
        var sb = new StringBuilder(s.Length);
        foreach (var ch in s.ToLowerInvariant().Replace("…", "").Replace("...", "").Replace("&", ""))
            sb.Append(char.IsLetterOrDigit(ch) ? ch : ' ');
        return Regex.Replace(sb.ToString(), @"\s+", " ").Trim();
    }

    private static int Levenshtein(string a, string b)
    {
        var prev = new int[b.Length + 1];
        var cur = new int[b.Length + 1];
        for (var j = 0; j <= b.Length; j++) prev[j] = j;
        for (var i = 1; i <= a.Length; i++)
        {
            cur[0] = i;
            for (var j = 1; j <= b.Length; j++)
                cur[j] = Math.Min(Math.Min(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1));
            (prev, cur) = (cur, prev);
        }
        return prev[b.Length];
    }
}
