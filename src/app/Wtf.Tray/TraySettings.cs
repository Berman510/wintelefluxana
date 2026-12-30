using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wtf.Tray;

/// <summary>The public tray.json: written by the installer, readable by users, never a credential. Only known keys are
/// used, and only values that pass their check (Read-TraySettings in Tray.psm1 is the same for the scripts).</summary>
internal sealed record TraySettings
{
    public string? Version { get; init; }

    public string? DashboardUrl { get; init; }

    public string? CaseDisplayUrl { get; init; }

    /// <summary>The data is on another PC's InfluxDB and Grafana.</summary>
    public bool Remote { get; init; }

    public string? StatusFile { get; init; }

    /// <summary>The setup folder whose scripts are started as administrator.</summary>
    public string? SetupFolder { get; init; }

    public string ServiceName { get; init; } = "wintelefluxana-telegraf";

    public int IntervalSeconds { get; init; } = 10;

    /// <summary><c>lhm</c> or <c>hwinfo</c> with the 2.0 collector; "" with the 1.x HWiNFO plugin.</summary>
    public string SensorSource { get; init; } = "";

    /// <summary>Whose tray it is: a SID, or <c>*</c> for every account. Null in a tray.json from before there was a startup entry.</summary>
    public string? StartFor { get; init; }

    /// <summary>Whether benchmarks capture frames. Null in a tray.json from before it said so.</summary>
    public bool? CapturesFrames { get; init; }

    /// <summary>The kinds of readings the last hardware scan found no value for.</summary>
    public IReadOnlyList<string> MissingReadings { get; init; } = [];

    /// <summary>%ProgramData%\wintelefluxana, from the status file's place in it.</summary>
    public string? DataRoot => StatusFile is null ? null : Path.GetDirectoryName(Path.GetDirectoryName(StatusFile));

    public string? PauseFile => StatusFile is null ? null : Path.Combine(Path.GetDirectoryName(StatusFile)!, "collection.json");

    /// <summary>Whether the tray starts by itself for an account. Windows' startup entry is the same for every account of the PC.</summary>
    public bool StartsFor(string sid) => StartFor is null or "*" || string.Equals(StartFor, sid, StringComparison.OrdinalIgnoreCase);

    public static TraySettings Read(string path)
    {
        using var json = JsonDocument.Parse(JsonText.ReadShared(path, 1024 * 1024));
        return From(json.RootElement);
    }

    static TraySettings From(JsonElement j)
    {
        var version = JsonText.Text(j, "version");
        var service = JsonText.Text(j, "serviceName");
        var source = JsonText.Text(j, "sensorSource");
        var missing = JsonText.Get(j, "missingReadings") is { ValueKind: JsonValueKind.Array } a
            ? a.EnumerateArray().Select(JsonText.Text).Where(t => Regex.IsMatch(t, @"^[A-Za-z ]{1,40}\z")).Take(12).ToArray() : [];
        return new TraySettings
        {
            Version = TrayVersion.IsVersion(version) ? version : null,
            DashboardUrl = Link(j, "dashboardUrl"),
            CaseDisplayUrl = Link(j, "caseDisplayUrl"),
            Remote = JsonText.IsTrue(j, "remote"),
            StatusFile = LocalPath(j, "statusFile"),
            SetupFolder = LocalPath(j, "setupDir"),
            ServiceName = Regex.IsMatch(service, @"^[A-Za-z0-9_.-]{1,80}\z") ? service : new TraySettings().ServiceName,
            IntervalSeconds = int.TryParse(JsonText.Text(j, "intervalSeconds"), NumberStyles.None, CultureInfo.InvariantCulture, out var s) && s is >= 1 and <= 3600 ? s : 10,
            StartFor = JsonText.Get(j, "startFor") is { } who ? JsonText.Text(who) : null,
            CapturesFrames = JsonText.Get(j, "frameCapture") is { ValueKind: JsonValueKind.True or JsonValueKind.False } f ? f.GetBoolean() : null,
            SensorSource = source is "lhm" or "hwinfo" ? source : "",
            MissingReadings = missing,
        };
    }

    static string? Link(JsonElement j, string name) => TrayLink.TryParse(JsonText.Text(j, name), out _) ? JsonText.Text(j, name) : null;

    // On a drive of this PC: not a network folder, not a device path.
    static string? LocalPath(JsonElement j, string name) =>
        JsonText.Text(j, name) is { Length: > 3 } p && char.IsAsciiLetter(p[0]) && p[1] == ':' && p[2] is '\\' or '/' ? p : null;
}

/// <summary>The only kind of link the tray opens: absolute http or https, without a user name or password in it.</summary>
internal static class TrayLink
{
    public static bool TryParse(string? url, [NotNullWhen(true)] out Uri? uri)
    {
        if (Uri.TryCreate(url, UriKind.Absolute, out uri) && uri.Scheme is "http" or "https" && uri!.UserInfo.Length == 0 && uri.Host.Length > 0)
        {
            return true;
        }

        uri = null;
        return false;
    }
}
