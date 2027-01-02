using System.Globalization;

namespace Wtf.Wizard;

internal enum SetupAction { Change, Upgrade, Repair, Manage, Local, Remote, Generate }

/// <summary>The questions, in the order they are asked. Which ones are asked depends on the answers (<see cref="SetupModel.Pages"/>).</summary>
internal enum WizardPage { Action, Legacy, Influx, Account, Local, Source, Trust, Driver, Hwinfo, Options, Dashboards, Grafana, Pc, Summary }

/// <summary>Programs in the setup folder that are neither a release nor signed.</summary>
[Flags]
internal enum Untrusted { None = 0, App = 1, Collector = 2 }

internal enum HwinfoChoice { Install, Portable, Configure, Myself }

/// <summary>An answer that is missing or wrong: what to say, and the answer it is about.</summary>
internal sealed record AnswerProblem(string Message, string Field);

/// <summary>
/// The wizard without its windows: the answers, their defaults (from the recorded install where there is one), which
/// pages are asked, what is wrong with an answer, and the request that applies them. The same questions, defaults and
/// safeguards as Install-Wizard.ps1.
/// </summary>
internal sealed partial class SetupModel
{
    public const string Hwinfo = "hwinfo";
    public const string Lhm = "lhm";
    public static readonly string[] CaseDisplays = ["Wide", "Tall", "Small"];
    public const string Canvas = "Canvas", FullDashboard = "Full", Phone = "Phone", AllPCs = "AllPCs", Case = "Case", None = "None";

    /// <summary>The dashboards there are, as install.ps1 -Dashboards calls them, in the order they are offered.</summary>
    public static readonly string[] AllDashboards = [Canvas, FullDashboard, Phone, AllPCs, Case];

    private readonly HashSet<string> _dashboards;

    private HwinfoChoice? _hwinfoChoice;
    private string _hwinfoFoundWith = "";
    private Untrusted _agreedTo;

    public SetupModel(SetupState state, SetupAction? start = null)
    {
        State = state;
        var wasLocal = state.Installed?.IsLocal == true;
        var wasRemote = state.Installed is { IsLocal: false };

        Actions = Offered();
        Action = start is { } s && Actions.Contains(s) ? s : Actions[0];
        // Also after "work with the wintelefluxana on this PC", which only got administrator rights.
        if (start is null or SetupAction.Manage && Actions.Contains(SetupAction.Upgrade)) Action = SetupAction.Upgrade;

        InfluxUrl = wasRemote ? state.Setting("influxUrl") ?? "" : "";
        Database = state.Setting("database") ?? "pcmetrics";
        Username = wasRemote ? state.Setting("username") ?? "telegraf" : "telegraf";
        Organization = state.Setting("organization") ?? "";

        RetentionDays = state.Setting("retentionDays") ?? "30";
        GrafanaLan = state.SettingOn("grafanaLan");
        // An install that asks for signing in never becomes open to everyone because this page was left as it is. A new
        // one starts open, except next to the data of an earlier Grafana, which may have asked for signing in.
        GrafanaAnonymous = wasLocal ? state.SettingOn("grafanaAnonymous") : !state.GrafanaExists;

        RecordedSource = state.Setting("sensorSource") ?? "";
        Source = RecordedSource == Lhm ? Lhm : Hwinfo;
        InstallPawnIO = !state.SettingOn("pawnIODeclined") && state.Winget;

        _keepGamingPanels = state.SettingOn("presentMon");
        _gameReadings = state.GameReadings;
        WireView = state.SettingOn("wireView");
        DiskBuffer = state.SettingOn("diskBuffer");
        Tray = state.Installed is null || state.SettingOn("tray");
        TrayAllUsers = state.SettingOn("trayAllUsers");
        TrayStartup = StartsNow(state);
        StayPaused = !state.SettingOn("resumeAfterRestart");
        FrameCapture = state.FrameCapture;
        RemoveLocalStack = wasLocal;
        CaseLayout = CaseDisplays.Contains(state.Setting("caseDisplay")) ? state.Setting("caseDisplay")! : "Wide";
        _dashboards = [.. (state.Setting("dashboards") ?? $"{Canvas},{FullDashboard}").Split(',').Where(AllDashboards.Contains)];

        GrafanaUrl = wasRemote ? state.Setting("grafanaUrl") ?? "" : "";
        SendDashboard = GrafanaUrl.Length > 0;
        GrafanaDatasource = state.Setting("grafanaDatasource") ?? "PC Metrics";
        DashboardLink = state.Setting("dashboardLink") ?? "";
        FirstDashboard = state.Setting("firstDashboard") is { } f && FirstDashboards.Contains(f) ? f : Canvas;
        OutputDir = state.OutputDir;
    }

