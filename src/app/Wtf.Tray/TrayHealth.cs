using System.Globalization;
using System.Text.Json;

namespace Wtf.Tray;

/// <summary>Never just "connected". In the order of how bad they are: the icon shows the worst.</summary>
internal enum HealthState
{
    Healthy,
    Paused,

    /// <summary>Not part of this configuration.</summary>
    Unsupported,

    /// <summary>Not known yet, which is not the same as fine.</summary>
    Unknown,
    Degraded,
    Stale,
    Unavailable,
}

internal sealed record HealthLine(HealthState State, string Detail);

/// <summary>A pause made with Set-Collection.ps1 (collection.json next to the status file).</summary>
internal sealed record CollectionPause(DateTimeOffset Since, bool KeepAfterRestart, bool Local)
{
    /// <summary>Null when collection is not paused, also when the record is missing or unreadable.</summary>
    public static CollectionPause? Read(string path)
    {
        try
        {
            if (!File.Exists(path))
            {
                return null;
            }

            using var json = JsonDocument.Parse(JsonText.ReadShared(path, 64 * 1024));
            var o = json.RootElement;
            return JsonText.Text(o, "state") == "paused" && JsonText.Time(o, "pausedAt") is { } since
                ? new CollectionPause(since, JsonText.IsTrue(o, "keepAfterRestart"), JsonText.Text(o, "scope") == "local") : null;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }
}

/// <summary>What the health rules look at.</summary>
internal sealed record HealthInput(IReadOnlyList<StatusRecord> Records, string ServiceState, DateTimeOffset Now)
{
    public int IntervalSeconds { get; init; } = 10;

    public bool StatusFileExists { get; init; } = true;

    public CollectionPause? Pause { get; init; }

    /// <summary>A game's frames are recorded under another program's name (<see cref="FrameState"/>).</summary>
    public string FrameProblem { get; init; } = "";

    /// <summary><c>lhm</c> or <c>hwinfo</c> with the 2.0 collector, "" with the 1.x plugin.</summary>
    public string SensorSource { get; init; } = "";
}

/// <summary>Health of the collector service, the sensors and InfluxDB, each with a short reason. The same rules as
/// Get-TrayHealth (Tray.psm1). Counters are compared only between two samples of one input or output; one that went down
/// (Telegraf restarted) gives "unknown", not "healthy".</summary>
internal sealed record TrayHealth(HealthLine Collector, HealthLine Sensors, HealthLine InfluxDb, string SensorName)
{
    public const string ServiceRunning = "Running", ServiceMissing = "Missing";

    public HealthState Overall => new[] { Collector.State, Sensors.State, InfluxDb.State }.Max();

    public static TrayHealth Evaluate(HealthInput i)
    {
        var sensorName = i.SensorSource == "lhm" ? "Sensors" : "HWiNFO";

        // Paused on purpose and still stopped: not a failure. Once the collector runs again the pause is over, whatever
        // the record says (a restart ends a pause unless it was kept).
        if (i.Pause is { } pause && i.ServiceState != ServiceRunning)
        {
            var since = pause.Since.ToLocalTime().ToString("ddd HH:mm", CultureInfo.CurrentCulture);
            return new TrayHealth(new(HealthState.Paused, $"paused since {since}{(pause.KeepAfterRestart ? ", also after a restart" : "")}"),
                new(HealthState.Paused, "not read while paused"),
                new(HealthState.Paused, pause.Local ? "stopped with the collector" : "not written while paused"), sensorName);
        }

        var collector = CollectorLine(i);
        if (collector.State != HealthState.Healthy)
        {
            var unknown = new HealthLine(HealthState.Unknown, "no current collector status");
            return new TrayHealth(collector, unknown, unknown, sensorName);
        }

        return new TrayHealth(collector, i.SensorSource.Length > 0 ? CollectorSensors(i) : PluginSensors(i), Influx(i.Records), sensorName);
    }

