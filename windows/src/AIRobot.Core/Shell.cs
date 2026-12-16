using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace AIRobot.Core;

public enum ShellKind { PowerShell, Pwsh, Cmd, Sh }

public sealed record ShellResult(int ExitCode, string Stdout, string Stderr, bool TimedOut, TimeSpan Duration, string? Note = null)
{
    public string Render()
    {
        var sb = new StringBuilder();
        sb.Append("[exit ").Append(ExitCode).Append(", ").Append(Duration.TotalSeconds.ToString("0.0")).Append("s]");
        if (TimedOut) sb.Append(" TIMED OUT — the process was killed");
        if (Note is not null) sb.Append(' ').Append(Note);
        sb.AppendLine();
        if (!string.IsNullOrWhiteSpace(Stdout)) sb.AppendLine(Stdout.TrimEnd());
        if (!string.IsNullOrWhiteSpace(Stderr)) sb.AppendLine("--- stderr ---").AppendLine(Stderr.TrimEnd());
        if (string.IsNullOrWhiteSpace(Stdout) && string.IsNullOrWhiteSpace(Stderr)) sb.AppendLine("(no output)");
        return sb.ToString().TrimEnd();
    }
}

public static class Shells
{
    public static ShellKind DefaultKind => OperatingSystem.IsWindows() ? ShellKind.PowerShell : ShellKind.Sh;

    public static ShellKind? Parse(string? name) => name?.Trim().ToLowerInvariant() switch
    {
        null or "" => null,
        "powershell" or "windows powershell" or "ps" or "powershell.exe" => ShellKind.PowerShell,
        "pwsh" or "powershell7" or "powershell 7" or "pwsh.exe" => ShellKind.Pwsh,
        "cmd" or "cmd.exe" or "command prompt" or "batch" => ShellKind.Cmd,
        "sh" or "bash" or "zsh" => ShellKind.Sh,
        _ => null,
    };

    public static string? FindPwsh()
    {
        var names = OperatingSystem.IsWindows() ? new[] { "pwsh.exe" } : new[] { "pwsh" };
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            foreach (var n in names)
            {
                try { var p = Path.Combine(dir.Trim('"'), n); if (File.Exists(p)) return p; } catch { }
            }
        }
        if (OperatingSystem.IsWindows())
        {
            var pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            var candidate = Path.Combine(pf, "PowerShell", "7", "pwsh.exe");
            if (File.Exists(candidate)) return candidate;
        }
        return null;
    }

    public static string Executable(ShellKind kind) => kind switch
    {
        ShellKind.PowerShell => OperatingSystem.IsWindows() ? "powershell.exe" : (FindPwsh() ?? "pwsh"),
        ShellKind.Pwsh => FindPwsh() ?? (OperatingSystem.IsWindows() ? "pwsh.exe" : "pwsh"),
        ShellKind.Cmd => "cmd.exe",
        _ => "/bin/sh",
    };

    public static bool IsPowerShell(ShellKind k) => k is ShellKind.PowerShell or ShellKind.Pwsh;

    internal static string EncodePowerShell(string script) => Convert.ToBase64String(Encoding.Unicode.GetBytes(script));

    internal static string Clip(string text, int max = 60_000)
    {
        if (text.Length <= max) return text;
        var head = max / 3;
        var tail = max - head;
        return text[..head] + $"\n… [{text.Length - max} characters omitted] …\n" + text[^tail..];
    }

    internal static void PrepareEnvironment(ProcessStartInfo psi)
    {
        EnvironmentScrubber.Scrub(psi.Environment);
        psi.Environment["AIROBOT"] = "1";
        psi.Environment["NO_COLOR"] = "1";
        psi.Environment["TERM"] = "dumb";
    }
}

/// <summary>
/// Runs commands: one-shot (with exit code, stdout, stderr, timeout), elevated via UAC, or in
/// persistent named sessions whose working directory and variables survive between calls.
/// The host applies no safety rules itself — every call reaches it through <see cref="RobotService"/>.
/// </summary>
public sealed class ShellHost : IDisposable
{
    private readonly ConcurrentDictionary<string, ShellSession> _sessions = new(StringComparer.OrdinalIgnoreCase);
    private readonly Logger _log;

    public ShellHost(Logger log) => _log = log;