    /// <summary>
    /// Whether the tray starts with Windows as it is now. The engine looks at Windows, not only at the record; an engine
    /// from before this setting says nothing.
    /// </summary>
    private static bool StartsNow(SetupState state) => state.TrayStartup switch
    {
        "on" => true,
        "off" or "disabled" => false,
        _ => !state.SettingKnown("trayStartup") || state.SettingOn("trayStartup"),
    };

    public SetupState State { get; }
    public IReadOnlyList<SetupAction> Actions { get; }

    // ---- answers
    public SetupAction Action { get; set; }
    public bool MigrateLegacy { get; set; } = true;

    public string InfluxUrl { get; set; }
    /// <summary>1, 2 or 3; 0 while it is not known.</summary>
    public int InfluxMajor { get; set; }
    /// <summary>The server was asked and did not say its version: the person chooses it.</summary>
    public bool AskInfluxVersion { get; set; }
    public string Database { get; set; }
    public string OutputDir { get; set; }

    public string Username { get; set; }
    public string Password { get; set; } = "";
    public string Organization { get; set; }
    public string Token { get; set; } = "";

    public string RetentionDays { get; set; }
    public bool GrafanaLan { get; set; }
    public bool GrafanaAnonymous { get; set; }
    public string AdminPassword { get; set; } = "";
    public string AdminPasswordAgain { get; set; } = "";

    public string RecordedSource { get; }
    public string Source { get; set; }

    /// <summary>
    /// The person agreed to install the development builds. It holds for the programs the page named then: when another
    /// answer adds one, the question is open again.
    /// </summary>
    public bool TrustPackages
    {
        get => NeedsTrust && (UntrustedParts & ~_agreedTo) == 0;
        set => _agreedTo = value ? UntrustedParts : Untrusted.None;
    }
    public bool InstallPawnIO { get; set; }
    public HwinfoChoice HwinfoChoice
    {
        get => _hwinfoChoice is { } c && HwinfoChoices.Contains(c) ? c : HwinfoChoices.FirstOrDefault(HwinfoChoice.Myself);
        set => _hwinfoChoice = value;
    }
    public string HwinfoPath { get; set; } = "";

    /// <summary>The games' readings. One setting of the installer with a meaning, and an answer, for each source: with
    /// LibreHardwareMonitor the collector gets them itself (on by default), with HWiNFO their panels are kept without a game running.</summary>
    public bool PresentMon
    {
        get => EffectiveSource == Lhm ? _gameReadings : _keepGamingPanels;
        set
        {
            if (EffectiveSource == Lhm) _gameReadings = value;
            else _keepGamingPanels = value;
        }
    }
    private bool _keepGamingPanels, _gameReadings;
    public bool WireView { get; set; }
    public bool DiskBuffer { get; set; }
    public bool Tray { get; set; }
    public bool TrayAllUsers { get; set; }
    /// <summary>The tray starts when someone signs in. It means nothing without the tray.</summary>
    public bool TrayStartup { get; set; }
    public bool StayPaused { get; set; }
    public bool FrameCapture { get; set; }
    public bool RemoveLocalStack { get; set; }
    /// <summary>The case display's layout, when there is one.</summary>
    public string CaseLayout { get; set; }

    /// <summary>A dashboard is ticked. One this install cannot have (<see cref="Offers"/>) keeps its tick for when it can.</summary>
    public bool Makes(string dashboard) => _dashboards.Contains(dashboard);

    public void SetMakes(string dashboard, bool on)
    {
        if (on) _dashboards.Add(dashboard);
        else _dashboards.Remove(dashboard);
    }

    /// <summary>The overviews drawn as a picture need the 2.0 collector, and All PCs a Grafana that several PCs share.</summary>
    public bool Offers(string dashboard) => dashboard switch
    {
        Canvas or Phone => EffectiveSource.Length > 0,
        AllPCs => !IsLocal,
        _ => true,
    };

