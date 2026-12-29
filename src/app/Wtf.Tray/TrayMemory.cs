using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Wtf.Tray;

/// <summary>What the tray remembers for this user in tray-state.json: the last update check and the last benchmark's settings.
/// The file is shared with the 1.x tray; what this one does not know in it stays. Losing it loses nothing important, so
/// reading and writing never fail.</summary>
internal sealed class TrayMemory(string path)
{
    public string Latest => Text("latest");

    /// <summary>A day has passed since GitHub was last asked, or it is not known when that was.</summary>
    public bool CheckIsDue(DateTimeOffset now) =>
        !DateTimeOffset.TryParse(Text("lastCheckUtc"), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var last) || (now - last).TotalHours >= 24;

    public void SaveCheck(string latest, DateTimeOffset now) =>
        Save(new() { ["lastCheckUtc"] = now.UtcDateTime.ToString("o", CultureInfo.InvariantCulture), ["latest"] = latest });

    public BenchmarkDefaults Benchmark => new(
        Text("benchName") is { Length: > 0 } name ? name : "Benchmark",
        Text("benchGame"),
        Number("benchDuration", 0, 7200),
        Number("benchDelay", 10, 600));

    public void SaveBenchmark(BenchmarkRequest r) =>
        Save(new() { ["benchName"] = r.Name, ["benchGame"] = r.Game, ["benchDuration"] = r.DurationSeconds, ["benchDelay"] = r.DelaySeconds });

    /// <summary>The program named for the last benchmark was not the one that was measured: the next one looks for itself.</summary>
    public void ForgetGame() => Save(new() { ["benchGame"] = "" });

    string Text(string name)
    {
        try
        {
            using var json = JsonDocument.Parse(JsonText.ReadShared(path, 1024 * 1024));
            return JsonText.Text(json.RootElement, name);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return "";
        }
    }

    int Number(string name, int other, int max) =>
        int.TryParse(Text(name), NumberStyles.None, CultureInfo.InvariantCulture, out var n) ? Math.Min(n, max) : other;

    void Save(Dictionary<string, JsonNode> values)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            JsonObject all;
            try
            {
                all = JsonNode.Parse(JsonText.ReadShared(path, 1024 * 1024)) as JsonObject ?? [];
            }
            catch (Exception ex) when (ex is IOException or JsonException)
            {
                all = [];
            }

            foreach (var (name, value) in values)
            {
                all[name] = value;
            }

            var temporary = $"{path}.{Environment.ProcessId}.tmp";
            File.WriteAllText(temporary, all.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
            File.Move(temporary, path, overwrite: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // asked again tomorrow, or typed again
        }
    }
}

/// <summary>What the benchmark dialog starts with.</summary>
/// <param name="Game">The program named last time, or "" when it was left to be detected.</param>
internal sealed record BenchmarkDefaults(string Name, string Game, int DurationSeconds, int DelaySeconds)
{
    /// <summary>Every program's frames are captured, so one that is not running yet is no problem.</summary>
    public bool CapturesFrames { get; init; }
}
