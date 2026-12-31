using System.Globalization;

namespace Wtf.Tray;

/// <summary>A menu item as it is shown now.</summary>
internal sealed record TrayItem(string Text, bool Enabled = true, bool Visible = true);

/// <summary>A line of the menu that says how something is doing, with its dot (none while not known at all).</summary>
internal sealed record TrayLine(string Text, HealthState? Dot = null);

/// <summary>An action running as administrator, started from the menu.</summary>
/// <param name="Pause">Pausing, not resuming.</param>
internal sealed record CollectionAction(bool Pause);

/// <param name="Starting">Starting, not stopping.</param>
/// <param name="DelaySeconds">Time to switch to the game before the session starts.</param>
internal sealed record BenchmarkAction(bool Starting, DateTimeOffset Started, int DelaySeconds)
{
    /// <summary>Measuring another program of a finished benchmark: neither starting nor stopping one.</summary>
    public bool Choosing { get; init; }

    /// <summary>Stopping one that was cancelled.</summary>
    public bool Aborting { get; init; }
}

/// <summary>Everything the menu, the icon and the tooltip are made from.</summary>
internal sealed record TrayModel
{
    public TraySettings? Settings { get; init; }

    public string? SettingsError { get; init; }

    public TrayHealth? Health { get; init; }

    /// <summary>The status could not be read at all; why.</summary>
    public string? HealthError { get; init; }

    public bool ServiceInstalled { get; init; } = true;

    public SensorGap? Gap { get; init; }

    public PendingSetup? Pending { get; init; }

    /// <summary>A newer release, when there is one to get.</summary>
    public string? NewVersion { get; init; }

    /// <summary>The version an update that runs now is for.</summary>
    public string? Updating { get; init; }

    public BenchmarkState Benchmark { get; init; } = BenchmarkState.None;

    public CollectionAction? CollectionAction { get; init; }

    public BenchmarkAction? BenchmarkAction { get; init; }

    public bool Exporting { get; init; }

    public bool Paused => Health?.Overall == HealthState.Paused;

    public string Version => Settings?.Version ?? "unknown version";
}

/// <summary>What is shown for a <see cref="TrayModel"/>: every text, whether an item can be chosen, the icon and the tooltip.</summary>
internal sealed record TrayView
{
    public required string Title { get; init; }

    public required TrayLine Collector { get; init; }

    public required TrayLine Sensors { get; init; }

    public required TrayLine InfluxDb { get; init; }

    public required TrayItem Gap { get; init; }

    public required TrayItem Finish { get; init; }

    public required TrayItem Dashboard { get; init; }

    public required TrayItem CaseDisplay { get; init; }

    public required TrayItem Pause { get; init; }

    public required TrayItem Benchmark { get; init; }

    public required TrayItem CancelBenchmark { get; init; }

    public required TrayItem ChangeGame { get; init; }

    public required TrayItem Export { get; init; }

    public required TrayItem Update { get; init; }

    public required HealthState Icon { get; init; }

    public required string Tooltip { get; init; }

    /// <summary>Windows shows at most this much of a tooltip.</summary>
    public const int MaxTooltip = 127;

    public static string FinishText(string version) => $"Finish the update to {version}...";

