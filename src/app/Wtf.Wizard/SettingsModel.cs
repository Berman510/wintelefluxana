using System.Globalization;

namespace Wtf.Wizard;

internal enum SettingsTab { General, Sensors, Dashboard, Database, Grafana, About }

/// <summary>
/// The settings window without its window. It holds two <see cref="SetupModel"/>s of the same install: one as it is
/// recorded and one with what the person changed. What differs is what is sent, so a setting nobody touched keeps the
/// value the installer has for it. The questions, checks and the request itself are the wizard's.
/// </summary>
internal sealed class SettingsModel
{
    /// <summary>What to do with a dashboard that was edited in Grafana: the installer's own choices, its default first.</summary>
    public static readonly string[] DashboardUpdates = ["Copy", "Replace", "Keep"];

    /// <summary>What every request says, changed or not: how this install is treated and what a HWiNFO that is not ready needs.</summary>
    private static readonly HashSet<string> Always = new(StringComparer.Ordinal)
        { "Upgrade", "KeepLegacy", "HWiNFOPath", "InstallHWiNFO", "ConfigureHWiNFO", "AllowUntrustedApp", "AllowUntrustedCollector", "ReadUsername" };

    public SettingsModel(SetupState state)
    {
        if (state.Installed is null) throw new ArgumentException("There is no install to change.", nameof(state));
        Saved = Recorded(state);
        Edited = Recorded(state);
        if (state is { Catalog: { } catalog, Choices: { } off } && Saved.RecordedSource.Length > 0) Choices = new(catalog, off);
    }

    private static SetupModel Recorded(SetupState state)
    {
        var m = new SetupModel(state, SetupAction.Change) { MigrateLegacy = false };      // an older install next to this one stays as it is
        m.Source = m.RecordedSource;      // also the 1.x plugin: 2.0's collector only when it is chosen
        m.InfluxMajor = state.Setting("influxVersion") switch { "1" => 1, "2" => 2, "3" => 3, _ => 0 };
        m.Username = state.Setting("username") ?? "";
        if (m.RecordedSource == SetupModel.Lhm) m.InstallPawnIO = false;      // not installed, and that is how it is now
        m.RetentionDays = Days(m.RetentionDays).ToString(CultureInfo.InvariantCulture);
        m.SendDashboard = state.GrafanaTokenSaved;      // what an upgrade does by itself
        if (!m.Tray) m.TrayStartup = true;      // a tray that is added starts with Windows, unless that is unticked
        return m;
    }

    public SetupModel Saved { get; }

    /// <summary>The answers the window shows and changes.</summary>
    public SetupModel Edited { get; }

    /// <summary>The sensors and panels of this PC with what is ticked; null when there is nothing to choose from (<see cref="WhyNoChoices"/>).</summary>
    public ChoiceModel? Choices { get; }

    public SetupState State => Edited.State;
    public bool IsLocal => Edited.IsLocal;

    public string DashboardUpdate { get; set; } = DashboardUpdates[0];

    /// <summary>There is a dashboard that applying would send to a Grafana.</summary>
    public bool UpdatesDashboard => IsLocal || Edited.SendDashboard;

    // ---- what changed
    /// <summary>Another server than the recorded one. What was saved for that one is never sent to it.</summary>
    public bool ServerChanged => Edited.ChangesRemote && (Edited.InfluxUrl.Trim() != Saved.InfluxUrl.Trim() || Edited.InfluxMajor != Saved.InfluxMajor);

    /// <summary>What the dashboard is sent with differs from what worked before: worth asking Grafana first.</summary>
    public bool GrafanaChanged
    {
        get
        {
            if (!Edited.ChangesRemote || !Edited.SendDashboard) return false;
            var r = Edited.Build(planOnly: false);
            return !Saved.SendDashboard || r.Secrets.Keys.Any(k => k.StartsWith("Grafana", StringComparison.Ordinal)) || Differs(r, "GrafanaUrl") || Differs(r, "GrafanaDatasource");
        }
    }

    /// <summary>Applying would change something. Nothing typed: nothing to apply.</summary>
    public bool HasChanges
    {
        get
        {
            var r = Request();
            return r.Secrets.Keys.Any(k => k is not ("ReadPassword" or "ReadToken")) || r.Parameters.Keys.Any(k => !Always.Contains(k));
        }
    }

    private bool Differs(SetupRequest edited, string name) =>
        edited.Parameters.TryGetValue(name, out var now) && !(Saved.Build(planOnly: false).Parameters.TryGetValue(name, out var before) && now.Equals(before));