    /// <summary>The dashboards this run ends up with.</summary>
    public IEnumerable<string> Dashboards => AllDashboards.Where(d => Offers(d) && Makes(d));

    public bool SendDashboard { get; set; }
    public string GrafanaUrl { get; set; }
    public bool GrafanaUsesToken { get; set; } = true;
    public string GrafanaToken { get; set; } = "";
    public string GrafanaUser { get; set; } = "";
    public string GrafanaPassword { get; set; } = "";
    public string GrafanaDatasource { get; set; }
    /// <summary>What the check of Grafana said, for the summary.</summary>
    public string GrafanaChecked { get; set; } = "";
    public string DashboardLink { get; set; }

    /// <summary>What can open first.</summary>
    public static readonly string[] FirstDashboards = [Canvas, FullDashboard, Phone];

    /// <summary>What the tray, and the home page of a Grafana on this PC, should open.</summary>
    public string FirstDashboard { get; set; }

    /// <summary>What they do open: as the installer decides it, another dashboard when that one is not made. Null when none of them is.</summary>
    public string? OpensFirst => Dashboards.Where(FirstDashboards.Contains).OrderByDescending(d => d == FirstDashboard).FirstOrDefault();

    // ---- what the answers mean
    public bool Installs => Action != SetupAction.Generate;

    /// <summary>Upgrade and repair use the recorded settings: nothing about them is asked.</summary>
    public bool Settled => Action is SetupAction.Upgrade or SetupAction.Repair;

    /// <summary>InfluxDB and Grafana on this PC, new or being changed.</summary>
    public bool IsLocal => Action == SetupAction.Local || (Action == SetupAction.Change && State.Installed?.IsLocal == true);

    public bool ChangesRemote => Action == SetupAction.Change && State.Installed is { IsLocal: false };

    /// <summary>Everything but writing files changes this PC, and starts elevated (before a password is typed).</summary>
    public bool NeedsElevation => Installs && !State.Elevated;

    /// <summary>The source is asked for when there is a 2.0 collector to read it: given now, or installed.</summary>
    public bool AsksSource => Action switch
    {
        SetupAction.Generate or SetupAction.Repair or SetupAction.Manage => false,
        SetupAction.Upgrade => State.Collector.Usable && RecordedSource.Length == 0,
        _ => State.Collector.Usable || RecordedSource.Length > 0,
    };

    /// <summary>The source this run ends up with: "" is the 1.x plugin, which reads HWiNFO.</summary>
    public string EffectiveSource => AsksSource ? Source : Installs ? RecordedSource : "";

    private bool UsesPackage => EffectiveSource.Length > 0 && State.Collector.Usable;

    /// <summary>This run moves an install of 1.x, whose plugin reads HWiNFO, to the 2.0 collector.</summary>
    public bool SwitchesTo2 => State.Installed is not null && RecordedSource.Length == 0 && AsksSource && Source.Length > 0;

    /// <summary>
    /// The programs this run would install that are neither a release nor signed. The app is installed with every
    /// install, the collector when a sensor source is used.
    /// </summary>
    public Untrusted UntrustedParts =>
        (Installs && State.App.NeedsConsent ? Untrusted.App : 0) | (UsesPackage && State.Collector.NeedsConsent ? Untrusted.Collector : 0);

    /// <summary>They are installed only when the person says so.</summary>
    public bool NeedsTrust => UntrustedParts != Untrusted.None;

    /// <summary>Not installed yet. An upgrade or repair does not ask again after a recorded no.</summary>
    public bool OffersPawnIO => EffectiveSource == Lhm && !State.PawnIOInstalled && !(Settled && State.SettingOn("pawnIODeclined"));

    /// <summary>A repair uses the installed hardware profile, so it needs no HWiNFO.</summary>
    public bool NeedsHwinfo => Action != SetupAction.Repair && EffectiveSource != Lhm;

    /// <summary>
    /// The path of a portable HWiNFO that counts: what was typed, while that is the choice, and then the one a copy was
    /// found with. Not one that led nowhere before another choice was made: the installer would stop at it.
    /// </summary>
    private string UsedHwinfoPath => !State.Hwinfo.Missing ? _hwinfoFoundWith : HwinfoChoice == HwinfoChoice.Portable ? HwinfoPath.Trim() : "";

