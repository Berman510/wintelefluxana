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

/// <summary>A program a benchmark recorded: how many frames it drew, for how long, and its average.</summary>
internal sealed record RecordedProgram(string App, long Frames, double Seconds, double Fps);

/// <summary>The programs a finished benchmark recorded, when there is more than one, and which of them was measured. The
/// session file it comes from is this user's own: nothing in it is trusted. The elevated script takes only a session and a name,
/// checks both again (Test-TrayBenchmarkChoice in Tray.psm1) and looks for the name in the capture itself.</summary>
/// <param name="Benchmark">The name of the benchmark.</param>
/// <param name="Used">The measured program.</param>
internal sealed record BenchmarkChoice(string Session, string Benchmark, string Used, IReadOnlyList<RecordedProgram> Programs)
{
    const int MaxPrograms = 8;

    /// <summary>Null when there is nothing to choose.</summary>
    public static BenchmarkChoice? Read(JsonElement session)
    {
        var id = JsonText.Text(session, "id");
        if (!Regex.IsMatch(id, @"^[0-9]{8}-[0-9]{6}-[a-z0-9]+(-[a-z0-9]+)*\z") || id.Length > 56
            || JsonText.Get(session, "candidates") is not { ValueKind: JsonValueKind.Array } candidates || JsonText.Get(session, "results") is not { ValueKind: JsonValueKind.Object } results)
        {
            return null;
        }

        var programs = new List<RecordedProgram>();
        foreach (var c in candidates.EnumerateArray().Where(c => c.ValueKind == JsonValueKind.Object).Take(MaxPrograms))
        {
            var (app, frames, seconds, fps) = (JsonText.Text(c, "app"), JsonText.Number(c, "frames"), JsonText.Number(c, "seconds"), JsonText.Number(c, "fps"));
            if (IsProgram(app) && frames is >= 0 and < 1e12 && seconds is >= 0 && fps is >= 0 && !programs.Exists(p => Same(p.App, app)))
            {
                programs.Add(new RecordedProgram(app, (long)frames, seconds.Value, fps.Value));
            }
        }

        var used = programs.Find(p => Same(p.App, JsonText.Text(results, "app")));
        return used is null || programs.Count < 2 ? null : new BenchmarkChoice(id, JsonText.Text(session, "name"), used.App, programs);
    }

    /// <summary>The request to measure another of the programs.</summary>
    public string Encode(string app) => Programs.Any(p => p.App == app)
        ? EncodedRequest.Encode(new Dictionary<string, object> { ["session"] = Session, ["app"] = app }, 4096)
        : throw new InvalidRequestException($"'{app}' is not one of the recorded programs.");

    static bool IsProgram(string name) => Regex.IsMatch(name, @"^[^\p{Cc}\p{Cf}""\\/:*?<>|]{1,128}\z") && name.Trim().Length > 0;

    static bool Same(string a, string b) => string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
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

    /// <summary>The programs the newest finished session recorded; null when there is nothing to choose.</summary>
    public BenchmarkChoice? Choice { get; init; }

    /// <summary>A session that is running now, not one a restart cut short.</summary>
    public bool Active => Running is not null && !Interrupted;

    /// <summary>Reads at most the newest <paramref name="maxSessions"/> records, each at most 2 MB; unreadable ones are skipped. A
    /// session that is in more than one of the places counts as the first one has it.</summary>
    public static BenchmarkState Read(IEnumerable<string> roots, DateTimeOffset? bootTime, int maxSessions = 20)
    {
        RunningBenchmark? running = null;
        string? last = null;
        BenchmarkChoice? choice = null;
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var folders = roots.SelectMany(Folders).OrderByDescending(Path.GetFileName, StringComparer.OrdinalIgnoreCase).Take(maxSessions);
        foreach (var folder in folders)
        {
            if (seen.Contains(Path.GetFileName(folder)))
            {
                continue;       // the sort is stable: the first place has said what this session is
            }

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

                seen.Add(Path.GetFileName(folder));
                if (status == "running")
                {
                    running ??= new RunningBenchmark(id, JsonText.Text(s, "name"), start);
                }
                else if (last is null)
                {
                    (last, choice) = (Summary(s), BenchmarkChoice.Read(s));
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

        return new BenchmarkState(running, running is not null && bootTime > running.Start, last) { Choice = choice };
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

    /// <summary>"completed: Name - 142 fps average (exact, SomeGame), GPU 68 C max".</summary>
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

        var app = results.ValueKind == JsonValueKind.Object ? JsonText.Text(results, "app") : "";
        if (average is { } a)
        {
            parts.Add($"{Whole(a)} fps average{(low is { } l ? $", 1% low {Whole(l)}" : "")} ({kind}{(app.Length > 0 ? $", {app}" : "")})");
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
    /// <summary>The id of the session it is about, or "".</summary>
    public string Session { get; init; } = "";

    /// <summary>The newest outcome since the action started, from the account's store or the profile.</summary>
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
                    newest = new BenchmarkOutcome(JsonText.IsTrue(json.RootElement, "ok"), JsonText.Text(json.RootElement, "message"), at)
                    {
                        Session = JsonText.Text(json.RootElement, "session"),
                    };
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

/// <summary>Where the benchmarks of the tray's account are: the store everything that runs with administrator rights writes to and
/// the account only reads (Get-TrayUserStore), <c>&lt;data root&gt;\users\&lt;SID&gt;</c>, and its profile, for those started
/// without administrator rights or before 2.0.1. The store comes first: what it says about a session counts.</summary>
internal sealed record BenchmarkPlaces(string Profile, string? Store)
{
    public static BenchmarkPlaces Of(string userFolder, string? dataRoot, string sid) =>
        new(userFolder, dataRoot is not null && Regex.IsMatch(sid, @"^S-1-(5-21|12-1)-[0-9]+(-[0-9]+)+\z") ? Path.Combine(dataRoot, "users", sid) : null);

    public IEnumerable<string> Sessions => All("benchmarks");

    public IEnumerable<string> Outcomes => All("tray-benchmark.json");

    IEnumerable<string> All(string name) => new[] { Store, Profile }.OfType<string>().Select(p => Path.Combine(p, name));
}