    // ---- the request
    /// <summary>
    /// What applying sends: the wizard's own request, less every parameter that says what is recorded already. A password or
    /// token is in it only when one was typed, together with the address it was typed for.
    /// </summary>
    /// <param name="trustPackages">The person agreed to install the development builds (<see cref="SetupModel.NeedsTrust"/>).</param>
    public SetupRequest Request(bool trustPackages = false)
    {
        Edited.TrustPackages = trustPackages;
        var r = Edited.Build(planOnly: false);
        Edited.TrustPackages = false;
        // An empty password is said outright only to a server the saved one is not for: here it means "as it is".
        if (!ServerChanged && r.Secrets.TryGetValue("Password", out var p) && p.Length == 0) r.Secrets.Remove("Password");

        var keep = new HashSet<string>(Always, StringComparer.Ordinal);
        if (r.Secrets.ContainsKey("Password") || r.Secrets.ContainsKey("Token")) keep.UnionWith(["InfluxUrl", "InfluxVersion"]);
        if (!IsLocal && (r.Secrets.ContainsKey("GrafanaToken") || r.Secrets.ContainsKey("GrafanaPassword"))) keep.UnionWith(["GrafanaUrl", "GrafanaCredential"]);
        var before = Saved.Build(planOnly: false).Parameters;
        foreach (var (name, value) in r.Parameters.ToArray())
            if (!keep.Contains(name) && before.TryGetValue(name, out var was) && was.Equals(value)) r.Parameters.Remove(name);
        if (UpdatesDashboard && DashboardUpdate != DashboardUpdates[0]) r.Parameters["DashboardUpdate"] = DashboardUpdate;
        // Each replaces the recorded one as a whole, so what is off and not on this PC is in it too.
        foreach (var (name, off) in Choices?.Changes ?? []) r.Parameters[name] = off;
        // Left alone, the installer goes by its record. Where that is not what the window shows (the entry was deleted), what it shows
        // counts, once something else is applied. Not when it is off in Task Manager: the installer respects that by itself.
        var recorded = !State.SettingKnown("trayStartup") || State.SettingOn("trayStartup");
        if (Edited.Tray && State.TrayStartup is "on" or "off" && Edited.TrayStartup != recorded && (r.Secrets.Count > 0 || r.Parameters.Keys.Any(k => !Always.Contains(k))))
            r.Parameters["TrayStartup"] = Edited.TrayStartup;
        return r;
    }

    /// <summary>The PCs the database knows, looked up with the account of this install or the one typed.</summary>
    /// <param name="name">A name to look up, or null.</param>
    public SetupRequest PcRequest(string? name = null) => SetupModel.ForPcs(Request(), name);

    /// <summary>The PCs to choose from: the installer's question, or what the person looked for.</summary>
    public PcQuestion? PcQuestion => Edited.Pcs?.Question ?? Edited.Pcs?.Choose;

    // ---- what is wrong
    /// <summary>The first thing that keeps the changes from being applied, and the tab it is on. Null without changes.</summary>
    public (SettingsTab Tab, AnswerProblem Problem)? Problem
    {
        get
        {
            if (!HasChanges) return null;
            if (HwinfoProblem is { } h) return (SettingsTab.Sensors, h);
            if (Choices?.CollectsNothing == true) return (SettingsTab.Sensors, new("No sensor is ticked, so nothing would be collected. Tick at least one.", nameof(Choices)));
            if (Edited.Check(WizardPage.Pc) is { } pc) return (SettingsTab.Database, pc);
            if (Edited.ChangesRemote)
            {
                if (New(WizardPage.Influx) is { } i) return (SettingsTab.Database, i);
                if (New(WizardPage.Account) is { } a) return (SettingsTab.Database, a);
                if (New(WizardPage.Grafana) is { } g) return (SettingsTab.Grafana, g);
            }
            else if (New(WizardPage.Local) is { } l) return (l.Field == nameof(SetupModel.RetentionDays) ? SettingsTab.Database : SettingsTab.Grafana, l);
            return null;
        }
    }

    /// <summary>What the recorded settings lack as well is not the fault of what was changed.</summary>
    private AnswerProblem? New(WizardPage page) => Edited.Check(page) is { } p && p != Saved.Check(page) ? p : null;

    /// <summary>The installer stops before it changes anything when HWiNFO is the source and does not publish its readings.</summary>
    private AnswerProblem? HwinfoProblem
    {
        get
        {
            var m = Edited;
            if (!m.NeedsHwinfo || State.Hwinfo.Healthy) return null;
            if (m.Check(WizardPage.Hwinfo) is { } p) return p;
            return m.HwinfoChoice switch
            {
                HwinfoChoice.Install or HwinfoChoice.Configure => null,
                HwinfoChoice.Portable => new("Press Look again: setup has not seen this HWiNFO yet.", nameof(SetupModel.HwinfoPath)),
                _ => new("HWiNFO does not publish readings, and nothing can be applied without them. Start it, then press Look again.", nameof(SetupModel.HwinfoChoice)),
            };
        }
    }

