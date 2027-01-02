namespace Wtf.Wizard;

/// <summary>An option of the checklist: what it says and the answer it sets.</summary>
internal sealed record WizardOption(string Key, string Title, string Description, Func<SetupModel, bool> Get, Action<SetupModel, bool> Set);

/// <summary>The names and explanations the 1.x wizard uses, so a person (and the docs) meet the same words.</summary>
internal static class Wording
{
    public static (string Title, string Description) Action(SetupAction action, SetupState? state = null) => action switch
    {
        SetupAction.Change => ("Change the settings of this install", "opens the settings window: tray, sensors, database, Grafana, case display"),
        SetupAction.Upgrade => ("Upgrade the existing install",
            state?.Installed is { } i ? $"same settings as last time ({i.Mode}, version {i.Version}, installed {i.InstalledAt}); this setup is version {state.Version}{(state.Collector.Usable && state.Setting("sensorSource") is null or "" ? "; asks where the sensor readings come from" : "")}" : "same settings as last time"),
        SetupAction.Repair => ("Repair the existing install", "reinstall with the recorded settings and hardware profile"),
        SetupAction.Manage => ("Work with the wintelefluxana on this PC", "change, upgrade or repair it, or install it anew; Windows asks for administrator rights first"),
        SetupAction.Local => ("Install InfluxDB + Grafana on this PC", "recommended for a first install"),
        SetupAction.Remote => ("Send to an existing InfluxDB server", "if you already run InfluxDB + Grafana elsewhere"),
        _ => ("Only generate the files", "Telegraf config + dashboard; installs nothing (no admin needed)"),
    };

    /// <summary>The checklist for these answers: what does not apply is not offered.</summary>
    public static IEnumerable<WizardOption> Options(SetupModel m) => AllOptions(m).Where(o => o.Key switch
    {
        nameof(SetupModel.PresentMon) or nameof(SetupModel.WireView) or nameof(SetupModel.DiskBuffer) => true,
        nameof(SetupModel.TrayStartup) => false,      // only the settings window has it: a new tray starts with Windows
        nameof(SetupModel.RemoveLocalStack) => (m.Action == SetupAction.Remote || m.ChangesRemote) && m.State.LocalStack,
        _ => m.Installs,
    });

    /// <summary>One of them, by its <see cref="SetupModel"/> property, whether it applies or not.</summary>
    public static WizardOption Option(string key, SetupModel m) => AllOptions(m).First(o => o.Key == key);

    private static IEnumerable<WizardOption> AllOptions(SetupModel m)
    {
        yield return new("PresentMon", "Gaming panels (FPS, frame times)",
            m.EffectiveSource == SetupModel.Lhm ? "the collector gets them with Intel PresentMon (MIT, signed; about 1 MB), as LibreHardwareMonitor has none"
                : "needs HWiNFO PresentMon support; kept even if no game is running now", x => x.PresentMon, (x, on) => x.PresentMon = on);
        yield return new("WireView", "GPU power connector panels", "Thermal Grizzly WireView Pro II (added automatically when detected)", x => x.WireView, (x, on) => x.WireView = on);
        yield return new("DiskBuffer", "Keep unsent data on disk", "survives Telegraf restarts during an InfluxDB outage; more disk writes", x => x.DiskBuffer, (x, on) => x.DiskBuffer = on);
        yield return new("Tray", "Tray icon", "collector health, dashboard links, pause/resume and benchmarks in the notification area, for the signed-in user", x => x.Tray, (x, on) => x.SetTray(on));
        yield return new("TrayAllUsers", "Tray icon for every user", "everyone who signs in to this PC gets the tray, with benchmarks and exports (administrator approval each time); unticked: only the signed-in user", x => x.TrayAllUsers, (x, on) => x.SetTrayAllUsers(on));
        yield return new("TrayStartup", "Start with Windows", "the tray icon starts at sign-in", x => x.Tray && x.TrayStartup, (x, on) => x.TrayStartup = on);
        yield return new("StayPaused", "Stay paused after a restart", "a pause from the tray lasts until you resume it, also across restarts", x => x.StayPaused, (x, on) => x.StayPaused = on);
        yield return new("FrameCapture", "Exact benchmark FPS (frame capture)",
            $"every frame with Intel PresentMon (MIT, signed): 1% lows, frame times, stutters; {(m.State.FrameCapture ? "preselected: PresentMon is already on this PC, or was chosen before" : "downloads it (about 1 MB)")}", x => x.FrameCapture, (x, on) => x.FrameCapture = on);
        yield return new("RemoveLocalStack", "Remove the InfluxDB and Grafana on this PC", "they are no longer used once your server gets the data; what they collected is kept on disk", x => x.RemoveLocalStack, (x, on) => x.RemoveLocalStack = on);
    }

    /// <summary>What each unsigned program is and what it may do, for the question whether to install it.</summary>
    public static IEnumerable<(string Name, string What)> UntrustedParts(Untrusted parts)
    {
        if (parts.HasFlag(Untrusted.App)) yield return ("the app", "the tray icon and this setup window. Setup runs with administrator rights");
        if (parts.HasFlag(Untrusted.Collector)) yield return ("the sensor collector", "a Windows service runs it all the time, with full rights on this PC");
    }

    /// <summary>The same as lines of a list.</summary>
    public static string UntrustedList(Untrusted parts) =>
        string.Join("\n", UntrustedParts(parts).Select(x => $"- {char.ToUpperInvariant(x.Name[0])}{x.Name[1..]}: {x.What}."));

    public const string PawnIOSite = "https://pawnio.eu";
    public const string HwinfoSite = "https://www.hwinfo.com/download/";