    /// <summary>Takes over what a new look (<see cref="StateRequest"/>) found out about HWiNFO.</summary>
    public void UpdateHwinfo(System.Text.Json.JsonElement data)
    {
        var path = UsedHwinfoPath;
        State.UpdateHwinfo(data);
        _hwinfoFoundWith = State.Hwinfo.Missing ? "" : path;
    }

    /// <summary>
    /// Whether "only show what would be done" can be answered. Generating files writes them either way, and the installer
    /// plans from the readings of a HWiNFO that runs.
    /// </summary>
    public bool CanPreview => Installs && (!NeedsHwinfo || State.Hwinfo.Healthy);

    /// <summary>The install here already holds the password or token for this server: not for another one, which must not get it unasked.</summary>
    public bool HasSavedCredential =>
        (HasCredentialForServer && !SavedIsForAnotherAccount) || (State.Legacy && MigrateLegacy);

    private bool HasCredentialForServer =>
        State.Installed is { IsLocal: false } && State.Setting("influxVersion") == InfluxMajor.ToString(CultureInfo.InvariantCulture) && SameServer(State.Setting("influxUrl"), InfluxUrl);

    /// <summary>
    /// As the installer decides it (Get-InfluxCredentialProblem in Influx.psm1): a saved password is for one user, and a
    /// saved 2.x token for one organization. One that is not given, or was not recorded, is not compared.
    /// </summary>
    private bool SavedIsForAnotherAccount => HasCredentialForServer && InfluxMajor switch
    {
        1 => Differs(State.Setting("username"), Username),
        2 => Differs(State.Setting("organization"), Organization),
        _ => false,
    };

    private static bool Differs(string? saved, string given) =>
        !string.IsNullOrWhiteSpace(saved) && !string.IsNullOrWhiteSpace(given) && !string.Equals(saved.Trim(), given.Trim(), StringComparison.Ordinal);

    /// <summary>The same for the Grafana token: only for the address it was given for.</summary>
    public bool HasSavedGrafanaToken => State.GrafanaTokenSaved && SameServer(State.Setting("grafanaUrl"), GrafanaUrl);

    /// <summary>As the installer decides it (Test-SameServer in Wtf.Common.psm1): the same scheme, host, port and path.</summary>
    private static bool SameServer(string? a, string b) =>
        Uri.TryCreate(a, UriKind.Absolute, out var x) && Uri.TryCreate(b.Trim(), UriKind.Absolute, out var y) &&
        x.GetLeftPart(UriPartial.Authority) == y.GetLeftPart(UriPartial.Authority) && x.AbsolutePath.TrimEnd('/') == y.AbsolutePath.TrimEnd('/');

    /// <summary>The first sign-in to a Grafana setup installs: its password is chosen here.</summary>
    public bool NeedsAdminPassword => IsLocal && !GrafanaAnonymous && !State.GrafanaExists;

    /// <summary>Open to everyone on the network without signing in: only after the person confirms it.</summary>
    public bool OpensGrafanaToNetwork => IsLocal && GrafanaLan && GrafanaAnonymous;

    public IReadOnlyList<WizardPage> Pages()
    {
        var pages = new List<WizardPage> { WizardPage.Action };
        if (Action == SetupAction.Change) return pages;      // the settings window goes on from there
        void Add(WizardPage p, bool when) { if (when) pages.Add(p); }
        Add(WizardPage.Legacy, Installs && State.Legacy);
        Add(WizardPage.Influx, Action is SetupAction.Remote or SetupAction.Generate);
        Add(WizardPage.Account, Action == SetupAction.Remote);
        Add(WizardPage.Local, IsLocal);
        Add(WizardPage.Source, AsksSource);
        Add(WizardPage.Trust, NeedsTrust);
        Add(WizardPage.Driver, OffersPawnIO);
        Add(WizardPage.Hwinfo, NeedsHwinfo && !State.Hwinfo.Healthy);
        Add(WizardPage.Options, !Settled);
        Add(WizardPage.Dashboards, !Settled);
        Add(WizardPage.Grafana, Action == SetupAction.Remote);
        Add(WizardPage.Pc, AsksPc);
        pages.Add(WizardPage.Summary);
        return pages;
    }

