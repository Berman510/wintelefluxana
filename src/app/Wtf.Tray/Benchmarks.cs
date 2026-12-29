using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wtf.Tray;

/// <summary>Something the user typed that cannot be used; the message says what to change.</summary>
internal sealed class InvalidRequestException(string message) : Exception(message);

/// <summary>The one JSON object a script started as administrator gets, as base64: nothing in it to quote. That script decodes
/// and checks it again (ConvertFrom-Tray...Request in Tray.psm1).</summary>
internal static class EncodedRequest
{
    // Not escaped more than JSON needs: the script takes a bounded length, and nothing here ends up in a web page.
    static readonly JsonSerializerOptions Options = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static string Encode(IReadOnlyDictionary<string, object> values, int maxLength)
    {
        var text = Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(values, Options)));
        return text.Length <= maxLength ? text : throw new InvalidRequestException("The name and notes are too long.");
    }
}

/// <summary>A benchmark to start, checked by the rules of Test-TrayBenchmarkRequest (Tray.psm1).</summary>
internal sealed record BenchmarkRequest
{
    const int MaxEncodedLength = 4096;

    BenchmarkRequest(string name, string notes, string game, int durationSeconds, int delaySeconds) =>
        (Name, Notes, Game, DurationSeconds, DelaySeconds) = (name, notes, game, durationSeconds, delaySeconds);

    public string Name { get; }

    public string Notes { get; }

    /// <summary>The game's program name, or "".</summary>
    public string Game { get; private init; }

    /// <summary>0: until it is stopped.</summary>
    public int DurationSeconds { get; }

    public int DelaySeconds { get; }

    /// <exception cref="InvalidRequestException">Says what is wrong.</exception>
    public static BenchmarkRequest Create(string name, string notes, string game, int durationSeconds, int delaySeconds)
    {
        (name, notes, game) = (name.Trim(), notes.Trim(), WithoutExe(game.Trim()));
        var problem = name.Length == 0 ? "Give the benchmark a name."
            : name.Length > 100 ? "The name is longer than 100 characters."
            : notes.Length > 500 ? "The notes are longer than 500 characters."
            : (name + notes).Any(char.IsControl) ? "The name and notes must be one line of text."
            : game.Length > 0 && !IsProcessName(game) ? $"'{game}' is not a process name (the game's .exe name, without a path)."
            : durationSeconds is not 0 and (< 5 or > 7200) ? "The length must be 0 or 5 to 7200 seconds."
            : delaySeconds is < 0 or > 600 ? "The delay must be 0 or 1 to 600 seconds." : null;
        if (problem is not null)
        {
            throw new InvalidRequestException(problem);
        }

        var request = new BenchmarkRequest(name, notes, game, durationSeconds, delaySeconds);
        _ = request.Encode();
        return request;
    }

    public BenchmarkRequest WithGame(string game) => this with { Game = IsProcessName(game) ? game : throw new InvalidRequestException($"'{game}' is not a process name.") };

    public string Encode() => EncodedRequest.Encode(new Dictionary<string, object>
    {
        ["name"] = Name, ["notes"] = Notes, ["game"] = Game, ["durationSeconds"] = DurationSeconds, ["delaySeconds"] = DelaySeconds,
    }, MaxEncodedLength);

    public static string WithoutExe(string name) => name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ? name[..^4] : name;

    static bool IsProcessName(string name) => Regex.IsMatch(name, @"^[A-Za-z0-9 _.()+\-]{1,64}\z");
}

/// <summary>A benchmark session that is running according to its file.</summary>
internal sealed record RunningBenchmark(string Id, string Name, DateTimeOffset Start);

/// <summary>The benchmark sessions saved for this user (the scripts and the tray share them), so a tray restart, a sign-out, a
/// restart or a crash loses nothing. The same as Get-TrayBenchmarkState (Tray.psm1).</summary>
/// <param name="Running">The running session, if any.</param>
/// <param name="Interrupted">Windows restarted since it started: it was cut short.</param>
/// <param name="LastSummary">One line about the newest finished session.</param>
internal sealed record BenchmarkState(RunningBenchmark? Running, bool Interrupted, string? LastSummary)
{
    public static readonly BenchmarkState None = new(null, false, null);

    /// <summary>A session that is running now, not one a restart cut short.</summary>
    public bool Active => Running is not null && !Interrupted;

