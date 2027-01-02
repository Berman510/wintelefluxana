namespace Wtf.Wizard;

internal sealed partial class WizardForm
{
    private string PageTitle(WizardPage page) => page switch
    {
        WizardPage.Action => "What do you want to do?",
        WizardPage.Legacy => "An older wintelefluxana is on this PC",
        WizardPage.Influx => "InfluxDB server",
        WizardPage.Account => "Account for InfluxDB",
        WizardPage.Local => "InfluxDB and Grafana on this PC",
        WizardPage.Source => "Where should the sensor readings come from?",
        WizardPage.Trust => "Install unsigned development builds?",
        WizardPage.Driver => "Install the PawnIO driver?",
        WizardPage.Hwinfo => "HWiNFO is needed",
        WizardPage.Options => "Options",
        WizardPage.Dashboards => "Which dashboards do you want?",
        WizardPage.Grafana => "Grafana dashboard",
        WizardPage.Pc => _model!.AsksReadLogin ? Wording.ReadLoginTitle : _model.Pcs!.Question!.Title,
        _ => "Summary",
    };

    private void BuildPage(PageLayout p, WizardPage page)
    {
        var m = _model!;
        switch (page)
        {
            case WizardPage.Action: ActionPage(p, m); break;
            case WizardPage.Legacy: LegacyPage(p, m); break;
            case WizardPage.Influx: InfluxPage(p, m); break;
            case WizardPage.Account: AccountPage(p, m); break;
            case WizardPage.Local: LocalPage(p, m); break;
            case WizardPage.Source: SourcePage(p, m); break;
            case WizardPage.Trust: TrustPage(p, m); break;
            case WizardPage.Driver: DriverPage(p, m); break;
            case WizardPage.Hwinfo: HwinfoPage(p, m); break;
            case WizardPage.Options: OptionsPage(p, m); break;
            case WizardPage.Dashboards: DashboardsPage(p, m); break;
            case WizardPage.Grafana: GrafanaPage(p, m); break;
            case WizardPage.Pc: PcPage(p, m); break;
            default: SummaryPage(p, m); break;
        }
    }

    private static void ActionPage(PageLayout p, SetupModel m)
    {
        p.Say($"Setup installs what is needed to watch and keep this PC's temperatures, clocks, power and game performance. This is version {m.State.Version}.");
        if (m.State.Conflict is { } conflict) p.Note($"{conflict}\n\nThis setup can only generate the files here.");
        else if (m.State.PackageProblem is { } broken)
            p.Note($"{broken}\n\nNothing can be installed from these setup files. Download them again, unpack them into a new folder, and start setup from there. Until then this setup can only generate the files.");
        p.Choices(nameof(m.Action), p.Title, m.Actions.Select(a => (a, Wording.Action(a, m.State).Title, Wording.Action(a, m.State).Description)), m.Action, a => m.Action = a);
        if (!m.State.Elevated && m.State.Conflict is null) p.Hint("Windows asks for administrator rights after this page. Generating files does not need them.");
    }

    private static void LegacyPage(PageLayout p, SetupModel m)
    {
        p.Say("It runs as the service 'telegraf', from before wintelefluxana had a service of its own.");
        p.Choices(nameof(m.MigrateLegacy), p.Title,
            [(true, "Replace it", "recommended: its credentials are used again, and it is put back if the new install fails"),
             (false, "Leave it running", "both then report, so this PC's data arrives twice")], m.MigrateLegacy, v => m.MigrateLegacy = v);
    }

    private void InfluxPage(PageLayout p, SetupModel m)
    {
        var caption = m.InfluxMajor == 2 ? "Bucket" : "Database (InfluxDB 2: bucket)";
        p.Field(nameof(m.InfluxUrl), "InfluxDB address", m.InfluxUrl, v => { m.InfluxUrl = v; m.InfluxMajor = m.AskInfluxVersion ? Math.Max(1, m.InfluxMajor) : 0; },
            "For example https://influx.example.lan:8086, or http://192.168.1.10:8086 if your server has no https.");
        p.Field(nameof(m.Database), caption, m.Database, v => m.Database = v);
        if (m.AskInfluxVersion)
        {
            p.Say("Which InfluxDB version is it?", 1f, Theme.Ink, FontStyle.Bold, 6);
            p.Choices(nameof(m.InfluxMajor), "Which InfluxDB version is it?",
                [(1, "InfluxDB 1.x", "user name + password (e.g. Home Assistant add-on)"), (2, "InfluxDB 2.x", "organization + bucket + API token"), (3, "InfluxDB 3.x", "database + token")],
                m.InfluxMajor, v => m.InfluxMajor = v);
            p.Button("&Look for the server again", async () =>
            {
                m.AskInfluxVersion = false;
                m.InfluxMajor = 0;
                await NextAsync();
            });
        }
        else p.Hint("Setup finds out which InfluxDB version it is.");
        if (m.Action == SetupAction.Generate) p.Field(nameof(m.OutputDir), "Folder for the files", m.OutputDir, v => m.OutputDir = v);
    }