    public const string PawnIO = "LibreHardwareMonitor reads the CPU, the motherboard and the memory modules through PawnIO, a separate kernel driver by namazso with its own license. It is not part of wintelefluxana.";
    public const string NoWingetForPawnIO = "WinGet (App Installer) is not available on this PC, so setup cannot install the driver. You can install it yourself and then run rescan-hardware.ps1.";
    public const string SwitchTo2 = "This changes how this PC is read. Version 1.x reads HWiNFO through a plugin; 2.0 has a collector of its own, with a choice of two sources. " +
        "The PC gets a new 2.0 dashboard. The 1.x dashboard and its history stay, but get no new readings.";
    public const string HwinfoMissing = "HWiNFO64 was not found on this PC. The sensor readings come from it.";
    public const string AdminPassword = @"The password is the one you chose. If you never chose one, it is in C:\ProgramData\wintelefluxana\grafana\admin-password.txt (administrators only).";
    public const string DashboardLink = "Copy it from your browser while the dashboard is open. For Grafana in Home Assistant it is the panel address, such as https://<host>/a0d7b954_grafana. Leave it empty for none.";

    public const string ReadLoginTitle = "Does the database know this PC?";
    public const string ReadLogin = "The account you gave can only write, so setup cannot see whether the database has data of this PC from before, or of another PC with the same name. " +
        "An account that can read tells. Without one, this PC's data goes on under the name Windows has for it, and nothing warns you when another PC uses that name too.";
    public const string ReadLoginOnce = "Used once and not kept. Leave it empty to go on without.";
    public const string PcName = "Name for this PC's data";
    public const string PcNameHint = "In dashboards and in the database. Windows' own name of the PC does not change.";
    public const string ContinuePc = "Continue another PC's history...";

    /// <summary>A name somebody typed that a PC in the database has.</summary>
    public static string NameTaken(string name) => $"The database already has data of a PC named {name}. Choose another name, or continue that PC.";

    public static (string Title, string Description) Source(string source) => source switch
    {
        SetupModel.Lhm => ("LibreHardwareMonitor", "works without HWiNFO, but can show fewer sensors"),
        SetupModel.Hwinfo => ("HWiNFO", "recommended: the most sensors. HWiNFO must be installed and running"),
        _ => ("HWiNFO, through the 1.x plugin", "as before 2.0"),
    };

    /// <summary>What setup can do about a HWiNFO that is not ready.</summary>
    public static (string Title, string Description) Hwinfo(HwinfoChoice choice, HwinfoState h) => choice switch
    {
        HwinfoChoice.Install => ("Install it with WinGet", "official package REALiX.HWiNFO; HWiNFO's own installer opens so you can review its license"),
        HwinfoChoice.Portable => ("Use a portable HWiNFO64.exe", "enter the path of HWiNFO64.exe or of its folder"),
        HwinfoChoice.Configure => ("Let setup start HWiNFO", h.Changes.Count > 0 ? "with the settings listed below" : "with the settings it has"),
        _ => (h.Missing ? "I install it myself" : "I start it myself", h.Missing ? "then turn on Shared Memory Support in HWiNFO's settings, leave it running, and press Next" : "with Shared Memory Support on in HWiNFO's settings; then press Next"),
    };

    public static string HwinfoChanges(HwinfoState h) =>
        h.Changes.Count > 0 ? $"Setup changes these HWiNFO settings (a backup is kept): {string.Join("; ", h.Changes)}. Then it starts HWiNFO." : "Setup starts it.";

    public const string NoDashboard = "With none ticked, readings still go to InfluxDB, and you can add dashboards later.";

    public static (string Title, string Description) Dashboard(string which) => which switch
    {
        SetupModel.Canvas => ("Canvas overview", "this PC as a picture"),
        SetupModel.FullDashboard => ("Full dashboard", "every reading and its history"),
        SetupModel.Phone => ("Phone overview", "the most important readings in one column"),
        SetupModel.AllPCs => ("All PCs", "every PC that sends to the same database, side by side"),
        _ => ("Case display", "large tiles for a small screen in or next to the case"),
    };

    public static (string Title, string Description) CaseDisplay(string shape) => shape switch
    {
        "Wide" => ("Wide", "one row of large tiles: bar screens such as 1920x480"),
        "Tall" => ("Tall", "one column: the same screens mounted upright"),
        _ => ("Small", "two rows: 800x480 / 1024x600 panels, tablets"),
    };

    /// <summary>The heading and the explanation of how a run ended.</summary>
    public static string ResultTitle(SetupResult r, bool planOnly, SetupAction action) => (r.ExitCode, r.Ok) switch
    {
        (0, true) when planOnly => "This is what setup would do",
        (0, true) when action == SetupAction.Generate => "The files are ready",
        (0, true) when action == SetupAction.Change => "The settings are applied",
        (10, _) when action == SetupAction.Change => "The settings are applied, but not fully checked",
        (0, true) => "wintelefluxana is set up",
        (10, _) => "wintelefluxana is set up, but not fully checked",
        (SetupResult.StoppedByUser, _) => "Setup was stopped",
        _ when r.Text("reason") == "setup-window" => "Close the other setup window first",
        (2, _) when action == SetupAction.Change => "The settings were not applied",
        (2, _) => "Setup did not get to the install",
        (3, _) => "InfluxDB could not be used",
        (4, _) => "Setup failed and put everything back",
        (5, _) => "Setup failed, and not everything could be put back",
        (6, _) => "The install on this PC is in the way",
        (7, _) => "A newer version is installed",
        _ => "Setup failed",
    };
}
