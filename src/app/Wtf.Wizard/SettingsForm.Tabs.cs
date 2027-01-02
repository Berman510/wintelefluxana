using Wtf.Branding;

namespace Wtf.Wizard;

internal sealed partial class SettingsForm
{
    private readonly Dictionary<string, (Control Control, int Tab)> _fields = new(StringComparer.Ordinal);
    private readonly List<Action> _follow = [];      // what shows, is enabled or says something else after a change
    private readonly List<SettingsGroup> _groups = [];
    private readonly List<(ChoiceView View, TabPage Page, int Below)> _choices = [];      // the trees, which are as high as their tab has room for
    private bool _showSensors;      // the dashboard tab lists sensors, not panels
    private bool _syncing;

    // How the last test of a server went; empty again when what it was about is changed.
    private (string Text, bool Ok) _influxTest = ("", true);
    private (string Text, bool Ok) _grafanaTest = ("", true);
    private (string Text, bool Ok) _pcs = ("", true);

    private int Px(int logical) => logical.Px(DeviceDpi);

    private static string TabTitle(SettingsTab tab) => tab.ToString();

    private void BuildTabs()
    {
        _follow.Clear();
        _fields.Clear();
        _groups.Clear();
        _choices.Clear();
        _tabs = new TabControl { Dock = DockStyle.Fill, Font = Font, AccessibleName = "Settings", Multiline = true };
        foreach (var tab in Enum.GetValues<SettingsTab>())
        {
            var page = new TabPage(TabTitle(tab)) { UseVisualStyleBackColor = true, AutoScroll = true, AccessibleName = TabTitle(tab) };
            var stack = new TableLayoutPanel
            {
                Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 1, BackColor = Color.Transparent,
                Padding = new Padding(Px(8), Px(8), Px(8), 0), Width = _main.ClientSize.Width,
            };
            stack.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            _tabs.TabPages.Add(page);
            page.Controls.Add(stack);
            switch (tab)
            {
                case SettingsTab.General: GeneralTab(stack); break;
                case SettingsTab.Sensors: SensorsTab(stack); break;
                case SettingsTab.Dashboard: DashboardTab(stack); break;
                case SettingsTab.Database: DatabaseTab(stack); break;
                case SettingsTab.Grafana: GrafanaTab(stack); break;
                default: AboutTab(stack); break;
            }
            page.ClientSizeChanged += (_, _) => FitChoices();
        }
        _tabs.SelectedIndexChanged += (_, _) => FitChoices();      // a tab that is not in front has no measures yet
    }

    /// <summary>A tree fills what the rest of its tab leaves of it, and is never so low that there is nothing to see in it.</summary>
    private void FitChoices()
    {
        foreach (var (view, page, below) in _choices)
        {
            if (!view.Visible || page.ClientSize.Height < 1) continue;
            var top = 0;
            for (Control c = view; c != page; c = c.Parent!) top += c.Top;
            var height = Math.Max(Px(210), page.ClientSize.Height - (top - page.AutoScrollPosition.Y) - below);
            if (view.Height == height) continue;
            view.Height = height;
            foreach (var g in _groups) g.Fit();
        }
    }

    // ---- the tabs
    private void GeneralTab(TableLayoutPanel t)
    {
        var tray = Group(t, "Tray icon");
        Option(tray, nameof(SetupModel.Tray));
        Option(tray, nameof(SetupModel.TrayAllUsers));
        Option(tray, nameof(SetupModel.TrayStartup), () => _model!.StartupNote);
        var collecting = Group(t, "Collecting");
        Option(collecting, nameof(SetupModel.StayPaused));
        Option(collecting, nameof(SetupModel.DiskBuffer));
    }

