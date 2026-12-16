using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using AIRobot.Core;
using AIRobot.Win;

namespace AIRobot.Cli;

internal static class Program
{
    private const string Version = "0.1.0";

    private const string Help = """
        AIRobot for Windows — lets an AI assistant (Claude) see and operate this PC.

        Usage: airobot <command> [options]

          mcp                     Run the MCP server on stdin/stdout (this is what Claude starts).
          install-claude          Register AIRobot with Claude Desktop (and print the Claude Code command).
          uninstall-claude        Remove AIRobot from Claude Desktop's configuration.
          doctor                  Check UI Automation, PowerShell, OCR, capture and clipboard.
          state [--app NAME] [--detail]
                                  Print what AIRobot sees: windows and the controls of the window in front.
          tools                   List the tools AIRobot offers.
          do <tool> [json]        Call one tool directly, e.g.
                                    airobot do launch_application "{\"application\":\"Notepad\"}"
                                    airobot do perform "{\"action\":\"type\",\"text\":\"hello\"}"
          ps <command>            Run a PowerShell command through the safety policy.
          run "<goal>"            Run simple steps: airobot run "open Notepad, then type 'hi', then press ctrl+s"
          version

        Options:
          --profile NAME          read-only | guarded | trusted (default) | full
                                    guarded: asks before anything that changes something
                                    trusted: asks before high-risk actions (delete, send, kill, install, admin)
                                    full:    asks only before critical actions (payments, accounts, shutdown)
                                  Machine-destroying commands are refused under every profile.
          --allow-screenshots     Offer the screenshot tool (off by default: images cannot be redacted).
          --log-level LEVEL       debug | info | warn (default info). Logs: %LOCALAPPDATA%\AIRobot\logs
        """;

    private static async Task<int> Main(string[] argv)
    {
        WindowsPlatform.Initialize();
        var args = argv.ToList();
        var command = args.Count > 0 ? args[0].ToLowerInvariant() : "help";
        if (command is "mcp") return await RunMcpAsync(args);

        Console.OutputEncoding = new UTF8Encoding(false);
        try
        {
            switch (command)
            {
                case "help" or "--help" or "-h" or "/?": Console.WriteLine(Help); return 0;
                case "version" or "--version": Console.WriteLine($"airobot {Version} (Windows)"); return 0;
                case "install-claude": return ClaudeConfig.Install(Option(args, "--profile") ?? "trusted", Flag(args, "--allow-screenshots"));
                case "uninstall-claude": return ClaudeConfig.Uninstall();
                case "doctor": return await DoctorAsync(args);
                case "tools": return Tools(args);
                case "state":
                {
                    var call = new JsonObject { ["detail"] = Flag(args, "--detail") };
                    if (Option(args, "--app") is { } app) call["application"] = app;
                    return await CallAsync(args, "computer_state", call);
                }
                case "do":
                {
                    if (args.Count < 2) { Console.Error.WriteLine("usage: airobot do <tool> [json-arguments]"); return 2; }
                    var json = args.Count > 2 && !args[2].StartsWith("--", StringComparison.Ordinal) ? args[2] : "{}";
                    JsonObject? toolArgs;
                    try { toolArgs = JsonNode.Parse(json) as JsonObject; }
                    catch (JsonException ex) { Console.Error.WriteLine($"arguments are not valid JSON: {ex.Message}"); return 2; }
                    return await CallAsync(args, args[1], toolArgs ?? new JsonObject());
                }
                case "ps":
                {
                    var cmd = string.Join(' ', Positional(args));
                    return await CallAsync(args, "powershell", new JsonObject { ["command"] = cmd });
                }
                case "run":
                {
                    var goal = string.Join(' ', Positional(args));
                    using var robot = Build(args, interactive: true, out var tools);
                    var task = await tools.Tasks.RunNowAsync(goal, CancellationToken.None);
                    Console.WriteLine(TaskManager.Describe(task));
                    return task.Phase == TaskPhase.Finished ? 0 : 1;
                }
                default:
                    Console.Error.WriteLine($"unknown command \"{command}\"\n");
                    Console.WriteLine(Help);
                    return 2;
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("error: " + ex.Message);
            return 1;
        }
    }

    private static string? Option(List<string> args, string name)
    {
        var i = args.FindIndex(a => a.Equals(name, StringComparison.OrdinalIgnoreCase));
        return i >= 0 && i + 1 < args.Count ? args[i + 1] : null;
    }

    private static readonly HashSet<string> ValueOptions = new(StringComparer.OrdinalIgnoreCase) { "--profile", "--log-level", "--app" };

    /// <summary>The words after the command, without options — and without the values of options that take one.</summary>
    private static IEnumerable<string> Positional(List<string> args)
    {
        for (var i = 1; i < args.Count; i++)
        {
            if (ValueOptions.Contains(args[i])) { i++; continue; }
            if (args[i].StartsWith("--", StringComparison.Ordinal)) continue;
            yield return args[i];
        }
    }

    private static bool Flag(List<string> args, string name) => args.Any(a => a.Equals(name, StringComparison.OrdinalIgnoreCase));

    private static RobotService Build(List<string> args, bool interactive, out ToolRegistry tools)
    {
        var profileName = Option(args, "--profile") ?? Environment.GetEnvironmentVariable("AIROBOT_PROFILE") ?? "trusted";
        var profile = AccessProfile.Named(profileName) ?? throw new ArgumentException($"unknown profile \"{profileName}\" (read-only, guarded, trusted, full)");
        var level = (Option(args, "--log-level") ?? "info").ToLowerInvariant() switch
        {
            "debug" => Logger.Level.Debug,
            "warn" or "warning" => Logger.Level.Warn,
            "error" => Logger.Level.Error,
            _ => Logger.Level.Info,
        };
        var logFile = Path.Combine(Logger.DataDirectory(), "logs", $"airobot-{DateTime.Now:yyyyMMdd}.log");
        var log = new Logger(logFile, stderr: !interactive || level == Logger.Level.Debug, level);
        var shells = new ShellHost(log);
        var desktop = new WindowsDesktop(log, shells);
        IApprover approver = interactive && !Console.IsInputRedirected ? new ConsoleApprover() : new MessageBoxApprover();
        var robot = new RobotService(desktop, shells, profile, approver, log)
        {
            AllowScreenshots = Flag(args, "--allow-screenshots") || Environment.GetEnvironmentVariable("AIROBOT_ALLOW_SCREENSHOTS") == "1",
        };
        tools = new ToolRegistry(robot, new SkillStore(Path.Combine(Logger.DataDirectory(), "skills")));
        log.Info("startup", $"airobot {Version} profile={profile.Name} screenshots={robot.AllowScreenshots} elevated={desktop.IsElevated}");
        return robot;
    }

    private static async Task<int> RunMcpAsync(List<string> args)
    {
        // stdout is the protocol channel: nothing else may write to it.
        using var robot = Build(args, interactive: false, out var tools);
        using var cts = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; cts.Cancel(); };
        var server = new McpServer(tools, robot.Log, Version);
        await server.RunAsync(Console.OpenStandardInput(), Console.OpenStandardOutput(), cts.Token);
        return 0;
    }