    private SetupAction[] Offered()
    {
        if (State.Conflict is not null || State.PackageProblem is not null) return [SetupAction.Generate];
        if (State.NeedsAdministrator) return [SetupAction.Manage, SetupAction.Generate];
        SetupAction[] fresh = [SetupAction.Local, SetupAction.Remote, SetupAction.Generate];
        return State.Installed is null ? fresh : [SetupAction.Change, SetupAction.Upgrade, SetupAction.Repair, .. fresh];
    }

    /// <summary>What setup can do about the HWiNFO that was found. Empty: only the person can (a setting to turn on, another account to sign in to).</summary>
    public IReadOnlyList<HwinfoChoice> HwinfoChoices => State.Hwinfo switch
    {
        _ when !Installs => [],
        { Missing: true, Winget: true } => [HwinfoChoice.Install, HwinfoChoice.Portable, HwinfoChoice.Myself],
        { Missing: true } => [HwinfoChoice.Portable, HwinfoChoice.Myself],
        { Closed: true, CanStart: true } => [HwinfoChoice.Configure, HwinfoChoice.Myself],
        _ => [],
    };

    /// <summary>The tray for every user is still the tray: one follows the other.</summary>
    public void SetTray(bool on) { Tray = on; if (!on) TrayAllUsers = false; }

    public void SetTrayAllUsers(bool on) { TrayAllUsers = on; if (on) Tray = true; }

    // ---- checking answers
    public AnswerProblem? Check(WizardPage page)
    {
        switch (page)
        {
            case WizardPage.Influx:
                if (AddressProblem(InfluxUrl, "https://influx.example.lan:8086") is { } bad) return new(bad, nameof(InfluxUrl));
                if (AskInfluxVersion && InfluxMajor == 0) return new("Choose which InfluxDB version it is.", nameof(InfluxMajor));
                if (Database.Trim().Length == 0) return new($"Enter the name of the {(InfluxMajor == 2 ? "bucket" : "database")}.", nameof(Database));
                if (Action == SetupAction.Generate && !IsLocalFolder(OutputDir)) return new("Enter the full path of a folder on this PC.", nameof(OutputDir));
                return null;
            case WizardPage.Account:
                if (InfluxMajor == 2 && Organization.Trim().Length == 0) return new("Enter the organization's name.", nameof(Organization));
                if (InfluxMajor == 2 && Token.Length == 0 && SavedIsForAnotherAccount) return new("Enter the API token of this organization: the saved one is for the organization before.", nameof(Token));
                if (InfluxMajor <= 1 && Password.Length == 0 && SavedIsForAnotherAccount) return new("Enter the password of this user: the saved one is for the user before.", nameof(Password));
                if (InfluxMajor >= 2 && Token.Length == 0 && !HasSavedCredential) return new("Enter an API token that may write to it.", nameof(Token));
                return null;
            case WizardPage.Local:
                if (!int.TryParse(RetentionDays, NumberStyles.None, CultureInfo.InvariantCulture, out var days) || days > 999_999) return new("Enter a whole number of days (0 keeps everything).", nameof(RetentionDays));
                if (!NeedsAdminPassword) return null;
                if (AdminPassword.Length < 8) return new("Choose a password of at least 8 characters.", nameof(AdminPassword));
                if (AdminPassword.Contains("\"\"\"") || AdminPassword.Contains("${") || AdminPassword.Contains("$__")) return new("The password cannot contain \"\"\", ${ or $__. Choose another one.", nameof(AdminPassword));
                return AdminPassword == AdminPasswordAgain ? null : new("The two passwords are not the same.", nameof(AdminPasswordAgain));
            case WizardPage.Trust:
                return !NeedsTrust || TrustPackages ? null : new("Setup installs development builds only when you tick the box. Otherwise cancel.", nameof(TrustPackages));
            case WizardPage.Hwinfo:
                return HwinfoChoice == HwinfoChoice.Portable && !IsLocalFolder(HwinfoPath) ? new("Enter the full path of HWiNFO64.exe, or of its folder.", nameof(HwinfoPath)) : null;
            case WizardPage.Grafana:
                if (SendDashboard)
                {
                    if (AddressProblem(GrafanaUrl, "https://grafana.example.lan") is { } g) return new(g, nameof(GrafanaUrl));
                    if (GrafanaUsesToken && GrafanaToken.Length == 0 && !HasSavedGrafanaToken) return new("Enter the token.", nameof(GrafanaToken));
                    if (!GrafanaUsesToken && GrafanaUser.Trim().Length == 0) return new("Enter the user name.", nameof(GrafanaUser));
                    if (!GrafanaUsesToken && GrafanaPassword.Length == 0) return new("Enter the password.", nameof(GrafanaPassword));
                }
                if ((SendDashboard || ChangesRemote) && GrafanaDatasource.Trim().Length == 0) return new("Enter the name of the InfluxDB data source in Grafana.", nameof(GrafanaDatasource));
                return DashboardLink.Trim().Length > 0 && AddressProblem(DashboardLink, "https://grafana.example.lan/d/...") is { } l ? new(l, nameof(DashboardLink)) : null;
            case WizardPage.Pc:
                return CheckPc();
            default:
                return null;
        }
    }