    private static void AccountPage(PageLayout p, SetupModel m)
    {
        p.Say("Recommended: an account just for wintelefluxana, with access to this database only, not an admin account. It can then be limited and revoked on its own. setup-influxdb.ps1 in the setup folder creates one.");
        if (SetupModel.IsUnencrypted(m.InfluxUrl)) p.Note("This server's address is plain http: what you enter here crosses your network unencrypted. https is recommended.");
        if (m.InfluxMajor >= 2)
        {
            if (m.InfluxMajor == 2) p.Field(nameof(m.Organization), "Organization", m.Organization, v => m.Organization = v);
            p.Field(nameof(m.Token), "API token with write access", m.Token, v => m.Token = v, m.HasSavedCredential ? "Leave it empty to keep the saved one." : "", secret: true);
            return;
        }
        p.Field(nameof(m.Username), "User name", m.Username, v => m.Username = v);
        p.Field(nameof(m.Password), "Password", m.Password, v => m.Password = v, m.HasSavedCredential ? "Leave it empty to keep the saved one." : "Leave it empty only if your server asks for none.", secret: true);
    }

    private void LocalPage(PageLayout p, SetupModel m)
    {
        p.Field(nameof(m.RetentionDays), "Days of history to keep", m.RetentionDays, v => m.RetentionDays = v, "0 keeps everything.");
        p.Check(nameof(m.GrafanaLan), "Let phones and other PCs on your network open Grafana", "InfluxDB stays on this PC only", m.GrafanaLan, on => m.GrafanaLan = on);
        p.Say("Signing in to Grafana", 1f, Theme.Ink, FontStyle.Bold, 6).Margin = new Padding(0, p.Px(8), 0, p.Px(6));
        p.Choices(nameof(m.GrafanaAnonymous), "Signing in to Grafana",
            [(true, "Open dashboards without signing in", "everyone who can open Grafana can look at everything that is collected, and change nothing; good for a screen in the case"),
             (false, "Require signing in", m.State.GrafanaExists ? "with the user name admin and the password it already has" : "you choose the password; the user name is admin")],
            m.GrafanaAnonymous, v => { m.GrafanaAnonymous = v; Refresh(nameof(m.GrafanaAnonymous)); });
        if (m.NeedsAdminPassword)
        {
            p.Field(nameof(m.AdminPassword), "Password for admin", m.AdminPassword, v => m.AdminPassword = v, "At least 8 characters.", secret: true);
            p.Field(nameof(m.AdminPasswordAgain), "The same password again", m.AdminPasswordAgain, v => m.AdminPasswordAgain = v, secret: true);
        }
        else if (m.State.GrafanaExists)
            p.Hint(Wording.AdminPassword);
        else p.Hint("A random admin password is saved for changing Grafana's own settings.");
        p.Hint("Both programs together use about 400 MB of memory and little CPU. A separate machine (NAS, Home Assistant, home server) keeps your history if this PC is reinstalled.");
    }

    private void SourcePage(PageLayout p, SetupModel m)
    {
        if (m.SwitchesTo2)
            p.Note(Wording.SwitchTo2 + " Choose HWiNFO to keep the source you have.");
        p.Choices(nameof(m.Source), p.Title,
            ((string[])[SetupModel.Hwinfo, SetupModel.Lhm]).Select(s => (s, Wording.Source(s).Title, Wording.Source(s).Description)),
            m.Source, v => { m.Source = v; Refresh(nameof(m.Source)); });
        if (m.Source == SetupModel.Lhm) p.Note(string.Join("\n", m.State.SourceNote));
    }