    static HealthLine CollectorLine(HealthInput i)
    {
        if (i.ServiceState != ServiceRunning)
        {
            return new(HealthState.Unavailable, i.ServiceState == ServiceMissing ? "service not installed" : $"service {i.ServiceState.ToLowerInvariant()}");
        }

        if (!i.StatusFileExists || i.Records.Count == 0)
        {
            return new(HealthState.Unknown, i.StatusFileExists ? "running; no status yet" : "running; no status file yet");
        }

        var age = i.Now.ToUnixTimeSeconds() - i.Records.Max(r => r.Timestamp);
        return age > Math.Max(3 * i.IntervalSeconds, 45)
            ? new(HealthState.Stale, $"running, but its last status is {age} s old")
            : new(HealthState.Healthy, "running");
    }

    /// <summary>1.x: the HWiNFO plugin's readings must keep arriving (a count above zero proves nothing).</summary>
    static HealthLine PluginSensors(HealthInput i)
    {
        var s = Series(i.Records, "internal_gather", r => r.Tag("alias").Equals("hwinfo", StringComparison.OrdinalIgnoreCase));
        if (s.Count < 2)
        {
            return s.Count == 0 ? new(HealthState.Unsupported, "not collected by this configuration") : new(HealthState.Unknown, "waiting for a second sample");
        }

        return (Delta(s, "metrics_gathered"), Delta(s, "errors")) switch
        {
            (null or < 0, _) => new(HealthState.Unknown, "collector restarted; waiting for new samples"),
            (0, _) => new(HealthState.Degraded, HwinfoClosed),
            (_, > 0) => new(HealthState.Degraded, "readings arriving, with plugin errors"),
            _ when i.FrameProblem.Length > 0 => new(HealthState.Degraded, i.FrameProblem),
            var (d, _) => new(HealthState.Healthy, string.Create(CultureInfo.InvariantCulture, $"{d:0} readings in the last interval")),
        };
    }

    const string HwinfoClosed = "no new readings: HWiNFO closed, or its shared memory stopped (HWiNFO Free: after 12 h)";

    /// <summary>2.0: what the collector says about its own reading (wtf_collector_health). One gather without readings is not a
    /// failure (HWiNFO holds its table for a moment), two in a row are, so a first one waits for the second. A collector that
    /// stopped reporting while Telegraf goes on is said after a while, not at once: LibreHardwareMonitor takes seconds to open.</summary>
    static HealthLine CollectorSensors(HealthInput i)
    {
        var lhm = i.SensorSource == "lhm";
        var name = lhm ? "LibreHardwareMonitor" : "HWiNFO";
        var health = Series(i.Records, "wtf_collector_health", r => r.Tag("source") == i.SensorSource);
        var last = health.Count > 0 ? health[^1].Timestamp : 0;
        var since = i.Records.Where(r => r.Name == "internal_gather" && r.Timestamp > last).Select(r => r.Timestamp).Distinct().Order().ToList();
        if (since.Count >= 10 || (since.Count >= 3 && since[^1] - since[0] >= 45))
        {
            return new(HealthState.Degraded, $"the collector stopped reporting: no {name} readings (Telegraf's log says why)");
        }

        if (health.Count == 0)
        {
            return new(HealthState.Unknown, "waiting for the collector's first report");
        }

        var good = health.TakeLast(2).Where(r => r.Text("state") is "ok" or "repeated").ToList();
        if (good.Count == 0 && health.Count < 2)
        {
            return new(HealthState.Unknown, "waiting for the collector's second report");
        }

        if (good.Count == 0)
        {
            return new(HealthState.Degraded, health[^1].Text("state") switch
            {
                "failed" => lhm ? "no readings: LibreHardwareMonitor could not read this PC's sensors (Telegraf's log says why)" : HwinfoClosed,
                "empty" => $"no readings: {name} found no sensors",
                "future" or "out_of_order" => $"readings are not stored: {name}'s time and Windows' clock do not agree",
                _ => "the collector reports a state this tray does not know: update wintelefluxana",
            });
        }

        static long Whole(StatusRecord r, string field) => (long)(r.Number(field) ?? 0);
        var written = good.LastOrDefault(r => r.Text("state") == "ok");
        if (written is not null && Whole(written, "written") <= 0)
        {
            return new(HealthState.Degraded, $"no readings stored: {Whole(written, "readings")} were read, none could be written (Telegraf's log says why)");
        }

        return Whole(good[^1], "errors") switch
        {
            > 0 and var n => new(HealthState.Degraded, $"readings arriving, with {n} error{(n == 1 ? "" : "s")} (Telegraf's log says which)"),
            _ when i.FrameProblem.Length > 0 => new(HealthState.Degraded, i.FrameProblem),
            _ when written is not null => new(HealthState.Healthy, $"{Whole(written, "written")} readings in the last interval"),
            _ => new(HealthState.Healthy, $"{Whole(good[^1], "readings")} readings, not updated by {name} since the last interval"),
        };
    }