    private static async Task<int> CallAsync(List<string> args, string tool, JsonObject toolArgs)
    {
        using var robot = Build(args, interactive: true, out var tools);
        if (!tools.Has(tool))
        {
            Console.Error.WriteLine($"no tool \"{tool}\". Tools: {string.Join(", ", tools.All.Select(t => t.Name))}");
            return 2;
        }
        var reply = await tools.InvokeAsync(tool, toolArgs, CancellationToken.None);
        Console.WriteLine(reply.Text);
        if (reply.ImagePngBase64 is not null)
        {
            var path = Path.Combine(Path.GetTempPath(), $"airobot-screenshot-{DateTime.Now:HHmmss}.png");
            await File.WriteAllBytesAsync(path, Convert.FromBase64String(reply.ImagePngBase64));
            Console.WriteLine($"(image saved to {path})");
        }
        return reply.IsError ? 1 : 0;
    }

    private static int Tools(List<string> args)
    {
        using var robot = Build(args, interactive: true, out var tools);
        foreach (var t in tools.All)
        {
            Console.WriteLine(t.Name);
            Console.WriteLine("    " + t.Description);
        }
        return 0;
    }

    private static async Task<int> DoctorAsync(List<string> args)
    {
        using var robot = Build(args, interactive: true, out _);
        Console.WriteLine($"AIRobot {Version} for Windows — access profile \"{robot.Profile.Name}\"\n");
        var lines = await robot.Desktop.DiagnoseAsync(CancellationToken.None);
        foreach (var l in lines) Console.WriteLine(l);
        Console.WriteLine();
        foreach (var l in ClaudeConfig.Status()) Console.WriteLine(l);
        return lines.Any(l => l.StartsWith("✗", StringComparison.Ordinal)) ? 1 : 0;
    }
}