    public static TrayView Of(TrayModel m, DateTimeOffset now) => new()
    {
        Title = $"wintelefluxana {m.Version}",
        Collector = m switch
        {
            { SettingsError: { } why } => new($"Settings unreadable: {why}"),
            { HealthError: { } why } => new($"Status could not be read: {why}"),
            { Health: { } h } => Line("Collector", h.Collector),
            _ => new("Collector: checking..."),
        },
        Sensors = m switch
        {
            { SettingsError: not null } or { HealthError: not null } => new($"{m.Health?.SensorName ?? "HWiNFO"}: unknown"),
            { Health: { } h } => Line(h.SensorName, h.Sensors),
            _ => new(m.Settings?.SensorSource == "lhm" ? "Sensors: checking..." : "HWiNFO: checking..."),
        },
        InfluxDb = m switch
        {
            { SettingsError: not null } or { HealthError: not null } => new("InfluxDB: unknown"),
            { Health: { } h } => Line("InfluxDB", h.InfluxDb),
            _ => new("InfluxDB: checking..."),
        },
        Gap = new($"{m.Gap?.Text}...", Visible: m.Gap is not null),
        Finish = new(m.Pending is null ? "Finish the update..." : FinishText(m.Pending.Version), Enabled: m.Updating is null, Visible: m.Pending is not null),
        Dashboard = m.Settings?.DashboardUrl is not null ? new("Open dashboard")
            : new(m.Settings?.Remote == true ? "Dashboard: open it in your Grafana" : "Open dashboard (no address configured)", Enabled: false),
        CaseDisplay = new("Open case display", Visible: m.Settings?.CaseDisplayUrl is not null),
        Pause = m.CollectionAction is { } running ? new(running.Pause ? "Pausing..." : "Resuming...", Enabled: false)
            : new(m.Paused ? "Resume collection..." : "Pause collection...", Enabled: m.ServiceInstalled),
        Benchmark = BenchmarkItem(m, now),
        CancelBenchmark = new("Cancel benchmark (kept, marked aborted)...", Visible: m.Benchmark.Active && m.BenchmarkAction is not { Starting: false }),
        ChangeGame = new("Change the game of the last benchmark...", Visible: m.Benchmark is { Running: null, Choice: not null } && m.BenchmarkAction is null),
        Export = new(m.Exporting ? "Exporting diagnostics..." : "Export diagnostics"),
        Update = m.Updating is { } updating ? new($"Updating to {updating}...", Enabled: false) : new(m.NewVersion is null ? "Check for updates" : $"Update available: {m.NewVersion}..."),
        Icon = m.SettingsError is null && m.HealthError is null && m.Health is { } health ? health.Overall : HealthState.Unknown,
        Tooltip = Cut(TooltipOf(m), MaxTooltip),
    };

    static TrayItem BenchmarkItem(TrayModel m, DateTimeOffset now)
    {
        switch (m)
        {
            case { BenchmarkAction.Choosing: true }:
                return new("Measuring the other game...", Enabled: false);
            case { BenchmarkAction.Starting: false }:
                return new("Stopping the benchmark...", Enabled: false);
            case { Benchmark: { Running: { } session, Interrupted: true } }:
                return new($"Finish benchmark cut short by a restart: {Shorten(session.Name, 40)}...");
            case { Benchmark.Running: { } session }:
                var elapsed = now - session.Start;
                return new(string.Create(CultureInfo.InvariantCulture, $"Stop benchmark: {Shorten(session.Name, 40)} ({Math.Floor(elapsed.TotalMinutes):0}:{elapsed.Seconds:00})..."));
            case { BenchmarkAction: { } start }:
                var left = start.DelaySeconds - (now - start.Started).TotalSeconds;
                return new(left > 0 ? string.Create(CultureInfo.InvariantCulture, $"Benchmark starts in {Math.Ceiling(left):0} s: switch to the game") : "Starting the benchmark...", Enabled: false);
            default:
                return m.Paused ? new("Start benchmark... (resume collection first)", Enabled: false) : new("Start benchmark...");
        }
    }

    static string TooltipOf(TrayModel m)
    {
        if (m.SettingsError is not null)
        {
            return "wintelefluxana: settings unreadable";
        }

        if (m.HealthError is not null)
        {
            return "wintelefluxana: status could not be read";
        }

        if (m.Health is not { } h)
        {
            return "wintelefluxana: checking";
        }

        if (m.Paused)
        {
            return $"wintelefluxana\n{h.Collector.Detail}";
        }

        static string Short(string name, HealthLine l) => Shorten($"{name}: {Word(l.State)}{(l.State == HealthState.Healthy ? "" : $" - {l.Detail}")}", 36);
        return string.Join('\n', m.Benchmark.Active ? "wintelefluxana: benchmark running" : "wintelefluxana",
            Short("Collector", h.Collector), Short(h.SensorName, h.Sensors), Short("InfluxDB", h.InfluxDb));
    }

    static TrayLine Line(string name, HealthLine line)
    {
        var text = $"{name}: {Word(line.State)} - {line.Detail}";
        return new(text.Length > 110 ? text[..107] + "..." : text, line.State);
    }

    static string Word(HealthState state) => state.ToString().ToLowerInvariant();

    static string Shorten(string text, int max) => text.Length > max ? text[..(max - 1)] + "..." : text;

    static string Cut(string text, int max) => text.Length > max ? text[..max] : text;
}