    private void SensorsTab(TableLayoutPanel t)
    {
        var m = _model!.Edited;
        var source = Group(t, "Sensor readings");
        // An install of 1.x stays on its plugin until another source is chosen here.
        string[] sources = m.RecordedSource.Length == 0 ? ["", SetupModel.Hwinfo, SetupModel.Lhm] : [SetupModel.Hwinfo, SetupModel.Lhm];
        Combo(source, nameof(m.Source), "Read them &from", sources.Select(s => (s, Wording.Source(s).Title)), () => m.Source, v => m.Source = v);
        var about = source.AddNoteUnder("");
        _follow.Add(() => about.Text = (m.Source == SetupModel.Lhm ? string.Join("\n", m.State.SourceNote) : Sentence(Wording.Source(m.Source).Description)) +
            (_model.WhyNot(nameof(m.Source)) is { } no ? $"\n{no}" : "") + (m.SwitchesTo2 ? "\n" + Wording.SwitchTo2 : ""));

        var driver = Group(t, "PawnIO driver");
        Check(driver, nameof(m.InstallPawnIO), "Install it with WinGet; its own setup opens", Wording.PawnIO + " Without it some sensors are missing.", () => m.InstallPawnIO, on => m.InstallPawnIO = on);
        driver.AddLink("About PawnIO (pawnio.eu)", () => _shell.Open(Wording.PawnIOSite));
        _follow.Add(() => driver.Visible = m.EffectiveSource == SetupModel.Lhm);

        HwinfoGroup(t, m);

        CollectedSensors(t, m);

        var panels = Group(t, "Panels and benchmarks");
        Option(panels, nameof(m.PresentMon), () => Sentence(Wording.Option(nameof(m.PresentMon), m).Description));      // each source has its own
        Option(panels, nameof(m.WireView));
        Option(panels, nameof(m.FrameCapture));
    }

    /// <summary>Only when HWiNFO is the source and is not ready: nothing can be applied without its readings.</summary>
    private void HwinfoGroup(TableLayoutPanel t, SetupModel m)
    {
        var h = m.State.Hwinfo;
        if (h.Healthy) return;
        var group = Group(t, "HWiNFO is not ready");
        group.AddNote(h.Missing ? Wording.HwinfoMissing : h.Message);
        if (m.HwinfoChoices.Count > 0)
        {
            Combo(group, nameof(m.HwinfoChoice), "When a&pplying", m.HwinfoChoices.Select(c => (c, Wording.Hwinfo(c, h).Title)), () => m.HwinfoChoice, v => m.HwinfoChoice = v);
            TextRow(group, nameof(m.HwinfoPath), "&Where it is", () => m.HwinfoPath, v => m.HwinfoPath = v, () => "HWiNFO64.exe or its folder", when: () => m.HwinfoChoice == HwinfoChoice.Portable);
            var note = group.AddNoteUnder("");
            _follow.Add(() => note.Text = m.HwinfoChoice switch
            {
                HwinfoChoice.Install => $"{Sentence(Wording.Hwinfo(HwinfoChoice.Install, h).Description)} {Wording.HwinfoChanges(h)}",
                HwinfoChoice.Configure => Wording.HwinfoChanges(h),
                HwinfoChoice.Portable => "Enter where it is, then press Look again.",
                _ => "Turn on Shared Memory Support in HWiNFO's settings, leave it running, then press Look again.",
            });
        }
        group.AddUnder(Button("&Look again", LookForHwinfoAsync));
        if (h.Missing) group.AddLink("HWiNFO's download page (hwinfo.com)", () => _shell.Open(Wording.HwinfoSite));
        _follow.Add(() => group.Visible = m.NeedsHwinfo);
    }

    private void CollectedSensors(TableLayoutPanel t, SetupModel m)
    {
        var g = Group(t, "Sensors to collect");
        if (_model!.Choices is not { } c) { NoChoices(g); return; }
        var note = g.AddNote("");
        _follow.Add(() => note.Text = "A sensor that is not ticked is not stored, and not on the dashboard. What was stored before stays." +
            (m.Source != m.RecordedSource ? $" This is what {Wording.Source(m.RecordedSource).Title} gives: after applying, the list is made again." : ""));
        // The heading of the group below stays in sight, so that nobody takes the tree for the end of the tab.
        Choices(g, nameof(_model.Choices), c.Collected, new("Sensors to collect", "sensors", "are collected", s => s.HasValue ? null : "no value now"), below: 44);
    }