    private static void TrustPage(PageLayout p, SetupModel m)
    {
        p.Say("These programs in this setup folder are not a release of wintelefluxana, and nobody signed them. Windows and setup cannot tell who made them:");
        p.Note(Wording.UntrustedList(m.UntrustedParts));
        p.Check(nameof(m.TrustPackages), "Install these development builds on this PC", "only if you built them yourself or trust where they came from", m.TrustPackages, on => m.TrustPackages = on);
    }

    private void DriverPage(PageLayout p, SetupModel m)
    {
        p.Say(Wording.PawnIO + " Other hardware tools use it too. Without it the install works, with fewer sensors.");
        if (!m.State.Winget) p.Note(Wording.NoWingetForPawnIO);
        else p.Choices(nameof(m.InstallPawnIO), p.Title,
            [(true, "Yes, install it with WinGet", "package namazso.PawnIO; its own setup opens. Adds CPU temperatures and power, motherboard, fan and memory module sensors"),
             (false, "No, go on without it", "those sensors will be missing; it can be added later")], m.InstallPawnIO, v => m.InstallPawnIO = v);
        p.Link("About PawnIO (pawnio.eu)", Wording.PawnIOSite, _shell.Open);
    }

    private void HwinfoPage(PageLayout p, SetupModel m)
    {
        var h = m.State.Hwinfo;
        p.Say(h.Missing ? Wording.HwinfoMissing : h.Message);
        if (h.Missing) p.Say("HWiNFO is a program by REALiX with its own license; it is not part of wintelefluxana. The free version stops sharing its readings after 12 hours; HWiNFO Pro has no limit.");
        (HwinfoChoice, string, string) Describe(HwinfoChoice c) => (c, Wording.Hwinfo(c, h).Title, Wording.Hwinfo(c, h).Description);
        if (m.HwinfoChoices.Count > 0)
            p.Choices(nameof(m.HwinfoChoice), p.Title, m.HwinfoChoices.Select(Describe), m.HwinfoChoice, v => { m.HwinfoChoice = v; Refresh(nameof(m.HwinfoChoice)); });
        else p.Hint("Press Next once HWiNFO is ready: setup looks again.");
        if (m.HwinfoChoice is HwinfoChoice.Install or HwinfoChoice.Configure) p.Note(Wording.HwinfoChanges(h));
        if (m.HwinfoChoice == HwinfoChoice.Portable) p.Field(nameof(m.HwinfoPath), "HWiNFO64.exe or its folder", m.HwinfoPath, v => m.HwinfoPath = v);
        if (h.Missing) p.Link("HWiNFO's download page (hwinfo.com)", Wording.HwinfoSite, _shell.Open);
    }

    private static void OptionsPage(PageLayout p, SetupModel m)
    {
        var rows = new List<(WizardOption Option, ChoiceRow Row)>();
        void Follow()
        {
            // One option can change another (the tray for every user is still the tray).
            foreach (var (o, row) in rows)
            {
                if (row.Checked != o.Get(m)) row.Checked = o.Get(m);
                if (o.Key == "StayPaused") row.Enabled = m.Tray;      // pausing is done from the tray
            }
        }
        foreach (var o in Wording.Options(m)) rows.Add((o, p.Check(o.Key, o.Title, o.Description, o.Get(m), on => { o.Set(m, on); Follow(); })));
        Follow();
        if (!m.Installs) p.Hint("Generating files only skips the tray and the benchmark extras.");
    }

    private void DashboardsPage(PageLayout p, SetupModel m)
    {
        p.Say("Setup makes these for Grafana.");
        foreach (var d in SetupModel.AllDashboards.Where(m.Offers))
        {
            var (title, description) = Wording.Dashboard(d);
            p.Check(d, title, description, m.Makes(d), on => { m.SetMakes(d, on); if (d == SetupModel.Case) Refresh(d); });
        }
        if (m.Makes(SetupModel.Case))
        {
            p.Say("Layout of the case display", style: FontStyle.Bold);
            p.Choices(nameof(m.CaseLayout), "Layout of the case display", SetupModel.CaseDisplays.Select(c => (c, Wording.CaseDisplay(c).Title, Wording.CaseDisplay(c).Description)), m.CaseLayout, c => m.CaseLayout = c);
        }
        p.Hint(Wording.NoDashboard + (m.Installs ? " Change this at any time in the tray's settings." : ""));
    }

