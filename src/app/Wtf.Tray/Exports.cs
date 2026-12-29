using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wtf.Tray;

/// <summary>A time typed in the export dialog. Understands what ConvertFrom-TrayTime (Tray.psm1) does:
/// now; 30 minutes ago, an hour ago, 3 days ago; today, yesterday, monday to sunday (the most recent one, today included),
/// last monday (before today); a time of day alone (the most recent one) or with any of those; a date as Windows writes it in
/// the user's format, or 2026-12-08 21:14.</summary>
internal static partial class TypedTime
{
    static readonly string[] Days = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"];

    const string Day = "(today|yesterday|(?:last )?(?:sunday|monday|tuesday|wednesday|thursday|friday|saturday))";
    const string Clock = @"(noon|midnight|[0-9]{1,2}(?::[0-9]{2})?(?::[0-9]{2})? ?(?:am|pm|a\.m\.|p\.m\.)?)";

    [GeneratedRegex(@"^([0-9]{1,5}|an?|one)\s?([a-z]+) ago\z")]
    private static partial Regex Ago();

    [GeneratedRegex($@"^{Day}(?:,? (?:at )?{Clock})?\z")]
    private static partial Regex DayFirst();

    [GeneratedRegex($@"^(?:at )?{Clock}(?: {Day})?\z")]
    private static partial Regex ClockFirst();

    [GeneratedRegex(@"^([0-9]{1,2})(?::([0-9]{2}))?(?::([0-9]{2}))?(am|pm)?\z")]
    private static partial Regex ClockParts();

    /// <exception cref="InvalidRequestException">Not a time; says what would be.</exception>
    public static DateTime Parse(string text, DateTime now)
    {
        var typed = text.Trim();
        var t = Regex.Replace(typed.ToLowerInvariant(), @"\s+", " ");
        if (t.Length == 0)
        {
            throw new InvalidRequestException("Type a time, for example \"30 minutes ago\" or \"yesterday at 10pm\".");
        }

        if (t.Length > 60)
        {
            throw new InvalidRequestException("That is longer than any time.");
        }

        if (t == "now")
        {
            return now;
        }

        if (t == "half an hour ago")
        {
            return now.AddMinutes(-30);
        }

        if (Ago().Match(t) is { Success: true } ago && UnitSeconds(ago.Groups[2].Value) is { } seconds)
        {
            var n = int.TryParse(ago.Groups[1].Value, NumberStyles.None, CultureInfo.InvariantCulture, out var count) ? count : 1;
            return now.AddSeconds(-(double)n * seconds);
        }

        return DayAndClock(t, now) ?? Date(typed) ?? throw new InvalidRequestException(
            $"'{typed}' is not a time I understand. Try \"30 minutes ago\", \"yesterday at 10pm\", \"last monday 22:30\" or \"2026-12-08 21:14\".");
    }

    static int? UnitSeconds(string unit) => unit switch
    {
        "s" or "sec" or "secs" or "second" or "seconds" => 1,
        "m" or "min" or "mins" or "minute" or "minutes" => 60,
        "h" or "hr" or "hrs" or "hour" or "hours" => 3600,
        "d" or "day" or "days" => 86400,
        "w" or "week" or "weeks" => 604800,
        _ => null,
    };

    static DateTime? DayAndClock(string t, DateTime now)
    {
        string? day = null, clock = null;
        if (DayFirst().Match(t) is { Success: true } d)
        {
            (day, clock) = (d.Groups[1].Value, d.Groups[2].Success ? d.Groups[2].Value : null);
        }
        else if (ClockFirst().Match(t) is { Success: true } c)
        {
            (clock, day) = (c.Groups[1].Value, c.Groups[2].Success ? c.Groups[2].Value : null);
        }
        else
        {
            return null;
        }

        TimeSpan? timeOfDay = null;
        if (clock is not null && (timeOfDay = TimeOfDay(clock, alone: day is null)) is null)
        {
            return null;      // a bare number is no time
        }

        var date = now.Date;
        if (day == "yesterday")
        {
            date = date.AddDays(-1);
        }
        else if (day is not null and not "today")
        {
            var last = day.StartsWith("last ", StringComparison.Ordinal);
            var back = (7 + (int)now.DayOfWeek - Array.IndexOf(Days, last ? day[5..] : day)) % 7;
            date = date.AddDays(-(last && back == 0 ? 7 : back));
        }

        var result = date + (timeOfDay ?? TimeSpan.Zero);
        if (day is null && result > now)
        {
            result = result.AddDays(-1);      // a time of day alone: the most recent one
        }

        return DateTime.SpecifyKind(result, DateTimeKind.Local);
    }

