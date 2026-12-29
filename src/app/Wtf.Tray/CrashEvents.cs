using System.Diagnostics.Eventing.Reader;
using System.Text.RegularExpressions;

namespace Wtf.Tray;

/// <summary>An event as Windows' log has it: what the names below are made from.</summary>
internal sealed record LoggedEvent(string Provider, int Id, int Level, DateTime Time, string FirstValue);

/// <summary>A crash of the last day, for the export menu: GPU driver faults and timeouts, WHEA hardware errors, unexpected
/// restarts, application crashes and hangs. The sources of the dashboard's red markers, read from Windows' own logs, so the
/// tray needs no credentials.</summary>
internal sealed record CrashEvent(DateTime Time, string What, string Detail)
{
    public const int Hours = 24, Max = 15;

    /// <summary>10 minutes before to 2 after, or now: every sample, around what led to it.</summary>
    public (DateTime Start, DateTime End) Window(DateTime now) => (Time.AddMinutes(-10), Time.AddMinutes(2) > now ? now : Time.AddMinutes(2));

    public static CrashEvent From(LoggedEvent e)
    {
        var what = e.Provider switch
        {
            "nvlddmkm" or "amdkmdag" or "Display" => e.Id is 4101 or 153 or 14 or 13 ? "GPU driver timeout or reset" : "GPU driver error",
            var p when p.Contains("WHEA", StringComparison.OrdinalIgnoreCase) => e.Level <= 2 ? "Hardware error (WHEA)" : "Corrected hardware error (WHEA)",
            var p when p.Contains("Kernel-Power", StringComparison.OrdinalIgnoreCase) => "Restarted without shutting down",
            "EventLog" => "Unexpected shutdown",
            "Application Hang" => "Application stopped responding",
            _ => "Application crashed",
        };
        // The program's name, when it is only that: never a path from the event.
        var detail = e.Provider.StartsWith("Application", StringComparison.Ordinal) && Regex.IsMatch(e.FirstValue, @"^[A-Za-z0-9 _.()+\-]{1,64}\z") ? e.FirstValue : $"{e.Provider} {e.Id}";
        return new CrashEvent(e.Time, what, detail);
    }

    public static IReadOnlyList<CrashEvent> Newest(IEnumerable<LoggedEvent> events, int max = Max) => [.. events.Select(From).OrderByDescending(e => e.Time).Take(max)];

    const string Recent = "TimeCreated[timediff(@SystemTime) <= 86400000]";

    /// <summary>What is asked of which log.</summary>
    internal static readonly IReadOnlyList<(string Log, string Query)> Queries =
    [
        ("System", $"*[System[Provider[@Name='nvlddmkm' or @Name='amdkmdag' or @Name='Display' or @Name='Microsoft-Windows-WHEA-Logger'] and (Level=1 or Level=2 or Level=3) and {Recent}]]"),
        ("System", $"*[System[((Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=41) or (Provider[@Name='EventLog'] and EventID=6008)) and {Recent}]]"),
        ("Application", $"*[System[Provider[@Name='Application Error' or @Name='Application Hang'] and (EventID=1000 or EventID=1002) and {Recent}]]"),
    ];

    /// <summary>Slow (reads the event logs): not on the UI thread.</summary>
    public static IReadOnlyList<CrashEvent> ReadNewest() => Newest(Queries.SelectMany(q => Read(q.Log, q.Query)));

    static List<LoggedEvent> Read(string log, string query)
    {
        var found = new List<LoggedEvent>();
        try
        {
            using var reader = new EventLogReader(new EventLogQuery(log, PathType.LogName, query) { ReverseDirection = true });
            while (found.Count < 200 && reader.ReadEvent() is { } record)
            {
                using (record)
                {
                    found.Add(new LoggedEvent(record.ProviderName ?? "", record.Id, record.Level ?? 0, record.TimeCreated ?? DateTime.MinValue,
                        record.Properties is { Count: > 0 } p ? $"{p[0].Value}" : ""));
                }
            }
        }
        catch (Exception ex) when (ex is EventLogException or UnauthorizedAccessException)
        {
            // a log that cannot be read has nothing to offer; the others may
        }

        return found;
    }
}