    /// <summary>What is wrong with a server address, without repeating it: people paste passwords into addresses.</summary>
    public static string? AddressProblem(string address, string example)
    {
        if (!Uri.TryCreate(address.Trim(), UriKind.Absolute, out var u) || (u.Scheme != "http" && u.Scheme != "https") || u.Host.Length == 0)
            return $"Enter a full address such as {example}.";
        return u.UserInfo.Length > 0 ? "Do not put a user name or password in the address: setup asks for them separately." : null;
    }

    /// <summary>A password sent to this address would cross the network in the clear.</summary>
    public static bool IsUnencrypted(string address) =>
        Uri.TryCreate(address.Trim(), UriKind.Absolute, out var u) && u.Scheme == "http" && !u.IsLoopback;

    private static bool IsLocalFolder(string path)
    {
        var p = path.Trim();
        return p.Length > 3 && char.IsAsciiLetter(p[0]) && p[1] == ':' && p[2] == '\\' && p.AsSpan(2).IndexOfAny(":*?\"<>|") < 0;
    }

    // ---- requests
    public SetupRequest StateRequest()
    {
        var r = new SetupRequest("state");
        if (UsedHwinfoPath.Length > 0) r.Parameters["HWiNFOPath"] = UsedHwinfoPath;
        return r;
    }

    public SetupRequest InfluxTest() => new("test-influx") { Parameters = { ["InfluxUrl"] = InfluxUrl.Trim() } };

    public SetupRequest GrafanaTest()
    {
        var r = new SetupRequest("test-grafana");
        AddGrafana(r);
        return r;
    }

    /// <summary>The request that applies the answers (<c>install</c>), or only shows what that would do (<c>plan</c>).</summary>
    public SetupRequest Build(bool planOnly) => Build(planOnly ? "plan" : "install");