    static TimeSpan? TimeOfDay(string text, bool alone)
    {
        switch (text)
        {
            case "noon": return TimeSpan.FromHours(12);
            case "midnight": return TimeSpan.Zero;
        }

        var m = ClockParts().Match(text.Replace(".", "", StringComparison.Ordinal).Replace(" ", "", StringComparison.Ordinal));
        if (!m.Success)
        {
            return null;
        }

        int Part(int group) => m.Groups[group].Success ? int.Parse(m.Groups[group].Value, CultureInfo.InvariantCulture) : 0;
        var (hour, minute, second, half) = (Part(1), Part(2), Part(3), m.Groups[4].Value);
        if (half.Length == 0 && !m.Groups[2].Success && alone)
        {
            return null;
        }

        if (minute > 59 || second > 59 || (half.Length > 0 ? hour is < 1 or > 12 : hour > 23))
        {
            throw new InvalidRequestException($"'{text}' is not a time of day.");
        }

        hour = half switch { "am" when hour == 12 => 0, "pm" when hour < 12 => hour + 12, _ => hour };
        return new TimeSpan(hour, minute, second);
    }

    static DateTime? Date(string typed)
    {
        if (!typed.Any(char.IsDigit))
        {
            return null;
        }

        foreach (var culture in new[] { CultureInfo.CurrentCulture, CultureInfo.InvariantCulture })
        {
            if (DateTime.TryParse(typed, culture, DateTimeStyles.AssumeLocal | DateTimeStyles.AllowWhiteSpaces, out var date))
            {
                return date.ToLocalTime();
            }
        }

        return null;
    }
}

/// <summary>A diagnostics export to make, checked by the rules of Test-TrayExportRequest (Tray.psm1).</summary>
/// <param name="Id">Names its outcome record.</param>
internal sealed record ExportRequest(DateTime StartUtc, DateTime EndUtc, string Label, bool Full, string Id)
{
    /// <summary>The kinds of export the elevated script knows.</summary>
    public const string Last30Minutes = "last-30-min", Crash = "crash", Custom = "custom";

    const int MaxEncodedLength = 1024;

    /// <exception cref="InvalidRequestException">Says what is wrong.</exception>
    public static ExportRequest Create(DateTime start, DateTime end, string label, bool full, DateTimeOffset now)
    {
        // Whole seconds, as the request carries them.
        static DateTime Seconds(DateTime t) => new(t.ToUniversalTime().Ticks / TimeSpan.TicksPerSecond * TimeSpan.TicksPerSecond, DateTimeKind.Utc);
        var (s, e, n) = (Seconds(start), Seconds(end), now.UtcDateTime);
        var problem = e <= s ? "The end of the window must be after its start."
            : e > n.AddMinutes(1) ? "The end of the window is in the future."
            : (e - s).TotalHours > 24 ? $"That is {Math.Round((e - s).TotalHours, 1).ToString(CultureInfo.CurrentCulture)} hours: export at most 24 hours at a time."
            : s < n.AddDays(-400) ? "That is more than 400 days ago." : null;
        return problem is null ? new ExportRequest(s, e, label, full, Guid.NewGuid().ToString("N")) : throw new InvalidRequestException(problem);
    }

    public string Encode() => EncodedRequest.Encode(new Dictionary<string, object>
    {
        ["start"] = Iso(StartUtc), ["end"] = Iso(EndUtc), ["label"] = Label, ["privacy"] = Full ? "full" : "shareable", ["id"] = Id,
    }, MaxEncodedLength);