    /// <summary>Reads at most the newest <paramref name="maxSessions"/> records, each at most 2 MB; unreadable ones are skipped.</summary>
    public static BenchmarkState Read(IEnumerable<string> roots, DateTimeOffset? bootTime, int maxSessions = 20)
    {
        RunningBenchmark? running = null;
        string? last = null;
        var folders = roots.SelectMany(Folders).OrderByDescending(Path.GetFileName, StringComparer.OrdinalIgnoreCase).Take(maxSessions);
        foreach (var folder in folders)
        {
            try
            {
                var file = new FileInfo(Path.Combine(folder, "session.json"));
                if (!file.Exists || file.Attributes.HasFlag(FileAttributes.ReparsePoint))
                {
                    continue;
                }

                using var json = JsonDocument.Parse(JsonText.ReadShared(file.FullName, 2 * 1024 * 1024));
                var s = json.RootElement;
                var (id, status) = (JsonText.Text(s, "id"), JsonText.Text(s, "status"));
                if (id.Length == 0 || status.Length == 0 || JsonText.Time(s, "start") is not { } start)
                {
                    continue;
                }

                if (status == "running")
                {
                    running ??= new RunningBenchmark(id, JsonText.Text(s, "name"), start);
                }
                else
                {
                    last ??= Summary(s);
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
            {
                continue;
            }

            if (running is not null && last is not null)
            {
                break;
            }
        }

        return new BenchmarkState(running, running is not null && bootTime > running.Start, last);
    }

    static string[] Folders(string root)
    {
        try
        {
            return Directory.Exists(root) ? Directory.GetDirectories(root) : [];
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return [];      // the other place may have some
        }
    }

    /// <summary>"completed: Name - 142 fps average (sampled), GPU 68 C max".</summary>
    static string Summary(JsonElement session)
    {
        var results = JsonText.Get(session, "results") ?? default;
        double? Value(string name) => results.ValueKind == JsonValueKind.Object ? JsonText.Number(results, name) : null;
        static string Whole(double v) => Math.Round(v).ToString(CultureInfo.InvariantCulture);
        var parts = new List<string>();
        var (average, low, kind) = (Value("fps_avg"), Value("fps_1pct_low"), "exact");
        if (average is null)
        {
            (average, low, kind) = (Value("sampled_fps_avg"), Value("sampled_fps_1pct_low"), "sampled");
        }

        if (average is { } a)
        {
            parts.Add($"{Whole(a)} fps average{(low is { } l ? $", 1% low {Whole(l)}" : "")} ({kind})");
        }

        if (Value("gpu_temp_max_c") is { } gpu)
        {
            parts.Add($"GPU {Whole(gpu)} C max");
        }

        if (Value("session_duration_s") is { } length)
        {
            parts.Add(length >= 90 ? $"{Whole(length / 60)} min" : $"{Whole(length)} s");
        }

        return $"{JsonText.Text(session, "status")}: {JsonText.Text(session, "name")}{(parts.Count > 0 ? " - " + string.Join(", ", parts) : "")}";
    }
}

/// <summary>What the elevated Invoke-TrayBenchmark.ps1 recorded about the last action.</summary>
internal sealed record BenchmarkOutcome(bool Ok, string Message, DateTimeOffset At)
{
    /// <summary>The newest outcome since the action started, from the profile or the account's store.</summary>
    public static BenchmarkOutcome? Read(IEnumerable<string> files, DateTimeOffset since)
    {
        BenchmarkOutcome? newest = null;
        foreach (var file in files.Where(File.Exists))
        {
            try
            {
                using var json = JsonDocument.Parse(JsonText.ReadShared(file, 64 * 1024));
                if (JsonText.Time(json.RootElement, "at") is { } at && at >= since.AddSeconds(-5) && (newest is null || at > newest.At))
                {
                    newest = new BenchmarkOutcome(JsonText.IsTrue(json.RootElement, "ok"), JsonText.Text(json.RootElement, "message"), at);
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
            {
                // half written or not ours to read: as if it were not there
            }
        }

        return newest;
    }
}

/// <summary>Where the benchmarks of the tray's account are: its profile, and the store an administrator who approved the prompt
/// for a standard account writes to (Get-TrayUserStore): <c>&lt;data root&gt;\users\&lt;SID&gt;</c>.</summary>
internal sealed record BenchmarkPlaces(string Profile, string? Store)
{
    public static BenchmarkPlaces Of(string userFolder, string? dataRoot, string sid) =>
        new(userFolder, dataRoot is not null && Regex.IsMatch(sid, @"^S-1-5-21-[0-9]+(-[0-9]+)+\z") ? Path.Combine(dataRoot, "users", sid) : null);

    public IEnumerable<string> Sessions => All("benchmarks");

    public IEnumerable<string> Outcomes => All("tray-benchmark.json");

    IEnumerable<string> All(string name) => new[] { Profile, Store }.OfType<string>().Select(p => Path.Combine(p, name));
}
