using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace Wtf.Wizard;

/// <summary>What does the work: the script in production, a stand-in in tests and snapshots.</summary>
internal interface ISetupEngine
{
    /// <summary>
    /// Runs one request to its end. <paramref name="log"/> gets each line as it is written, on the caller's thread when
    /// that has a synchronization context (a window). Cancelling stops the work at once, with every program it started.
    /// </summary>
    Task<SetupResult> RunAsync(SetupRequest request, Action<LogLine> log, CancellationToken cancel);
}

/// <summary>
/// Runs <c>scripts\Invoke-Setup.ps1</c> of a setup folder with Windows' own PowerShell. The request, with its secrets,
/// goes through standard input only: the command line holds nothing but the script's path.
/// </summary>
internal sealed class PowerShellEngine(string setupFolder) : ISetupEngine
{
    private static readonly TimeSpan PipeGrace = TimeSpan.FromSeconds(3);

    /// <summary>Windows PowerShell by its full path: never one that PATH or the current folder finds.</summary>
    public static string PowerShellPath { get; } = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");

    public static ProcessStartInfo StartInfo(string setupFolder)
    {
        var info = new ProcessStartInfo(PowerShellPath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = Environment.SystemDirectory,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = new UTF8Encoding(false),
        };
        foreach (var a in (string[])["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(setupFolder, "scripts", "Invoke-Setup.ps1")])
            info.ArgumentList.Add(a);
        // One inherited from PowerShell 7 would hide Windows PowerShell's own modules from it.
        info.Environment.Remove("PSModulePath");
        return info;
    }

    public async Task<SetupResult> RunAsync(SetupRequest request, Action<LogLine> log, CancellationToken cancel)
    {
        using var process = new Process { StartInfo = StartInfo(setupFolder) };
        try { process.Start(); }
        catch (Win32Exception e) { return SetupResult.Failed(SetupResult.NoResult, $"Windows PowerShell could not be started: {e.Message}"); }

        // Before the request is sent, so nothing the script starts can be outside the job. If this program dies, Windows
        // ends the job: an install never goes on with nobody watching it.
        using var job = new EngineJob(process);
        using var stop = cancel.Register(job.Stop);

        var errors = ReadErrorsAsync(process.StandardError);
        var bytes = request.ToUtf8Json();
        try
        {
            await process.StandardInput.BaseStream.WriteAsync(bytes, CancellationToken.None);
            process.StandardInput.Close();
        }
        catch (IOException) { /* it ended before it read the request: its exit code says so below */ }
        finally { Array.Clear(bytes); }

        SetupResult? result = null;
        var exited = process.WaitForExitAsync(CancellationToken.None);
        while (result is null)
        {
            var read = process.StandardOutput.ReadLineAsync(CancellationToken.None).AsTask();
            await Task.WhenAny(read, exited);
            // A program that goes on running (HWiNFO) can hold the pipe open: then there is no end of the output to wait for.
            if (!read.IsCompleted && await Task.WhenAny(read, Task.Delay(PipeGrace, CancellationToken.None)) != read) break;
            if (await read is not { } line) break;
            var (entry, end) = SetupProtocol.Parse(line);
            if (entry is not null) log(entry);
            result = end;      // always the last line
        }
        await exited;
        if (result is null && cancel.IsCancellationRequested) return SetupResult.Failed(SetupResult.StoppedByUser, "Setup was stopped before it was done.");
        job.Release();      // what the installer started for good (HWiNFO) stays
        await Task.WhenAny(errors, Task.Delay(PipeGrace, CancellationToken.None));
        var said = errors.IsCompletedSuccessfully ? await errors : [];
        foreach (var line in said) log(new LogLine(LogLevel.Warn, line));
        // Not every caller shows the log: the reason goes with the failure.
        return result ?? SetupResult.Failed(SetupResult.NoResult, $"The installer ended without a result (exit code {process.ExitCode}).{string.Concat(said.Take(3).Select(l => "\n" + l.Trim()))}");
    }

    private static async Task<List<string>> ReadErrorsAsync(StreamReader reader)
    {
        // Read to the end, or the script would wait for room to write; the last lines are what helps.
        var lines = new List<string>();
        while (await reader.ReadLineAsync(CancellationToken.None) is { } line)
        {
            if (line.Trim().Length == 0) continue;
            if (lines.Count == 50) lines.RemoveAt(0);
            lines.Add(line.TrimEnd());
        }
        return lines;
    }
}