    public async Task<ShellResult> RunAsync(string command, ShellKind kind, string? workingDirectory, TimeSpan timeout, CancellationToken ct)
    {
        var psi = new ProcessStartInfo
        {
            FileName = Shells.Executable(kind),
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            WorkingDirectory = ResolveDirectory(workingDirectory),
        };
        Shells.PrepareEnvironment(psi);
        switch (kind)
        {
            case ShellKind.PowerShell:
            case ShellKind.Pwsh:
                foreach (var a in PowerShellBaseArgs()) psi.ArgumentList.Add(a);
                psi.ArgumentList.Add("-EncodedCommand");
                psi.ArgumentList.Add(Shells.EncodePowerShell(
                    "$ProgressPreference='SilentlyContinue'; try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}; $global:LASTEXITCODE=0\n"
                    + command
                    + "\n$__ok=$?; if ($global:LASTEXITCODE) { exit $global:LASTEXITCODE }; if (-not $__ok) { exit 1 }"));
                break;
            case ShellKind.Cmd:
                psi.Arguments = "/D /S /C \"chcp 65001>nul & " + command + "\"";
                break;
            default:
                psi.ArgumentList.Add("-c");
                psi.ArgumentList.Add(command);
                break;
        }

        var sw = Stopwatch.StartNew();
        using var process = new Process { StartInfo = psi };
        process.Start();
        try { process.StandardInput.Close(); } catch { }
        var stdoutTask = process.StandardOutput.ReadToEndAsync();
        var stderrTask = process.StandardError.ReadToEndAsync();

        var timedOut = false;
        using (var cts = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            cts.CancelAfter(timeout);
            try
            {
                await process.WaitForExitAsync(cts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                timedOut = !ct.IsCancellationRequested;
                try { process.Kill(entireProcessTree: true); } catch { }
                if (!timedOut) throw;
            }
        }
        var stdout = await SafeRead(stdoutTask).ConfigureAwait(false);
        var stderr = await SafeRead(stderrTask).ConfigureAwait(false);
        var code = timedOut ? -1 : process.ExitCode;
        _log.Info("shell", $"{kind} exit={code} {sw.ElapsedMilliseconds}ms");
        return new ShellResult(code, Shells.Clip(stdout), Shells.Clip(stderr, 20_000), timedOut, sw.Elapsed);
    }

    /// <summary>
    /// Runs a PowerShell (or cmd) command as Administrator. Windows shows its UAC prompt, which the
    /// user must accept. Output goes through a temporary file because an elevated process cannot
    /// share pipes with an unelevated one.
    /// </summary>
    public async Task<ShellResult> RunElevatedAsync(string command, ShellKind kind, string? workingDirectory, TimeSpan timeout, CancellationToken ct)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("Elevation is only available on Windows.");
        var dir = Path.Combine(Path.GetTempPath(), "airobot-" + Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(dir);
        var outFile = Path.Combine(dir, "out.txt");
        var codeFile = Path.Combine(dir, "code.txt");
        var script = Path.Combine(dir, "run.ps1");
        var cwd = ResolveDirectory(workingDirectory);

        string body = command;
        if (kind == ShellKind.Cmd)
        {
            var batch = Path.Combine(dir, "run.cmd");
            File.WriteAllText(batch, "@echo off\r\nchcp 65001>nul\r\n" + command.ReplaceLineEndings("\r\n") + "\r\n", new UTF8Encoding(false));
            body = $"& cmd.exe /D /C '{batch.Replace("'", "''")}'";
        }
        string Q(string s) => "'" + s.Replace("'", "''") + "'";
        var text = string.Join("\r\n",
            "$ProgressPreference='SilentlyContinue'",
            $"Set-Location -LiteralPath {Q(cwd)}",
            "$global:LASTEXITCODE = 0; $global:__airobot_ok = $true",
            "try {",
            "  & { " + body + "\r\n$global:__airobot_ok = $? } *>&1 | Out-File -LiteralPath " + Q(outFile) + " -Encoding utf8 -Width 4096",
            "} catch { ($_ | Out-String) | Out-File -LiteralPath " + Q(outFile) + " -Append -Encoding utf8; $global:__airobot_ok = $false }",
            "$code = if ($global:LASTEXITCODE) { $global:LASTEXITCODE } elseif (-not $global:__airobot_ok) { 1 } else { 0 }",
            "Set-Content -LiteralPath " + Q(codeFile) + " -Value $code");
        File.WriteAllText(script, text, Encoding.UTF8); // with BOM: Windows PowerShell 5.1 reads BOM-less files as ANSI

        var exe = kind == ShellKind.Pwsh ? Shells.Executable(ShellKind.Pwsh) : "powershell.exe";
        var psi = new ProcessStartInfo(exe, $"-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{script}\"")
        {
            UseShellExecute = true,
            Verb = "runas",
            WindowStyle = ProcessWindowStyle.Hidden,
            WorkingDirectory = cwd,
        };
        var sw = Stopwatch.StartNew();
        Process? process;
        try
        {
            process = Process.Start(psi);
        }
        catch (Win32Exception ex) when (ex.NativeErrorCode == 1223)
        {
            TryDelete(dir);
            return new ShellResult(-1, "", "", false, sw.Elapsed, "The user declined the Windows UAC prompt. Nothing was run.");
        }
        if (process is null) { TryDelete(dir); throw new InvalidOperationException("Could not start an elevated PowerShell."); }

        var timedOut = false;
        using (process)
        using (var cts = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            cts.CancelAfter(timeout);
            try { await process.WaitForExitAsync(cts.Token).ConfigureAwait(false); }
            catch (OperationCanceledException)
            {
                timedOut = !ct.IsCancellationRequested;
                try { process.Kill(entireProcessTree: true); } catch { /* elevated: may be denied */ }
                if (!timedOut) { TryDelete(dir); throw; }
            }
        }
        var output = File.Exists(outFile) ? await File.ReadAllTextAsync(outFile, CancellationToken.None).ConfigureAwait(false) : "";
        var code = File.Exists(codeFile) && int.TryParse((await File.ReadAllTextAsync(codeFile, CancellationToken.None).ConfigureAwait(false)).Trim(), out var c) ? c : (timedOut ? -1 : 1);
        TryDelete(dir);
        return new ShellResult(code, Shells.Clip(output), "", timedOut, sw.Elapsed, "(ran as Administrator)");
    }

    // ---- Sessions ----

    public ShellSession Open(string name, ShellKind kind, string? workingDirectory)
    {
        return _sessions.GetOrAdd(name, n =>
        {
            _log.Info("shell", $"opening session {n} ({kind})");
            return new ShellSession(n, kind, ResolveDirectory(workingDirectory), _log);
        });
    }

    public ShellSession? Get(string name) => _sessions.TryGetValue(name, out var s) ? s : null;

    public IReadOnlyList<ShellSession> List() => _sessions.Values.OrderBy(s => s.Name).ToList();

    public bool Close(string name)
    {
        if (!_sessions.TryRemove(name, out var s)) return false;
        s.Dispose();
        return true;
    }

    public void Dispose()
    {
        foreach (var s in _sessions.Values) s.Dispose();
        _sessions.Clear();
    }

    internal static IEnumerable<string> PowerShellBaseArgs()
    {
        yield return "-NoLogo";
        yield return "-NoProfile";
        yield return "-NonInteractive";
        if (OperatingSystem.IsWindows())
        {
            yield return "-ExecutionPolicy";
            yield return "Bypass";
        }
        yield return "-OutputFormat";
        yield return "Text";
    }

    internal static string ResolveDirectory(string? dir)
    {
        if (!string.IsNullOrWhiteSpace(dir))
        {
            var expanded = Environment.ExpandEnvironmentVariables(dir.Trim().Trim('"'));
            if (expanded.StartsWith('~')) expanded = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + expanded[1..];
            if (Directory.Exists(expanded)) return Path.GetFullPath(expanded);
            throw new DirectoryNotFoundException($"working directory \"{dir}\" does not exist");
        }
        return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    }

    private static async Task<string> SafeRead(Task<string> t)
    {
        try { return await t.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
        catch { return ""; }
    }

    private static void TryDelete(string dir)
    {
        try { Directory.Delete(dir, recursive: true); } catch { }
    }
}

/// <summary>
/// A long-lived shell process. Each command is sent on one line and followed by an end marker
/// that carries the exit status and working directory, so the robot knows exactly when a command
/// finished and what it returned — no prompt scraping. PowerShell commands travel base64-encoded,
/// so quoting and Unicode survive intact, and are dot-sourced so variables persist.
/// </summary>
public sealed class ShellSession : IDisposable
{
    private const string MarkerPrefix = "__AIROBOT_END_";
    private const int MaxBuffer = 1_000_000;

    private readonly object _lock = new();
    private readonly Logger _log;
    private readonly StringBuilder _buffer = new();
    private Process _process = null!;
    private int _cursor;
    private string? _pendingId;
    private TaskCompletionSource<int>? _pending;

    public string Name { get; }
    public ShellKind Kind { get; }
    public string WorkingDirectory { get; private set; }
    public string? CurrentCommand { get; private set; }
    public DateTime? StartedAt { get; private set; }
    public int? LastExitCode { get; private set; }

    public bool IsBusy { get { lock (_lock) return _pending is { Task.IsCompleted: false }; } }
    public bool IsAlive { get { try { return !_process.HasExited; } catch { return false; } } }

    internal ShellSession(string name, ShellKind kind, string workingDirectory, Logger log)
    {
        Name = name;
        Kind = kind;
        WorkingDirectory = workingDirectory;
        _log = log;
        Launch();
    }

    private void Launch()
    {
        var psi = new ProcessStartInfo
        {
            FileName = Shells.Executable(Kind),
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            StandardInputEncoding = new UTF8Encoding(false),
            WorkingDirectory = WorkingDirectory,
        };
        Shells.PrepareEnvironment(psi);
        switch (Kind)
        {
            case ShellKind.PowerShell:
            case ShellKind.Pwsh:
                foreach (var a in ShellHost.PowerShellBaseArgs()) psi.ArgumentList.Add(a);
                psi.ArgumentList.Add("-Command");
                psi.ArgumentList.Add("-");
                break;
            case ShellKind.Cmd:
                psi.Arguments = "/Q /D /K chcp 65001>nul";
                break;
        }
        var process = new Process { StartInfo = psi, EnableRaisingEvents = true };
        process.OutputDataReceived += (_, e) => OnLine(e.Data);
        process.ErrorDataReceived += (_, e) => OnLine(e.Data);
        process.Exited += (_, _) =>
        {
            lock (_lock)
            {
                // A shell replaced by Restart() must not disturb the one that took its place.
                if (!ReferenceEquals(process, _process)) return;
                _buffer.Append("[shell process exited]\n");
                _pending?.TrySetResult(-1);
            }
        };
        lock (_lock) { _process = process; }
        process.Start();
        process.BeginOutputReadLine();
        process.BeginErrorReadLine();
        if (Shells.IsPowerShell(Kind))
        {
            _process.StandardInput.WriteLine("$ProgressPreference='SilentlyContinue'; try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}");
            _process.StandardInput.Flush();
        }
    }

    private static readonly System.Text.RegularExpressions.Regex CmdPrompt = new(@"^[A-Za-z]:\\[^>]*>\s*$");
    private static readonly System.Text.RegularExpressions.Regex PsPrompt = new(@"^(?:(?:PS [^>]*>|>>)\s?)+");

    private void OnLine(string? line)
    {
        if (line is null) return;
        if (Shells.IsPowerShell(Kind)) line = PsPrompt.Replace(line, "");
        lock (_lock)
        {
            var at = _pendingId is null ? -1 : line.IndexOf(MarkerPrefix + _pendingId, StringComparison.Ordinal);
            if (at >= 0)
            {
                if (at > 0) _buffer.Append(line[..at]).Append('\n');
                var rest = line[(at + MarkerPrefix.Length + _pendingId!.Length)..];
                _pending?.TrySetResult(ParseMarker(rest));
                return;
            }
            if (Kind == ShellKind.Cmd && CmdPrompt.IsMatch(line)) return;
            _buffer.Append(line).Append('\n');
            if (_buffer.Length > MaxBuffer)
            {
                var cut = _buffer.Length - MaxBuffer / 2;
                _buffer.Remove(0, cut);
                _cursor = Math.Max(0, _cursor - cut);
            }
        }
    }

    /// <summary>Parses the marker tail: PowerShell "|ok|code|cwd", cmd and sh "#code#cwd".</summary>
    private int ParseMarker(string rest)
    {
        int code;
        if (rest.StartsWith('|'))
        {
            var parts = rest.Split('|', 4);
            var ok = parts.Length > 1 && parts[1].Trim().Equals("True", StringComparison.OrdinalIgnoreCase);
            var native = parts.Length > 2 && int.TryParse(parts[2].Trim(), out var n) ? n : 0;
            code = native != 0 ? native : (ok ? 0 : 1);
            if (parts.Length > 3 && parts[3].Trim().Length > 0) WorkingDirectory = parts[3].Trim();
        }
        else
        {
            var parts = rest.Split('#', 3);
            code = parts.Length > 1 && int.TryParse(parts[1].Trim(), out var n) ? n : 0;
            if (parts.Length > 2 && parts[2].Trim().Length > 0) WorkingDirectory = parts[2].Trim();
        }
        LastExitCode = code;
        return code;
    }

    private string BuildLine(string command, string id)
    {
        switch (Kind)
        {
            case ShellKind.PowerShell:
            case ShellKind.Pwsh:
                var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(command));
                return "$global:LASTEXITCODE=0; $__aoe=$Error.Count; $__ao=$true; "
                    + "try { . ([ScriptBlock]::Create([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('" + b64 + "')))) 2>&1 | Out-String -Stream -Width 4096 } "
                    + "catch { $__ao=$false; ($_ | Out-String -Width 4096).TrimEnd() }; "
                    + "if ($Error.Count -ne $__aoe) { $__ao=$false }; "
                    + "Write-Output (\"" + MarkerPrefix + id + "|\" + $__ao + \"|\" + $global:LASTEXITCODE + \"|\" + (Get-Location).Path)";
            case ShellKind.Cmd:
                return command.ReplaceLineEndings("\r\n") + "\r\necho " + MarkerPrefix + id + "#%ERRORLEVEL%#%CD%";
            default:
                return command + "\nprintf '" + MarkerPrefix + id + "#%s#%s\\n' \"$?\" \"$PWD\"";
        }
    }

    public sealed record RunOutcome(bool Finished, int? ExitCode, string Output);

    /// <summary>Sends a command and waits up to <paramref name="wait"/> for it to finish.</summary>
    public async Task<RunOutcome> RunAsync(string command, TimeSpan wait, CancellationToken ct)
    {
        Task<int> completion;
        lock (_lock)
        {
            if (_pending is { Task.IsCompleted: false })
                throw new InvalidOperationException($"session \"{Name}\" is still running \"{CurrentCommand}\". Use read to see its output, or interrupt it.");
            if (!IsAlive) throw new InvalidOperationException($"session \"{Name}\" has exited. Close it and open a new one.");
            _pendingId = Guid.NewGuid().ToString("N")[..12];
            _pending = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
            completion = _pending.Task;
            CurrentCommand = command;
            StartedAt = DateTime.Now;
        }
        await _process.StandardInput.WriteLineAsync(BuildLine(command, _pendingId!)).ConfigureAwait(false);
        await _process.StandardInput.FlushAsync().ConfigureAwait(false);
        _log.Info("shell", $"session {Name}: command sent");

        var finished = await Task.WhenAny(completion, Task.Delay(wait, ct)).ConfigureAwait(false) == completion;
        if (finished) await Task.Delay(60, CancellationToken.None).ConfigureAwait(false); // let trailing stderr lines land
        return new RunOutcome(finished, finished ? completion.Result : null, ReadNew());
    }

    /// <summary>Everything printed since the last read.</summary>
    public string ReadNew()
    {
        lock (_lock)
        {
            var s = _buffer.ToString(_cursor, _buffer.Length - _cursor);
            _cursor = _buffer.Length;
            return Shells.Clip(s);
        }
    }

    /// <summary>
    /// Stops the running command. Delivering Ctrl+C to a hidden console is unreliable on Windows,
    /// so this ends the shell's process tree and starts a fresh shell in the same directory.
    /// Variables defined in the session are lost; the directory is kept.
    /// </summary>
    public void Restart()
    {
        lock (_lock) { _pending?.TrySetResult(-1); }
        try { _process.Kill(entireProcessTree: true); } catch { }
        try { _process.Dispose(); } catch { }
        lock (_lock) { _buffer.Append("[interrupted: shell restarted in ").Append(WorkingDirectory).Append("]\n"); }
        Launch();
    }

    public void Dispose()
    {
        try
        {
            if (!_process.HasExited) _process.Kill(entireProcessTree: true);
        }
        catch { }
        try { _process.Dispose(); } catch { }
    }
}