    /// <summary>Only the InfluxDB output's own counters: the status file being written must not make a down database look healthy.</summary>
    static HealthLine Influx(IReadOnlyList<StatusRecord> records)
    {
        var s = Series(records, "internal_write", r => r.Tag("output").StartsWith("influxdb", StringComparison.OrdinalIgnoreCase));
        if (s.Count < 2)
        {
            return s.Count == 0 ? new(HealthState.Unsupported, "no InfluxDB output in the status") : new(HealthState.Unknown, "waiting for a second sample");
        }

        var (written, dropped) = (Delta(s, "metrics_written"), Delta(s, "metrics_dropped"));
        var errors = new[] { Delta(s, "errors"), Delta(s, "write_errors") }.Max();      // Max skips nulls
        var fill = s[^1].Number("buffer_limit") is > 0 and var limit
            ? string.Create(CultureInfo.InvariantCulture, $"; buffer {Math.Round(100 * (s[^1].Number("buffer_size") ?? 0) / limit):0}% full") : "";
        return written is null or < 0 || dropped < 0 || errors < 0 ? new(HealthState.Unknown, "collector restarted; waiting for new samples")
            : dropped > 0 ? new(HealthState.Degraded, $"data is being dropped (buffer full){fill}")
            : errors > 0 ? new(HealthState.Degraded, $"cannot write; data is kept in the buffer{fill}")
            : written > 0 ? new(HealthState.Healthy, $"writing{fill}")
            : new(HealthState.Unknown, $"no writes in the last interval{fill}");
    }

    /// <summary>Samples of one measurement, oldest first, one per time.</summary>
    static List<StatusRecord> Series(IReadOnlyList<StatusRecord> records, string name, Func<StatusRecord, bool> match) =>
        [.. records.Where(r => r.Name == name && match(r)).GroupBy(r => r.Timestamp).OrderBy(g => g.Key).Select(g => g.Last())];

    static double? Delta(List<StatusRecord> s, string field) => s[^1].Number(field) - s[^2].Number(field);
}

/// <summary>The kinds of readings this PC's last hardware scan found no value for (2.0 collector), and why. A PC can be
/// healthy without them, so this never changes the icon. The same as Get-TraySensorGap (Tray.psm1).</summary>
/// <param name="Text">For the menu.</param>
/// <param name="Detail">The full list and what to do.</param>
internal sealed record SensorGap(string Text, string Detail)
{
    public static SensorGap? Find(TraySettings? settings, bool pawnIoInstalled)
    {
        if (settings is not { SensorSource.Length: > 0, MissingReadings: { Count: > 0 } gap })
        {
            return null;
        }

        const string again = "If that changed since, choose 'Rescan hardware...' in this menu.";
        var needsDriver = gap.Any(g => new[] { "CPU", "motherboard", "fan", "memory" }.Any(p => g.StartsWith(p, StringComparison.OrdinalIgnoreCase)));
        var (why, detail) = settings.SensorSource == "hwinfo"
            ? ("HWiNFO did not list them", $"HWiNFO did not list them at the last hardware scan, or they are turned off in its sensors window. {again}")
            : pawnIoInstalled || !needsDriver
                ? ("the last hardware scan found none", $"LibreHardwareMonitor gave no value for them at the last hardware scan: it may not support them on this hardware. {again}")
                : ("the PawnIO driver is not installed", "LibreHardwareMonitor reads the CPU, the motherboard and the memory modules through the PawnIO driver (https://pawnio.eu), which is not installed on this PC. "
                    + @"To add it, run .\install.ps1 -Upgrade -InstallPawnIO as administrator in the setup folder, or install it yourself and choose 'Rescan hardware...' in this menu.");
        var some = gap.Count > 2 ? $"{gap[0]}, {gap[1]} and {gap.Count - 2} more" : string.Join(" and ", gap);
        return new SensorGap($"Not measured: {some} - {why}", $"This PC's sensors give no values for: {string.Join(", ", gap)}.\n\n{detail}");
    }
}
