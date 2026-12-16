namespace AIRobot.Core;

/// <summary>
/// Minimal structured logger. Never writes to stdout: in MCP mode stdout carries the protocol.
/// </summary>
public sealed class Logger
{
    public enum Level { Debug, Info, Warn, Error }

    private readonly object _lock = new();
    private readonly string? _file;
    private readonly bool _stderr;
    private readonly Level _minimum;

    public static readonly Logger Disabled = new(null, false, Level.Error);

    public Logger(string? file, bool stderr, Level minimum = Level.Info)
    {
        _file = file;
        _stderr = stderr;
        _minimum = minimum;
        if (file is not null)
        {
            try { Directory.CreateDirectory(Path.GetDirectoryName(file)!); } catch { /* logging must never fail the robot */ }
        }
    }

    public void Debug(string category, string message) => Write(Level.Debug, category, message);
    public void Info(string category, string message) => Write(Level.Info, category, message);
    public void Warn(string category, string message) => Write(Level.Warn, category, message);
    public void Error(string category, string message) => Write(Level.Error, category, message);

    private void Write(Level level, string category, string message)
    {
        if (level < _minimum || (_file is null && !_stderr)) return;
        var line = $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff} {level.ToString().ToUpperInvariant(),-5} [{category}] {SecretRedactor.Redact(message)}";
        lock (_lock)
        {
            if (_stderr) { try { Console.Error.WriteLine(line); } catch { } }
            if (_file is not null) { try { File.AppendAllText(_file, line + Environment.NewLine); } catch { } }
        }
    }

    /// <summary>%LOCALAPPDATA%\AIRobot (or the platform equivalent).</summary>
    public static string DataDirectory()
    {
        var root = Environment.GetEnvironmentVariable("AIROBOT_HOME");
        if (!string.IsNullOrWhiteSpace(root)) return root;
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AIRobot");
    }
}
