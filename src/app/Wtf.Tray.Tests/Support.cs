using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Wtf.Tray.Tests;

/// <summary>A folder of this test, removed afterwards.</summary>
public sealed class TemporaryFolder : IDisposable
{
    public string Path { get; } = Directory.CreateTempSubdirectory("wtf-tray-").FullName;

    public string this[string name] => System.IO.Path.Combine(Path, name);

    public string Write(string name, string text)
    {
        Directory.CreateDirectory(System.IO.Path.GetDirectoryName(this[name])!);
        File.WriteAllText(this[name], text);
        return this[name];
    }

    public void Dispose() => Directory.Delete(Path, recursive: true);
}

internal static class Repository
{
    public static string Root { get; } = Find();

    public static string Read(string path) => File.ReadAllText(Path.Combine(Root, path));

    static string Find()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            if (File.Exists(Path.Combine(d.FullName, "src", "scripts", "Tray.psm1")))
            {
                return d.FullName;
            }
        }

        throw new InvalidOperationException("The tests run from the repository's build output.");
    }

    /// <summary>Runs Windows PowerShell with the repository's Tray.psm1, whose scripts receive what this program sends; returns the JSON it writes.</summary>
    public static JsonElement TrayModule(string script, params string[] values)
    {
        var start = new ProcessStartInfo(LaunchCommand.PowerShell) { RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        // PowerShell 7 started this test run: its modules are not Windows PowerShell's.
        start.Environment.Remove("PSModulePath");
        for (var i = 0; i < values.Length; i++)
        {
            start.Environment[$"WTF_TEST_{i}"] = values[i];
        }

        var text = $"$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'; [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false; "
            + $"Import-Module '{Path.Combine(Root, @"src\scripts\Tray.psm1").Replace("'", "''", StringComparison.Ordinal)}'; ConvertTo-Json -Compress -Depth 5 -InputObject (& {{ {script} }})";
        foreach (var a in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(text)) })
        {
            start.ArgumentList.Add(a);
        }

        start.StandardOutputEncoding = Encoding.UTF8;
        using var p = Process.Start(start)!;
        var errors = p.StandardError.ReadToEndAsync();
        var output = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        return p.ExitCode == 0 ? JsonDocument.Parse(output).RootElement.Clone() : throw new InvalidOperationException(errors.Result);
    }
}

/// <summary>The records Telegraf writes to the status file.</summary>
internal static class Records
{
    public const long T0 = 1796797500;

    public static DateTimeOffset At(long seconds) => DateTimeOffset.FromUnixTimeSeconds(seconds);

    public static StatusRecord New(string name, long time, (string, string)[] tags, params (string, double)[] fields) =>
        new(name, time, tags.ToDictionary(t => t.Item1, t => t.Item2), fields.ToDictionary(f => f.Item1, f => f.Item2), new Dictionary<string, string>());

    /// <summary>One collection interval of a 1.x PC.</summary>
    public static StatusRecord[] Interval(long time, double hw = 100, double written = 50, double errors = 0, double dropped = 0, double fileWritten = 20, double buffer = 0) =>
    [
        New("internal_agent", time, [], ("metrics_gathered", hw + 10), ("metrics_written", written + fileWritten)),
        New("internal_gather", time, [("input", "execd"), ("alias", "hwinfo")], ("metrics_gathered", hw), ("errors", 0)),
        New("internal_write", time, [("output", "influxdb")], ("metrics_written", written), ("errors", errors), ("metrics_dropped", dropped), ("buffer_size", buffer), ("buffer_limit", 1000)),
        New("internal_write", time, [("output", "file")], ("metrics_written", fileWritten), ("errors", 0), ("metrics_dropped", 0), ("buffer_size", 0), ("buffer_limit", 1000)),
    ];

    /// <summary>One interval of a 2.0 PC; without the collector's line when <paramref name="state"/> is null.</summary>
    public static StatusRecord[] Interval2(long time, string? state = "ok", double readings = 420, double written = 420, double errors = 0, string source = "hwinfo")
    {
        StatusRecord[] telegraf =
        [
            New("internal_gather", time, [("input", "execd"), ("alias", "wtf")], ("metrics_gathered", (10 * (time - T0)) + 5), ("errors", 0)),
            New("internal_write", time, [("output", "influxdb")], ("metrics_written", (10 * (time - T0)) + 5), ("errors", 0), ("metrics_dropped", 0), ("buffer_size", 0), ("buffer_limit", 1000)),
        ];
        return state is null ? telegraf : [.. telegraf, New("wtf_collector_health", time, [("source", source)], ("readings", readings), ("written", written), ("errors", errors), ("poll_ms", 3.1))
            with { Texts = new Dictionary<string, string> { ["state"] = state } }];
    }

    public static string Lines(IEnumerable<StatusRecord> records) => string.Concat(records.Select(r =>
        JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["name"] = r.Name, ["timestamp"] = r.Timestamp, ["tags"] = r.Tags,
            ["fields"] = r.Numbers.Select(n => KeyValuePair.Create(n.Key, (object)n.Value)).Concat(r.Texts.Select(t => KeyValuePair.Create(t.Key, (object)t.Value))).ToDictionary(),
        }) + "\n"));
}