    static string Iso(DateTime t) => t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    /// <summary>How HWiNFO readings are exported for a window of this length: the steps of Get-DiagnosticsPlan (Diagnostics.psm1).</summary>
    public static string Resolution(TimeSpan window) => window switch
    {
        { TotalMinutes: <= 15.01 } => "every sample",
        { TotalHours: <= 1.001 } => "HWiNFO readings per 10 seconds",
        { TotalHours: <= 6.001 } => "HWiNFO readings per minute",
        _ => "HWiNFO readings per 5 minutes",
    };

    /// <summary>The line under the two times in the dialog.</summary>
    public static string DescribeWindow(DateTime? start, DateTime? end)
    {
        if (start is not { } a || end is not { } b)
        {
            return "";
        }

        if (b <= a)
        {
            return "The end must be after the start.";
        }

        var d = b - a;
        var length = d.TotalHours >= 1 ? $"{(int)d.TotalHours} h {d.Minutes:00} min" : $"{(int)d.TotalMinutes} min {d.Seconds:00} s";
        return d.TotalHours > 24 ? $"{length}: longer than 24 hours, the most one export holds" : $"{length}, {Resolution(d)}";
    }
}

/// <summary>What the elevated Invoke-TrayExport.ps1 recorded about an export, readable only by the tray's account.</summary>
internal sealed record ExportOutcome(bool Ok, string Message, string Path, string Sha256)
{
    /// <summary>Null when there is none: cancelled, or the export's own window says why.</summary>
    public static ExportOutcome? Read(string dataRoot, string id)
    {
        if (!Regex.IsMatch(id, @"^[0-9a-f]{32}\z"))
        {
            return null;
        }

        try
        {
            using var json = JsonDocument.Parse(JsonText.ReadShared(System.IO.Path.Combine(dataRoot, "diagnostics", "tray", $"{id}.json"), 64 * 1024));
            var o = json.RootElement;
            return new ExportOutcome(JsonText.IsTrue(o, "ok"), JsonText.Text(o, "message"), JsonText.Text(o, "path"), JsonText.Text(o, "sha256"));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }

    /// <summary>Copies the finished export from the protected store to the user's exports folder, as this user: to a new
    /// temporary file, checked against the recorded SHA-256, then renamed to a name not taken yet. Returns the new path;
    /// throws, and keeps nothing, otherwise.</summary>
    public string CopyTo(string destination, string dataRoot, Func<string, long>? freeSpace = null)
    {
        var source = System.IO.Path.GetFullPath(Path);
        if (!string.Equals(System.IO.Path.GetDirectoryName(source), System.IO.Path.GetFullPath(System.IO.Path.Combine(dataRoot, "diagnostics", "exports")), StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException("The export is not in the diagnostics folder.");
        }

        if (!string.Equals(System.IO.Path.GetExtension(source), ".zip", StringComparison.OrdinalIgnoreCase) || !Regex.IsMatch(Sha256, @"^[0-9a-f]{64}\z"))
        {
            throw new InvalidDataException("Not an export.");
        }

        Directory.CreateDirectory(destination);
        var size = new FileInfo(source).Length;
        freeSpace ??= folder => new DriveInfo(System.IO.Path.GetPathRoot(folder)!).AvailableFreeSpace;
        if (freeSpace(System.IO.Path.GetFullPath(destination)) < size + (100L << 20))
        {
            throw new IOException($"Not enough free space for the export ({Math.Round(size / 1048576.0).ToString(CultureInfo.CurrentCulture)} MB) in {destination}.");
        }

        var temporary = System.IO.Path.Combine(destination, $".{Guid.NewGuid():N}.partial");
        try
        {
            using (var input = File.OpenRead(source))
            using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write))
            {
                input.CopyTo(output);
            }

            using (var copy = File.OpenRead(temporary))
            {
                if (Convert.ToHexStringLower(SHA256.HashData(copy)) != Sha256)
                {
                    throw new InvalidDataException("The copy does not match the export (SHA-256).");
                }
            }

            var name = System.IO.Path.GetFileNameWithoutExtension(source);
            var target = System.IO.Path.Combine(destination, $"{name}.zip");
            for (var i = 2; File.Exists(target); i++)
            {
                target = System.IO.Path.Combine(destination, $"{name}-{i}.zip");
            }

            File.Move(temporary, target);
            return target;
        }
        finally
        {
            File.Delete(temporary);
        }
    }
}
