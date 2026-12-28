using System.Diagnostics;
using System.Text.Json;

namespace Wtf.Core.Tests;

/// <summary>Runs lines through the real Telegraf (<c>WTF_TELEGRAF</c>, the pinned version in CI) the way
/// the collector's lines go: an <c>execd</c> input with the influx parser, <c>precision = "0s"</c> as in
/// the generated config (New-TelegrafConfig.ps1); the JSON serializer shows what Telegraf holds, not
/// what the formatter meant. (An execd input keeps nanosecond timestamps; the file input would round
/// them to seconds.)</summary>
static class TelegrafParser
{
    public sealed record Metric(string Name, Dictionary<string, string> Tags, double Value, long TimestampNs);

    /// <summary>The Telegraf to use, or null locally without one. In CI (<c>CI=true</c>) a missing
    /// Telegraf fails the test instead of skipping it silently.</summary>
    public static string? Find()
    {
        var path = Environment.GetEnvironmentVariable("WTF_TELEGRAF");
        if (!string.IsNullOrEmpty(path) && File.Exists(path))
        {
            return path;
        }

        if (string.Equals(Environment.GetEnvironmentVariable("CI"), "true", StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("WTF_TELEGRAF is not set to a telegraf.exe; the CI app job must download the pinned Telegraf.");
        }

        return null;
    }

    static int Written(string path)
    {
        try
        {
            if (!File.Exists(path))
            {
                return 0;
            }

            // Telegraf holds the file open: read it shared.
            using var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var r = new StreamReader(s);
            return r.ReadToEnd().Split('\n').Count(l => l.Trim().Length > 0);
        }
        catch (IOException)
        {
            return 0;   // being written
        }
    }

    public static List<Metric> Parse(string telegraf, IEnumerable<string> lines)
    {
        var dir = Directory.CreateTempSubdirectory("wtf-telegraf-parse-");
        try
        {
            var input = Path.Combine(dir.FullName, "in.lp");
            var output = Path.Combine(dir.FullName, "out.json");
            File.WriteAllText(input, string.Join("\n", lines) + "\n", new System.Text.UTF8Encoding(false));
            var conf = Path.Combine(dir.FullName, "telegraf.conf");
            File.WriteAllText(conf, $"""
                [agent]
                  omit_hostname = true
                  precision = "0s"
                  flush_interval = "1s"
                [[inputs.execd]]
                  command = ["cmd.exe", "/c", "type", '{input}']
                  signal = "none"
                  data_format = "influx"
                  restart_delay = "1h"
                [[outputs.file]]
                  files = ['{output}']
                  data_format = "json"
                  json_timestamp_units = "1ns"
                """);
            var expected = File.ReadAllLines(input).Count(l => l.Length > 0);
            var psi = new ProcessStartInfo(telegraf, ["--config", conf])
            {
                RedirectStandardError = true,
                RedirectStandardOutput = true,
                UseShellExecute = false,
            };
            var log = new System.Text.StringBuilder();
            using (var p = Process.Start(psi)!)
            {
                p.ErrorDataReceived += (_, e) => { lock (log) { log.AppendLine(e.Data); } };
                p.OutputDataReceived += (_, e) => { lock (log) { log.AppendLine(e.Data); } };
                p.BeginErrorReadLine();
                p.BeginOutputReadLine();
                var deadline = DateTime.UtcNow.AddSeconds(60);
                while (DateTime.UtcNow < deadline && !p.HasExited && Written(output) < expected)
                {
                    Thread.Sleep(100);
                }

                if (!p.HasExited)
                {
                    p.Kill();
                }

                p.WaitForExit();
            }

            // The only error expected is the execd input noting that its command (type) ended.
            var errors = log.ToString().Split('\n').Where(l => l.Contains(" E! ", StringComparison.Ordinal) && !l.Contains("exited", StringComparison.Ordinal)).ToList();
            if (errors.Count > 0 || Written(output) < expected)
            {
                throw new InvalidOperationException($"Telegraf parsed {Written(output)} of {expected} lines: " + log);
            }

            var metrics = new List<Metric>();
            foreach (var json in File.ReadAllLines(output).Where(l => l.Length > 0))
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                metrics.Add(new Metric(
                    root.GetProperty("name").GetString()!,
                    root.GetProperty("tags").EnumerateObject().ToDictionary(t => t.Name, t => t.Value.GetString()!, StringComparer.Ordinal),
                    root.GetProperty("fields").GetProperty(LineProtocol.Field).GetDouble(),
                    root.GetProperty("timestamp").GetInt64()));
            }

            return metrics;
        }
        finally
        {
            dir.Delete(recursive: true);
        }
    }
}