    private void DashboardTab(TableLayoutPanel t)
    {
        var m = _model!.Edited;
        var which = Group(t, "Dashboards in Grafana");
        foreach (var d in SetupModel.AllDashboards)
        {
            var (title, description) = Wording.Dashboard(d);
            var box = which.AddCheck($"{title}: {description}");
            box.AccessibleName = title;
            box.AccessibleDescription = Sentence(description);
            box.CheckedChanged += (_, _) => Set(() => m.SetMakes(d, box.Checked));
            _follow.Add(() => { box.Checked = m.Makes(d); box.Visible = m.Offers(d); });
            Remember(d, box);
        }
        var layout = Combo(which, nameof(m.CaseLayout), "&Layout", SetupModel.CaseDisplays.Select(c => (c, $"{Wording.CaseDisplay(c).Title}: {Wording.CaseDisplay(c).Description}")), () => m.CaseLayout, v => m.CaseLayout = v,
            enabled: () => m.Makes(SetupModel.Case));
        layout.AccessibleName = "Layout of the case display";
        FirstDashboard(which, m);
        var note = which.AddNote("");
        _follow.Add(() =>
        {
            var opens = m.IsLocal ? "What opens first is for the tray and for Grafana's home page." : "What opens first is for the tray, when its link goes to one of these.";
            note.Text = $"{(m.Dashboards.Any() ? opens : Wording.NoDashboard)} {_model.UntickedNote}".TrimEnd();
        });
        which.AddNote("For dashboards of your own: every reading this PC sends, with a query for each.");
        which.AddLink("Show this PC's metrics...", ShowMetrics);
        var g = Group(t, "What the full dashboard shows");
        if (_model!.Choices is not { } c) { NoChoices(g); return; }
        g.AddNote("What is hidden is still collected: tick it again later, and its history is there.");
        if (_model.ImportNote is not null || !_model.IsLocal)
        {
            var import = g.AddNote("");
            _follow.Add(() => { import.Text = _model.ImportNote ?? ""; import.Visible = import.Text.Length > 0; });
        }
        var lists = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = Padding.Empty, WrapContents = false };
        RadioButton Which(string text, string name, bool sensors)
        {
            var r = new RadioButton { Text = text, AccessibleName = text.Replace("&", ""), AutoSize = true, Checked = _showSensors == sensors, Margin = new Padding(0, Px(3), Px(14), 0) };
            lists.Controls.Add(r);
            Remember(name, r);
            return r;
        }
        Which("Pa&nels", "ShowPanels", false).AccessibleDescription = "Lists the panels of the dashboard by section";
        var bySensor = Which("S&ensors", "ShowSensors", true);
        bySensor.AccessibleDescription = "Lists the sensors by device; one that is hidden is hidden in every panel";
        g.AddWide(lists);
        var panels = Choices(g, "HiddenPanels", c.ShownPanels, new("Panels to show", "panels", "are shown", p => c.IsEmpty(p) ? "left out: none of its sensors is collected and shown" : null), below: 24);
        var sensors = Choices(g, "HiddenSensors", c.ShownSensors, new("Sensors to show", "sensors", "are shown. One that is hidden is hidden in every panel", s => s.HasValue ? null : "no value now"), below: 24);
        void Turn()
        {
            SuspendLayout();
            (panels.Visible, sensors.Visible) = (!_showSensors, _showSensors);
            foreach (var x in _groups) x.Fit();
            ResumeLayout(true);
            FitChoices();
        }
        bySensor.CheckedChanged += (_, _) => { _showSensors = bySensor.Checked; Turn(); };
        Turn();
    }

    /// <summary>What opens first: only what is ticked can be chosen, and with nothing to choose from the box says so.</summary>
    private void FirstDashboard(SettingsGroup g, SetupModel m)
    {
        var box = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Anchor = AnchorStyles.Left | AnchorStyles.Right };
        string[] shown = [];
        g.AddRow("&Opens first", box);
        box.SelectedIndexChanged += (_, _) => { if (box.SelectedIndex >= 0 && box.SelectedIndex < shown.Length) Set(() => m.FirstDashboard = shown[box.SelectedIndex]); };
        _follow.Add(() =>
        {
            var now = m.Dashboards.Where(SetupModel.FirstDashboards.Contains).ToArray();
            if (!now.SequenceEqual(shown) || box.Items.Count == 0)
            {
                shown = now;
                box.Items.Clear();
                box.Items.AddRange([.. now.Length > 0 ? now.Select(d => Wording.Dashboard(d).Title) : ["none of these dashboards"]]);
            }
            box.SelectedIndex = Math.Max(0, Array.IndexOf(shown, m.OpensFirst));
            box.Enabled = shown.Length > 1;
        });
        Remember(nameof(m.FirstDashboard), box);
    }

    private void NoChoices(SettingsGroup g)
    {
        var why = g.AddNote("");
        _follow.Add(() => why.Text = _model!.WhyNoChoices);
        if (_model!.Edited.RecordedSource.Length > 0) g.AddLink("Upgrade this install (opens setup)...", () => OpenSetup(SetupAction.Upgrade));
    }

    private ChoiceView Choices(SettingsGroup g, string name, ChoiceList list, ChoiceWords words, int below)
    {
        var view = g.AddWide(new ChoiceView(list, words, Font, DeviceDpi, Set));
        _choices.Add((view, _tabs!.TabPages[^1], Px(below)));
        _follow.Add(view.Follow);
        Remember(name, view.Tree);
        Remember(name + "Search", view.Search);
        return view;
    }

    private async Task LookForHwinfoAsync()
    {
        var m = _model!.Edited;
        var r = await RunQuietlyAsync(m.StateRequest(), "Looking for HWiNFO...");
        if (r is null) return;
        if (!r.Ok) { Say(r.Message, problem: true); return; }
        var before = m.State.Hwinfo.State;
        m.UpdateHwinfo(r.Data);
        ShowSettings(nameof(m.HwinfoChoice));
        if (_model.Problem is null && before == m.State.Hwinfo.State && !m.State.Hwinfo.Healthy) Say(m.State.Hwinfo.Missing && m.HwinfoPath.Length > 0 ? "No HWiNFO64.exe was found there." : "Nothing changed: HWiNFO does not publish readings yet.", problem: true);
    }

    private void DatabaseTab(TableLayoutPanel t)
    {
        var m = _model!.Edited;
        if (m.IsLocal)
        {
            var here = Group(t, "InfluxDB on this PC");
            here.AddNote("wintelefluxana set up InfluxDB and Grafana on this PC and keeps them up to date. InfluxDB answers this PC only.");
            Days(here, nameof(m.RetentionDays), "&Days to keep", () => m.RetentionDays, v => m.RetentionDays = v);
            here.AddNoteUnder("The history of this PC; 0 keeps everything. With fewer days than now, older readings are deleted.");
            here.AddLink("Send to an InfluxDB server you already have instead (opens setup)...", () => OpenSetup(SetupAction.Remote));
            ThisPc(t, m);
            return;
        }

        var server = Group(t, "InfluxDB server");
        void Changed() => _influxTest = ("", true);
        TextRow(server, nameof(m.InfluxUrl), "&Address", () => m.InfluxUrl, v => { m.InfluxUrl = v; Changed(); }, () => "https://influx.example.lan:8086");
        Combo(server, nameof(m.InfluxMajor), "&Version", [(1, "InfluxDB 1.x"), (2, "InfluxDB 2.x"), (3, "InfluxDB 3.x")], () => m.InfluxMajor, v => { m.InfluxMajor = v; Changed(); });
        var database = TextRow(server, nameof(m.Database), "&Database", () => m.Database, v => m.Database = v);
        var name = LabelOf(database);
        _follow.Add(() => { name.Text = m.InfluxMajor == 2 ? "&Bucket" : "&Database"; database.AccessibleName = m.InfluxMajor == 2 ? "Bucket" : "Database"; });
        server.AddUnder(Button("&Test connection", TestInfluxAsync, "TestInflux"));
        Outcome(server, () => _influxTest);
        server.AddLink("Install InfluxDB and Grafana on this PC instead (opens setup)...", () => OpenSetup(SetupAction.Local));

        var account = Group(t, "Account");
        bool One() => m.InfluxMajor <= 1;
        TextRow(account, nameof(m.Username), "&User name", () => m.Username, v => m.Username = v, when: One);
        TextRow(account, nameof(m.Password), "&Password", () => m.Password, v => m.Password = v, () => m.HasSavedCredential ? KeepSaved : "Empty: the server asks for none", secret: true, when: One);
        TextRow(account, nameof(m.Organization), "&Organization", () => m.Organization, v => m.Organization = v, when: () => m.InfluxMajor == 2);
        TextRow(account, nameof(m.Token), "API to&ken", () => m.Token, v => m.Token = v, () => m.HasSavedCredential ? KeepSaved : "A token that may write to it", secret: true, when: () => m.InfluxMajor >= 2);
        var plain = account.AddNoteUnder("");
        _follow.Add(() =>
        {
            plain.Text = SetupModel.IsUnencrypted(m.InfluxUrl) ? "This address is plain http: the password or token crosses your network unencrypted. https is recommended." : "Use an account just for wintelefluxana, with access to this database only.";
        });

        ThisPc(t, m);

        if (m.State.LocalStack)
        {
            var unused = Group(t, "InfluxDB and Grafana on this PC");
            Option(unused, nameof(m.RemoveLocalStack));
        }
    }

    private const string LookingForPcs = "Looking for the PCs in the database...";

    /// <summary>The name this PC's data has, and the history of another PC to go on with: after a reinstall, or on a PC that replaces it.</summary>
    private void ThisPc(TableLayoutPanel t, SetupModel m)
    {
        var g = Group(t, "This PC");
        if (m.State.PcName.Length > 0) g.AddRow("Stored as", Value(m.State.PcName));
        if (_model!.PcQuestion is { } q)
        {
            g.AddNote(q.Text);
            Combo(g, nameof(m.PcAnswer), "From &now on", q.Pcs.Select(x => (x.Name, $"{x.Label} ({x.Description})")).Prepend((SetupModel.PcAsIs, "as it is")).Append((SetupModel.PcNew, q.NewLabel)), () => m.PcAnswer, v => m.PcAnswer = v);
            TextRow(g, nameof(m.PcName), "&Its name", () => m.PcName, v => m.PcName = v, when: () => m.PcAnswer == SetupModel.PcNew);
            g.AddNoteUnder(Wording.PcNameHint);
            return;
        }
        if (m.Pcs is { Checked: false })
        {
            g.AddNote("The account of this install can only write, so it cannot look for other PCs. Enter one that can read; it is used for this and not kept.");
            TextRow(g, nameof(m.ReadUsername), "Us&er name", () => m.ReadUsername, v => m.ReadUsername = v, when: () => m.InfluxMajor <= 1);
            TextRow(g, nameof(m.ReadPassword), "Pass&word", () => m.ReadPassword, v => m.ReadPassword = v, secret: true, when: () => m.InfluxMajor <= 1);
            TextRow(g, nameof(m.ReadToken), "&Read token", () => m.ReadToken, v => m.ReadToken = v, secret: true, when: () => m.InfluxMajor >= 2);
        }
        g.AddUnder(Button(Wording.ContinuePc, LookUpPcsAsync, "ContinuePc"));
        Outcome(g, () => _pcs);
    }

    private async Task LookUpPcsAsync()
    {
        var m = _model!;
        var r = await RunQuietlyAsync(m.PcRequest(), LookingForPcs);
        if (r is null) return;
        var found = m.Edited.UsePcs(r.Data, choose: true);
        _pcs = !found ? (r.Message, false) : m.Edited.Pcs!.Checked ? ("The database knows no other PC.", true) : ("", true);
        ShowSettings(m.PcQuestion is not null ? nameof(SetupModel.PcAnswer) : found && !m.Edited.Pcs!.Checked ? m.Edited.InfluxMajor >= 2 ? nameof(SetupModel.ReadToken) : nameof(SetupModel.ReadUsername) : "ContinuePc");
    }

    private const string KeepSaved = "Empty: keep the saved one";

    private async Task TestInfluxAsync()
    {
        var m = _model!;
        if (SetupModel.AddressProblem(m.Edited.InfluxUrl, "https://influx.example.lan:8086") is { } bad) { _influxTest = (bad, false); Sync(); return; }
        var r = await RunQuietlyAsync(m.Edited.InfluxTest(), "Looking for the server...");
        if (r is null) return;
        var other = m.FoundInflux(r);
        _influxTest = (r.Ok
            ? $"{Sentence(r.Message)}{(other ? $" The version is set to {m.Edited.InfluxMajor}.x." : "")} The account is checked when you apply, before anything is changed."
            : r.Message, r.Ok);
        Sync();
    }

    private void GrafanaTab(TableLayoutPanel t)
    {
        var m = _model!.Edited;
        if (m.IsLocal) LocalGrafana(t, m);
        else
        {
            var send = Group(t, "Dashboard in your Grafana");
            Check(send, nameof(m.SendDashboard), "Send the dashboard to my Grafana", "Now and with every upgrade. Unticked, you import dashboard.json yourself, and a saved token is deleted.", () => m.SendDashboard, on => m.SendDashboard = on);
            bool Sends() => m.SendDashboard;
            void Changed() => _grafanaTest = ("", true);
            TextRow(send, nameof(m.GrafanaUrl), "&Address", () => m.GrafanaUrl, v => { m.GrafanaUrl = v; Changed(); }, () => "https://grafana.example.lan", enabled: Sends);
            TextRow(send, nameof(m.GrafanaDatasource), "&Data source", () => m.GrafanaDatasource, v => { m.GrafanaDatasource = v; Changed(); }, () => "Name of the InfluxDB data source in Grafana");
            Combo(send, nameof(m.GrafanaUsesToken), "&Sign in with", [(true, "A service-account token"), (false, "A user name and password")], () => m.GrafanaUsesToken, v => { m.GrafanaUsesToken = v; Changed(); }, enabled: Sends);
            TextRow(send, nameof(m.GrafanaToken), "To&ken", () => m.GrafanaToken, v => { m.GrafanaToken = v; Changed(); }, () => m.HasSavedGrafanaToken ? KeepSaved : "Kept on this PC, for administrators only", secret: true, when: () => m.GrafanaUsesToken, enabled: Sends);
            TextRow(send, nameof(m.GrafanaUser), "&User name", () => m.GrafanaUser, v => { m.GrafanaUser = v; Changed(); }, when: () => !m.GrafanaUsesToken, enabled: Sends);
            TextRow(send, nameof(m.GrafanaPassword), "&Password", () => m.GrafanaPassword, v => { m.GrafanaPassword = v; Changed(); }, () => "Used this time only, never kept", secret: true, when: () => !m.GrafanaUsesToken, enabled: Sends);
            var test = send.AddUnder(Button("&Test connection", TestGrafanaAsync, "TestGrafana"));
            _follow.Add(() => test.Enabled = m.SendDashboard);
            Outcome(send, () => _grafanaTest);
            DashboardUpdate(send);

            var link = Group(t, "Dashboard link");
            TextRow(link, nameof(m.DashboardLink), "Tray &opens", () => m.DashboardLink, v => m.DashboardLink = v, () => "https://grafana.example.lan/d/...");
            link.AddNoteUnder(Wording.DashboardLink);
        }
    }

    private void LocalGrafana(TableLayoutPanel t, SetupModel m)
    {
        var here = Group(t, "Grafana on this PC");
        Check(here, nameof(m.GrafanaLan), "Let phones and other PCs on your network open Grafana", "InfluxDB stays on this PC only.", () => m.GrafanaLan, on => m.GrafanaLan = on);
        Check(here, nameof(m.GrafanaAnonymous), "Require signing in", "The user name is admin. Unticked, everyone who can open Grafana can look at everything that is collected, and change nothing.", () => !m.GrafanaAnonymous, on => m.GrafanaAnonymous = !on);
        TextRow(here, nameof(m.AdminPassword), "&Password for admin", () => m.AdminPassword, v => m.AdminPassword = v, () => "At least 8 characters", secret: true, when: () => m.NeedsAdminPassword);
        TextRow(here, nameof(m.AdminPasswordAgain), "The same a&gain", () => m.AdminPasswordAgain, v => m.AdminPasswordAgain = v, secret: true, when: () => m.NeedsAdminPassword);
        if (m.State.GrafanaExists) here.AddNote(Wording.AdminPassword, indent: true);
        DashboardUpdate(Group(t, "Dashboard"));
    }

    private void DashboardUpdate(SettingsGroup g)
    {
        var m = _model!;
        Combo(g, nameof(m.DashboardUpdate), "If you &edited it", SettingsModel.DashboardUpdates.Select(u => (u, u switch
        {
            "Copy" => "Update it, and keep yours as a copy",
            "Replace" => "Update it, and drop your changes",
            _ => "Keep yours, and do not update it",
        })), () => m.DashboardUpdate, v => m.DashboardUpdate = v, enabled: () => m.UpdatesDashboard);
        g.AddNoteUnder("For the dashboard you changed in Grafana. This choice holds for this time only.");
    }

    private async Task TestGrafanaAsync()
    {
        var m = _model!.Edited;
        if (m.Check(WizardPage.Grafana) is { } p && p.Field != nameof(m.DashboardLink)) { _grafanaTest = (p.Message, false); Sync(); FocusField(p.Field); return; }
        if (await RunQuietlyAsync(m.GrafanaTest(), "Checking Grafana...") is { } r) ShowGrafanaTest(r);
    }

    private void ShowGrafanaTest(SetupResult r)
    {
        _grafanaTest = (r.Ok ? $"{Sentence(r.Message)} {r.Text("advice")}".Trim() : r.Message, r.Ok);
        Sync();
    }

    private void ShowMetrics()
    {
        try
        {
            using var window = new MetricsForm(MetricsReport.Load(_model!.State.DataFolder));
            window.ShowDialog(this);
        }
        catch (MetricsException e) { MessageBox.Show(this, e.Message, MetricsForm.Title, MessageBoxButtons.OK, MessageBoxIcon.Information); }
    }

    private void AboutTab(TableLayoutPanel t)
    {
        var s = _model!.State;
        var version = Group(t, "wintelefluxana");
        version.AddRow("Installed", Value($"{s.Installed!.Version}{(s.Installed.InstalledAt.Length > 0 ? $", on {s.Installed.InstalledAt}" : "")}"));
        version.AddRow("Sends to", Value(s.Installed.IsLocal ? "InfluxDB and Grafana on this PC" : "your InfluxDB server"));
        version.AddRow("These setup files", Value(s.Version));
        version.AddLink("Website (wtfa.bermanoc.net)", () => _shell.Open(Brand.Website));
        version.AddLink("Releases and what changed (github.com)", () => _shell.Open(Brand.ReleasesPage));
        version.AddLink("Upgrade, repair or reinstall (opens setup)...", () => OpenSetup(null));

        var folders = Group(t, "Folders");
        foreach (var (name, path) in ((string, string)[])[("Programs", s.ProgramFolder), ("Data and records", s.DataFolder), ("Setup files", _setupFolder)])
            if (path.Length > 0) folders.AddRow(name, Value(path));
    }

    // ---- the parts of a tab
    private SettingsGroup Group(TableLayoutPanel t, string title)
    {
        var g = new SettingsGroup(title, Font, DeviceDpi);
        t.Controls.Add(g);
        _groups.Add(g);
        return g;
    }

    private void Remember(string name, Control control) => _fields[name] = (control, _tabs!.TabPages.Count - 1);

    private static Label LabelOf(Control field) => (Label)((TableLayoutPanel)field.Parent!).GetControlFromPosition(0, ((TableLayoutPanel)field.Parent!).GetRow(field))!;

    /// <summary>A person changed something: into the model, then everything that follows from it. Not when the window itself sets a control.</summary>
    private void Set(Action change)
    {
        if (_syncing) return;
        change();
        Sync();
    }

    /// <param name="note">What to say under it, when that is not always the same.</param>
    private void Option(SettingsGroup g, string key, Func<string>? note = null)
    {
        var m = _model!.Edited;
        var o = Wording.Option(key, m);
        Check(g, key, o.Title, Sentence(o.Description), () => o.Get(m), on => o.Set(m, on), note);
    }

    private CheckBox Check(SettingsGroup g, string name, string title, string description, Func<bool> get, Action<bool> set, Func<string>? now = null)
    {
        var box = g.AddCheck(title);
        var note = g.AddNote(description, indent: true);
        box.CheckedChanged += (_, _) => Set(() => set(box.Checked));
        _follow.Add(() =>
        {
            var no = _model!.WhyNot(name);
            box.Checked = get();
            box.Enabled = no is null;
            note.Text = box.AccessibleDescription = no ?? now?.Invoke() ?? description;
        });
        Remember(name, box);
        return box;
    }

    private ComboBox Combo<T>(SettingsGroup g, string name, string label, IEnumerable<(T Value, string Title)> choices, Func<T> get, Action<T> set, Func<bool>? enabled = null)
    {
        var all = choices.ToArray();
        var box = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Anchor = AnchorStyles.Left | AnchorStyles.Right };
        box.Items.AddRange([.. all.Select(c => c.Title)]);
        g.AddRow(label, box);
        box.SelectedIndexChanged += (_, _) => { if (box.SelectedIndex >= 0) Set(() => set(all[box.SelectedIndex].Value)); };
        _follow.Add(() =>
        {
            box.SelectedIndex = Array.FindIndex(all, c => EqualityComparer<T>.Default.Equals(c.Value, get()));
            box.Enabled = enabled?.Invoke() != false && _model!.WhyNot(name) is null;
        });
        Remember(name, box);
        return box;
    }

    /// <param name="hint">What an empty field means or looks like. A screen reader says it as well.</param>
    /// <param name="when">Shown only then.</param>
    private TextBox TextRow(SettingsGroup g, string name, string label, Func<string> get, Action<string> set, Func<string>? hint = null, bool secret = false, Func<bool>? when = null, Func<bool>? enabled = null)
    {
        var box = new TextBox { Text = get(), Anchor = AnchorStyles.Left | AnchorStyles.Right, UseSystemPasswordChar = secret, MaxLength = 2000 };
        var caption = g.AddRow(label, box);
        box.TextChanged += (_, _) => Set(() => set(box.Text));
        _follow.Add(() =>
        {
            if (box.Text != get()) box.Text = get();
            box.PlaceholderText = box.AccessibleDescription = hint?.Invoke() ?? "";
            box.Enabled = enabled?.Invoke() != false;
            if (when is not null) box.Visible = caption.Visible = when();
        });
        Remember(name, box);
        return box;
    }

    private void Days(SettingsGroup g, string name, string label, Func<string> get, Action<string> set)
    {
        var box = new NumericUpDown { Minimum = 0, Maximum = SettingsModel.MostDays, Width = Px(90), Anchor = AnchorStyles.Left, Value = SettingsModel.Days(get()) };
        g.AddRow(label, box);
        box.ValueChanged += (_, _) => Set(() => set(((int)box.Value).ToString(System.Globalization.CultureInfo.InvariantCulture)));
        // While it is typed, not only once the field is left: Apply would else stay off until then.
        box.TextChanged += (_, _) => { if (int.TryParse(box.Text, out var typed) && typed >= 0 && typed <= box.Maximum) Set(() => set(typed.ToString(System.Globalization.CultureInfo.InvariantCulture))); };
        Remember(name, box);
    }

    private Button Button(string text, Func<Task> click, string? name = null)
    {
        var b = new Button { Text = text, AutoSize = true, MinimumSize = new Size(Px(110), Px(27)), Margin = new Padding(0, Px(3), 0, Px(3)), UseVisualStyleBackColor = true };
        b.Click += async (_, _) => await click();
        if (name is not null) Remember(name, b);
        return b;
    }

    /// <summary>How the last test went, under its button; read out when it changes.</summary>
    private void Outcome(SettingsGroup g, Func<(string Text, bool Ok)> get)
    {
        var note = g.AddNoteUnder("");
        _follow.Add(() =>
        {
            var (text, ok) = get();
            var news = note.Text != text;
            note.Visible = text.Length > 0;
            note.Text = text;
            note.ForeColor = ok ? Theme.Good : Theme.Problem;
            if (news && note.IsHandleCreated) note.AccessibilityObject.RaiseLiveRegionChanged();
        });
    }

    private static Label Value(string text) => new() { Text = text, AutoSize = true, UseMnemonic = false, Anchor = AnchorStyles.Left };

    private static string Sentence(string text) => text.Length == 0 ? "" : char.ToUpperInvariant(text[0]) + text[1..].TrimEnd('.') + ".";

    /// <summary>Presses one of the window's buttons on whichever tab it is (snapshots, tests).</summary>
    public void Press(string name)
    {
        _tabs!.SelectedIndex = _fields[name].Tab;
        ((Button)_fields[name].Control).PerformClick();
    }

    /// <summary>The control of a setting (snapshots, tests).</summary>
    public Control Field(string name) => _fields[name].Control;

    // ---- the keyboard
    private string? FocusedField()
    {
        foreach (var (name, at) in _fields) if (!at.Control.IsDisposed && at.Control.ContainsFocus) return name;
        return null;
    }

    /// <summary>Goes to a setting, on whichever tab it is.</summary>
    public void FocusField(string name)
    {
        if (_tabs is null || !_fields.TryGetValue(name, out var at)) return;
        _tabs.SelectedIndex = at.Tab;
        at.Control.Focus();
        if (at.Control is TextBox t) t.SelectAll();
        _tabs.TabPages[at.Tab].ScrollControlIntoView(at.Control);
    }
}