    private void GrafanaPage(PageLayout p, SetupModel m)
    {
        p.Choices(nameof(m.SendDashboard), p.Title,
            [(true, "Send it to my Grafana now", "a service-account token or a user with the Editor role; checked before anything is installed"),
             (false, "I will import the dashboards myself", "Dashboards > New > Import; the end of the install says where the file is")],
            m.SendDashboard, v => { m.SendDashboard = v; Refresh(nameof(m.SendDashboard)); });
        if (m.SendDashboard)
        {
            p.Field(nameof(m.GrafanaUrl), "Grafana address", m.GrafanaUrl, v => m.GrafanaUrl = v, "For example https://grafana.example.lan");
            p.Field(nameof(m.GrafanaDatasource), "Name of the InfluxDB data source in Grafana", m.GrafanaDatasource, v => m.GrafanaDatasource = v);
            p.Hint("Recommended: a Grafana organization just for wintelefluxana, with its own InfluxDB data source and a service account that is Admin there only (needed for the kiosk link). How: docs/installation.md, \"Accounts wintelefluxana uses on your servers\".");
            p.Choices(nameof(m.GrafanaUsesToken), "Sign in to Grafana with",
                [(true, "A service-account token", "recommended; kept on this PC for administrators only, for later upgrades"),
                 (false, "A user name and password", "a Grafana user just for wintelefluxana; https only, never kept")],
                m.GrafanaUsesToken, v => { m.GrafanaUsesToken = v; Refresh(nameof(m.GrafanaUsesToken)); });
            if (m.GrafanaUsesToken) p.Field(nameof(m.GrafanaToken), "Service-account token", m.GrafanaToken, v => m.GrafanaToken = v, m.HasSavedGrafanaToken ? "Leave it empty to keep the saved one." : "", secret: true);
            else
            {
                p.Field(nameof(m.GrafanaUser), "Grafana user name", m.GrafanaUser, v => m.GrafanaUser = v);
                p.Field(nameof(m.GrafanaPassword), "Password", m.GrafanaPassword, v => m.GrafanaPassword = v, secret: true);
            }
        }
        p.Field(nameof(m.DashboardLink), "Address you open the dashboard at, for the tray (optional)", m.DashboardLink, v => m.DashboardLink = v, Wording.DashboardLink);
    }

    private void PcPage(PageLayout p, SetupModel m)
    {
        if (m.AsksReadLogin)
        {
            p.Say(Wording.ReadLogin);
            if (m.InfluxMajor >= 2) p.Field(nameof(m.ReadToken), "API token with read access (optional)", m.ReadToken, v => m.ReadToken = v, Wording.ReadLoginOnce, secret: true);
            else
            {
                p.Field(nameof(m.ReadUsername), "User name that can read (optional)", m.ReadUsername, v => m.ReadUsername = v);
                p.Field(nameof(m.ReadPassword), "Its password", m.ReadPassword, v => m.ReadPassword = v, Wording.ReadLoginOnce, secret: true);
            }
            return;
        }
        var q = m.Pcs!.Question!;
        p.Say(q.Text);
        p.Choices(nameof(m.PcAnswer), p.Title, q.Pcs.Select(x => (x.Name, x.Label, x.Description)).Append((SetupModel.PcNew, q.NewLabel, q.NewDescription)), m.PcAnswer, v => { m.PcAnswer = v; Refresh(nameof(m.PcAnswer)); });
        if (m.PcAnswer == SetupModel.PcNew) p.Field(nameof(m.PcName), Wording.PcName, m.PcName, v => m.PcName = v, Wording.PcNameHint);
    }

    private void SummaryPage(PageLayout p, SetupModel m)
    {
        p.Rows(m.Summary());
        p.Say(m.Action == SetupAction.Generate ? "Nothing is written before you press the button below." : "Nothing on this PC is changed before you press the button below.", below: 8);
        if (m.CanPreview) p.Button("Only &show what would be done", async () => await ApplyAsync(planOnly: true));
        else if (m.Installs) p.Hint("What would be done can only be shown in advance while HWiNFO is running: setup plans from its readings.");
    }
}
