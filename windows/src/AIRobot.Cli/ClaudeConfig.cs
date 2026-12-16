using System.Text.Json;
using System.Text.Json.Nodes;

namespace AIRobot.Cli;

/// <summary>Registers AIRobot in Claude Desktop's claude_desktop_config.json (classic and Microsoft Store installs).</summary>
internal static class ClaudeConfig
{
    private const string ServerName = "airobot";

    /// <summary>Every place Claude Desktop may read its config from on this machine.</summary>
    private static List<string> ConfigPaths(bool includeMissingDefault)
    {
        var paths = new List<string>();
        var roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var classic = Path.Combine(roaming, "Claude", "claude_desktop_config.json");
        if (Directory.Exists(Path.GetDirectoryName(classic)) || includeMissingDefault) paths.Add(classic);

        // The Microsoft Store (MSIX) build keeps a virtualized copy of AppData under its package.
        var packages = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Packages");
        if (Directory.Exists(packages))
        {
            foreach (var dir in Directory.EnumerateDirectories(packages, "Claude_*"))
            {
                var claudeDir = Path.Combine(dir, "LocalCache", "Roaming", "Claude");
                if (Directory.Exists(claudeDir)) paths.Add(Path.Combine(claudeDir, "claude_desktop_config.json"));
            }
        }
        return paths.Distinct(StringComparer.OrdinalIgnoreCase).ToList();
    }

    private static string ExePath() => Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "airobot.exe");

    public static int Install(string profile, bool allowScreenshots)
    {
        if (AIRobot.Core.AccessProfile.Named(profile) is null)
        {
            Console.Error.WriteLine($"unknown profile \"{profile}\" (read-only, guarded, trusted, full)");
            return 2;
        }
        var exe = ExePath();
        var serverArgs = new JsonArray("mcp", "--profile", profile);
        if (allowScreenshots) serverArgs.Add("--allow-screenshots");

        foreach (var path in ConfigPaths(includeMissingDefault: true))
        {
            JsonObject root;
            if (File.Exists(path))
            {
                var text = File.ReadAllText(path);
                try { root = JsonNode.Parse(string.IsNullOrWhiteSpace(text) ? "{}" : text) as JsonObject ?? new JsonObject(); }
                catch (JsonException ex)
                {
                    Console.Error.WriteLine($"{path} is not valid JSON ({ex.Message}); fix or delete it, then run install-claude again.");
                    return 1;
                }
                File.Copy(path, path + ".bak", overwrite: true);
            }
            else
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                root = new JsonObject();
            }
            if (root["mcpServers"] is not JsonObject servers)
            {
                servers = new JsonObject();
                root["mcpServers"] = servers;
            }
            servers[ServerName] = new JsonObject { ["command"] = exe, ["args"] = serverArgs.DeepClone() };
            File.WriteAllText(path, root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
            Console.WriteLine($"Registered AIRobot in {path}");
        }

        Console.WriteLine();
        Console.WriteLine("Restart Claude Desktop (quit it from the tray icon, then open it again) to load AIRobot.");
        Console.WriteLine();
        Console.WriteLine("For Claude Code, run:");
        Console.WriteLine($"  claude mcp add {ServerName} --scope user -- \"{exe}\" {string.Join(' ', serverArgs.Select(a => a!.ToString()))}");
        Console.WriteLine();
        Console.WriteLine("Keep airobot.exe where it is now — the configuration points at this path.");
        return 0;
    }

    public static int Uninstall()
    {
        var removed = 0;
        foreach (var path in ConfigPaths(includeMissingDefault: false).Where(File.Exists))
        {
            if (JsonNode.Parse(File.ReadAllText(path)) is JsonObject root && root["mcpServers"] is JsonObject servers && servers.Remove(ServerName))
            {
                File.Copy(path, path + ".bak", overwrite: true);
                File.WriteAllText(path, root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
                Console.WriteLine($"Removed AIRobot from {path}");
                removed++;
            }
        }
        if (removed == 0) Console.WriteLine("AIRobot was not registered with Claude Desktop.");
        return 0;
    }

    public static IEnumerable<string> Status()
    {
        var paths = ConfigPaths(includeMissingDefault: false).Where(File.Exists).ToList();
        if (paths.Count == 0)
        {
            yield return "• Claude Desktop config not found — run `airobot install-claude` after installing Claude Desktop.";
            yield break;
        }
        foreach (var path in paths)
        {
            JsonObject? entry = null;
            try { entry = (JsonNode.Parse(File.ReadAllText(path)) as JsonObject)?["mcpServers"]?[ServerName] as JsonObject; } catch { }
            if (entry is null) { yield return $"• {path}: AIRobot not registered (run `airobot install-claude`)"; continue; }
            var command = entry["command"]?.ToString() ?? "";
            var exists = File.Exists(command);
            yield return $"{(exists ? "✓" : "✗")} {path}: AIRobot registered → {command}{(exists ? "" : " (that file no longer exists — run install-claude again)")}";
        }
    }
}
