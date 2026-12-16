using System.Globalization;
using System.Text.Json.Nodes;

namespace AIRobot.Core;

/// <summary>
/// Lenient readers for tool arguments. A model following a schema sometimes sends a number as a
/// string ("1320") or a boolean as "true"; both are accepted rather than rejected.
/// </summary>
public static class Args
{
    public static string? Str(JsonObject? args, string key)
    {
        if (args is null || !args.TryGetPropertyValue(key, out var node) || node is null) return null;
        if (node is JsonValue value)
        {
            if (value.TryGetValue<string>(out var s)) return s;
            return value.ToJsonString().Trim('"');
        }
        return node.ToJsonString();
    }

    public static double? Dbl(JsonObject? args, string key)
    {
        if (args is null || !args.TryGetPropertyValue(key, out var node) || node is not JsonValue value) return null;
        if (value.TryGetValue<double>(out var d)) return d;
        if (value.TryGetValue<string>(out var s)
            && double.TryParse(s.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out d)) return d;
        return null;
    }

    public static int? Int(JsonObject? args, string key)
    {
        var d = Dbl(args, key);
        return d is null ? null : (int)Math.Round(d.Value);
    }

    public static bool? Bool(JsonObject? args, string key)
    {
        if (args is null || !args.TryGetPropertyValue(key, out var node) || node is not JsonValue value) return null;
        if (value.TryGetValue<bool>(out var b)) return b;
        if (value.TryGetValue<string>(out var s))
        {
            if (bool.TryParse(s.Trim(), out b)) return b;
            if (s.Trim() is "1" or "yes") return true;
            if (s.Trim() is "0" or "no") return false;
        }
        return null;
    }

    /// <summary>An array of strings, or a single string split on "&gt;" (so "File &gt; Save As" works).</summary>
    public static List<string>? StrList(JsonObject? args, string key)
    {
        if (args is null || !args.TryGetPropertyValue(key, out var node) || node is null) return null;
        if (node is JsonArray array)
        {
            return array.Select(n => n is JsonValue v && v.TryGetValue<string>(out var s) ? s : n?.ToJsonString() ?? "")
                .Where(s => !string.IsNullOrWhiteSpace(s)).ToList();
        }
        var text = Str(args, key);
        if (text is null) return null;
        return text.Split('>', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
    }
}
