namespace Wtf.Wizard;

/// <summary>An option of the checklist: what it says and the answer it sets.</summary>
internal sealed record WizardOption(string Key, string Title, string Description, Func<SetupModel, bool> Get, Action<SetupModel, bool> Set);

/// <summary>The names and explanations the 1.x wizard uses, so a person (and the docs) meet the same words.</summary>
internal static class Wording
{
    public static (string Title, string Description) Action(SetupAction action, SetupState? state = null) => action switch
    {
        SetupAction.Change => ("Change the settings of this install",
            $"options, tray, pausing, case display{(state?.Installed?.IsLocal == true ? ", history and Grafana access" : "")}; everything else stays as it is"),
        SetupAction.Upgrade => ("Upgrade the existing install",
            state?.Installed is { } i ? $"same settings as last time ({i.Mode}, version {i.Version}, installed {i.InstalledAt}); this setup is version {state.Version}{(state.Collector.Usable && state.Setting("sensorSource") is null or "" ? "; asks where the sensor readings come from" : "")}" : "same settings as last time"),
        SetupAction.Repair => ("Repair the existing install", "reinstall with the recorded settings and hardware profile"),
        SetupAction.Manage => ("Work with the wintelefluxana on this PC", "change, upgrade or repair it, or install it anew; Windows asks for administrator rights first"),
        SetupAction.Local => ("Install InfluxDB + Grafana on this PC", "recommended for a first install"),
        SetupAction.Remote => ("Send to an existing InfluxDB server", "if you already run InfluxDB + Grafana elsewhere"),
        _ => ("Only generate the files", "Telegraf config + dashboard; installs nothing (no admin needed)"),
    };

    /// <summary>The checklist for these answers: what does not apply is not offered.</summary>
    public static IEnumerable<WizardOption> Options(SetupModel m)
    {
        if (m.EffectiveSource != SetupModel.Lhm)      // game FPS comes from HWiNFO
            yield return new("PresentMon", "Gaming panels (FPS, frame times)", "needs HWiNFO PresentMon support; kept even if no game is running now", x => x.PresentMon, (x, on) => x.PresentMon = on);
        yield return new("WireView", "GPU power connector panels", "Thermal Grizzly WireView Pro II (added automatically when detected)", x => x.WireView, (x, on) => x.WireView = on);
        yield return new("DiskBuffer", "Keep unsent data on disk", "survives Telegraf restarts during an InfluxDB outage; more disk writes", x => x.DiskBuffer, (x, on) => x.DiskBuffer = on);
        if (!m.Installs) yield break;
        yield return new("Tray", "Tray icon", "collector health, dashboard links, pause/resume and benchmarks in the notification area, for the signed-in user", x => x.Tray, (x, on) => x.SetTray(on));
        yield return new("TrayAllUsers", "Tray icon for every user", "everyone who signs in to this PC gets the tray, with benchmarks and exports (administrator approval each time); unticked: only the signed-in user", x => x.TrayAllUsers, (x, on) => x.SetTrayAllUsers(on));
        yield return new("StayPaused", "Stay paused after a restart", "a pause from the tray lasts until you resume it, also across restarts", x => x.StayPaused, (x, on) => x.StayPaused = on);
        yield return new("FrameCapture", "Exact benchmark FPS (frame capture)",
            $"every frame with Intel PresentMon (MIT, signed): 1% lows, frame times, stutters; {(m.State.FrameCapture ? "preselected: PresentMon is already on this PC, or was chosen before" : "downloads it (about 1 MB)")}", x => x.FrameCapture, (x, on) => x.FrameCapture = on);
        if (m.Action == SetupAction.Remote && m.State.LocalStack)
            yield return new("RemoveLocalStack", "Remove the InfluxDB and Grafana on this PC", "they are no longer used once your server gets the data; what they collected is kept on disk", x => x.RemoveLocalStack, (x, on) => x.RemoveLocalStack = on);
    }

    /// <summary>What each unsigned program is and what it may do, for the question whether to install it.</summary>
    public static IEnumerable<(string Name, string What)> UntrustedParts(Untrusted parts)
    {
        if (parts.HasFlag(Untrusted.App)) yield return ("the app", "the tray icon and this setup window. Setup runs with administrator rights");
        if (parts.HasFlag(Untrusted.Collector)) yield return ("the sensor collector", "a Windows service runs it all the time, with full rights on this PC");
    }

    public static (string Title, string Description) CaseDisplay(string shape) => shape switch
    {
        "Wide" => ("Wide", "one row of large tiles: bar screens such as 1920x480"),
        "Tall" => ("Tall", "one column: the same screens mounted upright"),
        "Small" => ("Small", "two rows: 800x480 / 1024x600 panels, tablets"),
        _ => ("None", "only the full dashboard"),
    };

    /// <summary>The heading and the explanation of how a run ended.</summary>
    public static string ResultTitle(SetupResult r, bool planOnly, SetupAction action) => (r.ExitCode, r.Ok) switch
    {
        (0, true) when planOnly => "This is what setup would do",
        (0, true) when action == SetupAction.Generate => "The files are ready",
        (0, true) => "wintelefluxana is set up",
        (10, _) => "wintelefluxana is set up, but not fully checked",
        (SetupResult.StoppedByUser, _) => "Setup was stopped",
        _ when r.Text("reason") == "setup-window" => "Close the other setup window first",
        (2, _) => "Setup did not get to the install",
        (3, _) => "InfluxDB could not be used",
        (4, _) => "Setup failed and put everything back",
        (5, _) => "Setup failed, and not everything could be put back",
        (6, _) => "The install on this PC is in the way",
        (7, _) => "A newer version is installed",
        _ => "Setup failed",
    };
}