    // ---- what does not apply
    /// <summary>Why a setting cannot be changed on this install now; null when it can. By the <see cref="SetupModel"/> property.</summary>
    public string? WhyNot(string setting) => setting switch
    {
        nameof(SetupModel.Source) when !Edited.AsksSource => "Another source needs the 2.0 collector, which these setup files do not have.",
        nameof(SetupModel.WireView) when Edited.EffectiveSource.Length > 0 => "Nothing to choose: the 2.0 collector adds these panels when it finds the device.",
        nameof(SetupModel.InstallPawnIO) when Edited.EffectiveSource != SetupModel.Lhm => "Only LibreHardwareMonitor uses it.",
        nameof(SetupModel.InstallPawnIO) when State.PawnIOInstalled => "It is installed.",
        nameof(SetupModel.InstallPawnIO) when !State.Winget => Wording.NoWingetForPawnIO,
        nameof(DashboardUpdate) when !UpdatesDashboard => "No dashboard is sent.",
        nameof(SetupModel.TrayStartup) when !Edited.Tray => "Without the tray icon there is nothing to start.",
        _ => null,
    };

    /// <summary>What "Start with Windows" means on this PC, and why it is off when it was not turned off here.</summary>
    public string StartupNote =>
        State.TrayStartup == "disabled" && Saved.Tray && !Edited.TrayStartup
            ? "It is turned off in Task Manager, under Startup apps. Tick it to turn it on again."
            : $"The tray icon starts when {(Edited.TrayAllUsers ? "anyone signs in to this PC" : "its user signs in")}. Unticked, start it from the Start menu.";

    /// <summary>Why there are no sensors and panels to choose from; empty when there are.</summary>
    public string WhyNoChoices =>
        Choices is not null ? "" :
        Edited.EffectiveSource.Length == 0 ? "Choosing sensors and panels needs the 2.0 collector. This install reads HWiNFO through the 1.x plugin, which collects everything." :
        "The sensors and panels of this PC are not listed yet. They are here after the next upgrade, or after any other change is applied.";

    /// <summary>What applying does with the dashboards that were unticked; empty when there are none.</summary>
    public string UntickedNote
    {
        get
        {
            var gone = Saved.Dashboards.Where(d => !Edited.Makes(d)).ToArray();
            if (gone.Length == 0) return "";
            static string Names(IEnumerable<string> of) => string.Join(", ", of.Select(d => Wording.Dashboard(d).Title));
            if (!UpdatesDashboard) return $"{Names(gone)}: no longer made. What you imported, delete in Grafana yourself.";
            var own = gone.Where(d => d != SetupModel.AllPCs).ToArray();
            string[] notes =
            [
                .. own.Length > 0 ? [$"{Names(own)}: removed from Grafana when you apply. One that you edited there stays, and is no longer updated."] : Array.Empty<string>(),
                .. gone.Contains(SetupModel.AllPCs) ? ["All PCs: no longer updated from this PC. It stays in Grafana, since other PCs may use it."] : Array.Empty<string>(),
            ];
            return string.Join(" ", notes);
        }
    }

    /// <summary>What becomes of the changed dashboard when nothing sends it to Grafana; null when something does.</summary>
    public string? ImportNote => UpdatesDashboard ? null : "No dashboard is sent to your Grafana (Grafana tab). After applying, import the changed dashboards there yourself.";

    // ---- what applying does
    /// <summary>In one line, before it is done.</summary>
    public string ApplyNote
    {
        get
        {
            var newer = State.Installed!.Version != State.Version ? $" It also upgrades version {State.Installed.Version} to {State.Version}, which these setup files are." : "";
            return $"Applying runs the installer with these settings: collecting restarts briefly.{newer}";
        }
    }

    /// <summary>Everyone on the network could look without a password, and could not before.</summary>
    public bool NewlyOpensGrafana => Edited.OpensGrafanaToNetwork && !Saved.OpensGrafanaToNetwork;

    /// <summary>Takes over what the server says its version is. True when that is another one than was chosen.</summary>
    public bool FoundInflux(SetupResult r)
    {
        if (!r.Ok || r.Data.ValueKind != System.Text.Json.JsonValueKind.Object || !r.Data.TryGetProperty("major", out var major) || major.GetInt32() is not (> 0 and <= 3 and var v) || v == Edited.InfluxMajor) return false;
        Edited.InfluxMajor = v;
        return true;
    }

    public const int MostDays = 999_999;

    public static int Days(string text) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out var d) ? Math.Min(d, MostDays) : 0;
}