    private SetupRequest Build(string operation)
    {
        if (Action == SetupAction.Manage) throw new InvalidOperationException("What to do with the install is not chosen yet.");
        var r = new SetupRequest(operation);
        var p = r.Parameters;
        if (Action is SetupAction.Upgrade or SetupAction.Change) p["Upgrade"] = true;
        if (Action == SetupAction.Repair) p["Repair"] = true;
        if (Installs && State.Legacy) p[MigrateLegacy ? "MigrateLegacy" : "KeepLegacy"] = true;

        if (Action is SetupAction.Remote or SetupAction.Generate || ChangesRemote)
        {
            p["InfluxUrl"] = InfluxUrl.Trim();
            p["InfluxVersion"] = InfluxMajor is 1 or 2 or 3 ? InfluxMajor.ToString(CultureInfo.InvariantCulture) : "auto";
            p["Database"] = Database.Trim();
        }
        if (Action == SetupAction.Generate) { p["GenerateOnly"] = true; p["OutputDir"] = OutputDir.Trim(); }
        if (Action == SetupAction.Remote || ChangesRemote)
        {
            if (InfluxMajor >= 2)
            {
                if (InfluxMajor == 2) p["Organization"] = Organization.Trim();
                if (Token.Length > 0) r.Secrets["Token"] = Token;
            }
            else
            {
                p["Username"] = Username.Trim();
                // Empty with nothing saved means a server without passwords: said outright, or the installer would ask.
                if (Password.Length > 0 || !HasSavedCredential) r.Secrets["Password"] = Password;
            }
            if (State.LocalStack) p["KeepLocalStack"] = !RemoveLocalStack;
        }
        if (IsLocal)
        {
            if (Action == SetupAction.Local) p["Local"] = true;
            p["RetentionDays"] = int.Parse(RetentionDays, NumberStyles.None, CultureInfo.InvariantCulture);
            p["GrafanaLan"] = GrafanaLan;
            p["GrafanaAnonymous"] = GrafanaAnonymous;
            if (NeedsAdminPassword) r.Secrets["GrafanaPassword"] = AdminPassword;
        }

        if (AsksSource && Source.Length > 0) p["SensorSource"] = Source;
        // Not where the packages are: the installer finds those of its own folder, and then knows the ones this PC has already.
        if (TrustPackages)
        {
            if (UntrustedParts.HasFlag(Untrusted.App)) p["AllowUntrustedApp"] = true;
            if (UntrustedParts.HasFlag(Untrusted.Collector)) p["AllowUntrustedCollector"] = true;
        }
        if (OffersPawnIO && State.Winget) p["InstallPawnIO"] = InstallPawnIO;      // a no is sent too: the installer records it
        if (NeedsHwinfo)
        {
            if (UsedHwinfoPath.Length > 0) p["HWiNFOPath"] = UsedHwinfoPath;
            if (!State.Hwinfo.Healthy && HwinfoChoice is (HwinfoChoice.Install or HwinfoChoice.Configure))
            {
                if (HwinfoChoice == HwinfoChoice.Install) p["InstallHWiNFO"] = true;
                p["ConfigureHWiNFO"] = true;
            }
        }

        if (!Settled)
        {
            p["PresentMon"] = PresentMon;
            p["WireView"] = WireView;
            p["DiskBuffer"] = DiskBuffer;
            p["Dashboards"] = _dashboards.Count > 0 ? string.Join(',', AllDashboards.Where(Makes)) : None;
            p["CaseDisplay"] = Makes(Case) ? CaseLayout : None;
            p["FirstDashboard"] = FirstDashboard;
            if (Installs)
            {
                p["Tray"] = Tray;
                p["TrayAllUsers"] = TrayAllUsers;
                if (Tray && Action == SetupAction.Change) p["TrayStartup"] = TrayStartup;      // setup does not ask: a new tray starts with Windows
                p["ResumeAfterRestart"] = !StayPaused;
                p["FrameCapture"] = FrameCapture;
            }
        }
        if (ChangesRemote)
        {
            p["GrafanaDatasource"] = GrafanaDatasource.Trim();      // the dashboard file opens on it, also when it is not sent
            if (!SendDashboard && State.GrafanaTokenSaved) p["ForgetGrafanaToken"] = true;      // with it, every upgrade would go on sending
        }
        if (Action == SetupAction.Remote || ChangesRemote)
        {
            if (SendDashboard) AddGrafana(r);
            var link = DashboardLink.Trim();
            if (link.Length > 0 || State.Setting("dashboardLink") is not null) p["DashboardLink"] = link;      // empty removes the recorded one
        }
        AddPc(r);
        return r;
    }

    private void AddGrafana(SetupRequest r)
    {
        r.Parameters["GrafanaUrl"] = GrafanaUrl.Trim();
        r.Parameters["GrafanaDatasource"] = GrafanaDatasource.Trim();
        if (GrafanaUsesToken)
        {
            if (GrafanaToken.Length > 0 || !HasSavedGrafanaToken) r.Secrets["GrafanaToken"] = GrafanaToken;
            else if (r.Operation == "test-grafana") r.Parameters["SavedGrafanaToken"] = true;      // the installer looks for it itself
            return;
        }
        r.Parameters["GrafanaCredential"] = GrafanaUser.Trim();
        r.Secrets["GrafanaPassword"] = GrafanaPassword;
    }

    /// <summary>Forgets every password and token, once they are no longer needed.</summary>
    public void ForgetSecrets() => Password = Token = AdminPassword = AdminPasswordAgain = GrafanaToken = GrafanaPassword = ReadPassword = ReadToken = "";

