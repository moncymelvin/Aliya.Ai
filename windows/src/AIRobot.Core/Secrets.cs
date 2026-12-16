using System.Collections;
using System.Text.RegularExpressions;

namespace AIRobot.Core;

/// <summary>
/// Removes credentials from text before it leaves the machine (to the model). Applied to every
/// tool reply: shell output, OCR, field values, clipboard. Screenshots cannot be cleaned this way,
/// which is why the screenshot tool is opt-in.
/// </summary>
public static class SecretRedactor
{
    private const string Mask = "[REDACTED]";

    private static readonly Regex[] Tokens =
    {
        new(@"sk-ant-[A-Za-z0-9_\-]{20,}", RegexOptions.Compiled),
        new(@"\bsk-(?:proj-)?[A-Za-z0-9_\-]{20,}", RegexOptions.Compiled),
        new(@"\bgh[pousr]_[A-Za-z0-9]{30,}", RegexOptions.Compiled),
        new(@"\bgithub_pat_[A-Za-z0-9_]{30,}", RegexOptions.Compiled),
        new(@"\bglpat-[A-Za-z0-9_\-]{20,}", RegexOptions.Compiled),
        new(@"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b", RegexOptions.Compiled),
        new(@"\bxox[abprs]-[A-Za-z0-9-]{10,}", RegexOptions.Compiled),
        new(@"\bAIza[0-9A-Za-z\-_]{35}\b", RegexOptions.Compiled),
        new(@"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}", RegexOptions.Compiled),
        new(@"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----", RegexOptions.Compiled),
        new(@"(?i)\bAccountKey=[A-Za-z0-9+/=]{20,}", RegexOptions.Compiled),
    };

    private static readonly Regex Assignments = new(
        @"(?i)\b(password|passwd|pwd|secret|client_secret|api[_-]?key|access[_-]?token|auth[_-]?token|bearer)(\s*[:=]\s*|\s+)(""[^""]{4,}""|'[^']{4,}'|[^\s""',;]{4,})",
        RegexOptions.Compiled);

    public static string Redact(string? text)
    {
        if (string.IsNullOrEmpty(text)) return text ?? "";
        var result = text;
        foreach (var r in Tokens) result = r.Replace(result, Mask);
        result = Assignments.Replace(result, m => m.Groups[1].Value + m.Groups[2].Value + Mask);
        return result;
    }
}

/// <summary>Strips credential-looking variables from a child process's environment.</summary>
public static class EnvironmentScrubber
{
    private static readonly Regex Sensitive = new(
        @"(?i)(token|secret|password|passwd|api_?key|private_?key|credential|connection_?string|^aws_|^anthropic_|^openai_|^azure_client_secret|^gh_|^github_token|^npm_token|^nuget_api)",
        RegexOptions.Compiled);

    public static bool IsSensitive(string name) => Sensitive.IsMatch(name);

    public static void Scrub(IDictionary<string, string?> environment)
    {
        foreach (var key in environment.Keys.ToList())
            if (IsSensitive(key)) environment.Remove(key);
    }

    public static IEnumerable<string> SensitiveNames() =>
        Environment.GetEnvironmentVariables().Keys.Cast<object>().Select(k => k.ToString() ?? "").Where(IsSensitive);
}
