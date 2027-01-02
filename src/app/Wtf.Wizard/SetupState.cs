using System.Text.Json;

namespace Wtf.Wizard;

/// <summary>What the script's <c>state</c> operation found on this PC. Missing or unknown members read as "not there".</summary>
internal sealed class SetupState
{
    private readonly JsonElement _settings;

    public SetupState(JsonElement data)
    {
        _settings = Get(data, "settings");
        Version = Text(data, "version") ?? "";
        PcName = Text(data, "pcName") ?? "";
        Elevated = Flag(data, "elevated");
        NeedsAdministrator = Flag(data, "needsAdministrator");
        if (Get(data, "installed") is { ValueKind: JsonValueKind.Object } i)
            Installed = new InstalledVersion(Text(i, "version") ?? "", Text(i, "mode") ?? "", Text(i, "installedAt") ?? "");
        Conflict = Text(Get(data, "conflict"), "message");
        FrameCapture = Flag(data, "frameCapture");
        GameReadings = Get(data, "gameReadings").ValueKind != JsonValueKind.False;
        LocalStack = Flag(data, "localStack");
        GrafanaExists = Flag(data, "grafanaExists");
        GrafanaTokenSaved = Flag(data, "grafanaTokenSaved");
        Legacy = Flag(data, "legacy");
        OutputDir = Text(data, "outputDir") ?? "";
        App = ReadPackage(data, "app");
        Collector = ReadPackage(data, "collector");
        Hwinfo = ReadHwinfo(data);
        PawnIOInstalled = Flag(Get(data, "pawnio"), "installed");
        Winget = Flag(Get(data, "pawnio"), "winget");
        SourceNote = Lines(data, "sourceNote");
        ProgramFolder = Text(Get(data, "folders"), "program") ?? "";
        DataFolder = Text(Get(data, "folders"), "data") ?? "";
        TrayStartup = Text(data, "trayStartup") ?? "";
        Choices = ChoiceLists.Read(Get(data, "choices"));
        Catalog = ChoiceCatalog.Read(Get(data, "catalog"));
    }

    public string Version { get; }

    /// <summary>The name this PC's data is stored under.</summary>
    public string PcName { get; }
    public bool Elevated { get; }

    /// <summary>There is an install here whose record this account may not read.</summary>
    public bool NeedsAdministrator { get; }

    public InstalledVersion? Installed { get; }

    /// <summary>Why this copy must not install on this PC, or null.</summary>
    public string? Conflict { get; }

    public bool FrameCapture { get; }

    /// <summary>Whether the collector gets the games' readings itself when the source is LibreHardwareMonitor: on, unless it was turned off.</summary>
    public bool GameReadings { get; }
    public bool LocalStack { get; }

    /// <summary>A Grafana wintelefluxana set up has been started here before, so its admin password exists already.</summary>
    public bool GrafanaExists { get; }

    /// <summary>This install kept a token for the Grafana recorded in <c>grafanaUrl</c>. Only that it is there: never the token.</summary>
    public bool GrafanaTokenSaved { get; }

    public bool Legacy { get; }
    public string OutputDir { get; }

    /// <summary>The app that came with the setup files: the tray and this program.</summary>
    public PackageState App { get; }

    /// <summary>The 2.0 collector that came with the setup files.</summary>
    public PackageState Collector { get; }

    /// <summary>Why the installer would stop at one of them, or null: the setup files are not whole. No answer changes that.</summary>
    public string? PackageProblem => App.Problem ?? Collector.Problem;

    public HwinfoState Hwinfo { get; private set; }
    public bool PawnIOInstalled { get; }
    public bool Winget { get; }

    /// <summary>What LibreHardwareMonitor on its own can miss, in the installer's words.</summary>
    public IReadOnlyList<string> SourceNote { get; }

    public string ProgramFolder { get; }
    public string DataFolder { get; }

    /// <summary>Whether Windows starts the tray at sign-in: <c>on</c>, <c>off</c>, or <c>disabled</c> by a person in Task Manager. Empty when the script does not say.</summary>
    public string TrayStartup { get; }

    /// <summary>The sensors and panels that are off; null without the 2.0 collector, or before its first dashboard was made here.</summary>
    public ChoiceLists? Choices { get; }

    /// <summary>The sensors and panels of this PC; null in the same cases.</summary>
    public ChoiceCatalog? Catalog { get; }

    /// <summary>Takes over HWiNFO's part of a newer look at this PC, and keeps the rest.</summary>
    public void UpdateHwinfo(JsonElement data) => Hwinfo = ReadHwinfo(data);

    /// <summary>A recorded setting as text; null when none is recorded.</summary>
    public string? Setting(string name) => Get(_settings, name) switch
    {
        { ValueKind: JsonValueKind.String } v => v.GetString(),
        { ValueKind: JsonValueKind.Number } v => v.GetRawText(),
        _ => null,
    };

    public bool SettingOn(string name) => Flag(_settings, name);

    /// <summary>The setting is recorded, on or off.</summary>
    public bool SettingKnown(string name) => Get(_settings, name).ValueKind is JsonValueKind.True or JsonValueKind.False;

    private static HwinfoState ReadHwinfo(JsonElement data)
    {
        var h = Get(data, "hwinfo");
        return new HwinfoState(Text(h, "state") ?? "", Text(h, "message") ?? "", Flag(h, "winget"), Flag(h, "canStart"), Lines(h, "changes"));
    }

    private static PackageState ReadPackage(JsonElement data, string name)
    {
        var p = Get(data, name);
        return new PackageState(Text(p, "package"), Text(p, "trust") ?? "", Text(p, "problem"), Flag(p, "consent"));
    }

    private static JsonElement Get(JsonElement o, string name) =>
        o.ValueKind == JsonValueKind.Object && o.TryGetProperty(name, out var v) ? v : default;

    private static string? Text(JsonElement o, string name) => Get(o, name) is { ValueKind: JsonValueKind.String } v ? v.GetString() : null;

    private static bool Flag(JsonElement o, string name) => Get(o, name).ValueKind == JsonValueKind.True;

    private static string[] Lines(JsonElement o, string name) =>
        Get(o, name) is { ValueKind: JsonValueKind.Array } a ? [.. a.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!)] : [];
}

internal sealed record InstalledVersion(string Version, string Mode, string InstalledAt)
{
    public bool IsLocal => Mode == "local";
}

/// <summary>A program package in the setup folder, as the installer judges it.</summary>
/// <param name="Package">Its folder; null when there is none.</param>
/// <param name="Trust">pinned, signed or untrusted.</param>
/// <param name="Problem">Why the installer would stop at it (damaged files).</param>
/// <param name="NeedsConsent">A development build this PC does not have yet: installed only when the person agrees.</param>
internal sealed record PackageState(string? Package, string Trust, string? Problem, bool NeedsConsent)
{
    public bool Usable => Package is not null && Problem is null;
}

internal sealed record HwinfoState(string State, string Message, bool Winget, bool CanStart, IReadOnlyList<string> Changes)
{
    public bool Healthy => State == "healthy";
    public bool Missing => State == "missing";
    public bool Closed => State == "not-running";
}