    // ---- the summary
    /// <summary>What was chosen, in words. Never a secret: only whether one was given.</summary>
    public IReadOnlyList<(string Name, string Value)> Summary()
    {
        var rows = new List<(string, string)> { ("Action", Wording.Action(Action).Title) };
        void Add(string name, string value) => rows.Add((name, value));
        static string YesNo(bool b) => b ? "yes" : "no";

        if (Settled) Add("Settings", $"as recorded ({(State.Installed!.IsLocal ? "InfluxDB and Grafana on this PC" : "your InfluxDB server")})");
        if (Installs && State.Legacy) Add("Older install", MigrateLegacy ? "replaced by this one" : "left running (this PC reports its data twice)");
        if (Action is SetupAction.Remote or SetupAction.Generate)
            Add("InfluxDB", $"{InfluxUrl.Trim()}{(InfluxMajor > 0 ? $" (version {InfluxMajor})" : "")}, {(InfluxMajor == 2 ? "bucket" : "database")} '{Database.Trim()}'");
        if (Action == SetupAction.Generate) Add("Folder", OutputDir.Trim());
        if (Action == SetupAction.Remote)
        {
            if (InfluxMajor >= 2) Add("Token", Token.Length > 0 ? "given" : "the saved one");
            else Add("User", (Username.Trim().Length > 0 ? Username.Trim() : "none") + (Password.Length > 0 ? " (password given)" : HasSavedCredential ? " (the saved password)" : " (no password)"));
            if (State.LocalStack) Add("InfluxDB and Grafana here", RemoveLocalStack ? "removed; their data is kept" : "kept running");
        }
        if (IsLocal)
        {
            Add("Keep data", int.TryParse(RetentionDays, out var d) && d > 0 ? $"{d} days" : "forever");
            Add("Grafana on the network", YesNo(GrafanaLan));
            Add("Grafana sign-in", GrafanaAnonymous ? "not needed (everyone can look, nobody can change anything)" : "required (user name: admin)");
        }
        if (EffectiveSource.Length > 0) Add("Sensors from", (EffectiveSource == Lhm ? "LibreHardwareMonitor (can show fewer sensors than HWiNFO)" : "HWiNFO") + (SwitchesTo2 ? ", through the 2.0 collector instead of the 1.x plugin" : ""));
        else if (Installs && State.Installed is not null) Add("Sensors from", "HWiNFO, through the 1.x plugin, as before");
        if (UntrustedParts != Untrusted.None) Add("Not signed", string.Join(" and ", Wording.UntrustedParts(UntrustedParts).Select(x => x.Name)) + (TrustPackages ? " (development builds you agreed to)" : " (not agreed to)"));
        if (OffersPawnIO) Add("PawnIO driver", InstallPawnIO ? "installed with WinGet" : "not installed: some sensors will be missing");
        if (NeedsHwinfo && !State.Hwinfo.Healthy && Installs)
            Add("HWiNFO", HwinfoChoice switch
            {
                HwinfoChoice.Install => "installed with WinGet, set up and started",
                HwinfoChoice.Configure => "set up and started",
                _ => "not ready yet",
            });
        if (!Settled)
        {
            var on = Wording.Options(this).Where(o => o.Get(this)).Select(o => o.Title).ToArray();
            Add("Options", on.Length > 0 ? string.Join(", ", on) : "none");
            var made = Dashboards.Select(d => Wording.Dashboard(d).Title + (d == Case ? $" ({CaseLayout})" : "")).ToArray();
            Add("Dashboards", made.Length > 0 ? string.Join(", ", made) : "none: readings go to InfluxDB only");
            if (made.Length > 1 && OpensFirst is { } first) Add("Opens first", Wording.Dashboard(first).Title);
        }
        if (Action == SetupAction.Remote && (Dashboards.Any() || SendDashboard)) Add("Grafana", SendDashboard ? (GrafanaChecked.Length > 0 ? $"{GrafanaUrl.Trim()}. {GrafanaChecked}" : GrafanaUrl.Trim()) : "you import the dashboards yourself");
        if ((Action == SetupAction.Remote || ChangesRemote) && DashboardLink.Trim().Length > 0) Add("Tray opens", DashboardLink.Trim());
        if (Installs && PcSummary is { } pc) Add("This PC", pc);
        return rows;
    }
}
