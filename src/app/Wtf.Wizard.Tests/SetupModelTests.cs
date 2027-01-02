using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace Wtf.Wizard.Tests;

public class SetupModelTests
{
    [Theory]
    [InlineData("GAMING-PC", true)]
    [InlineData("a", true)]
    [InlineData("deck_2.local", true)]
    [InlineData("", false)]
    [InlineData("-pc", false)]
    [InlineData("pc-", false)]
    [InlineData("two words", false)]
    [InlineData("pc\n", false)]
    [InlineData("a,b", false)]
    public void A_pcs_name_follows_the_installers_rule(string name, bool allowed) => Assert.Equal(allowed, PcLookup.IsName(name));

    [Fact]
    public void A_pcs_name_has_at_most_64_characters() => Assert.Equal((true, false), (PcLookup.IsName(new string('a', 64)), PcLookup.IsName(new string('a', 65))));

    private const string Sentinel = "S3ntinel-Secret-42";

    private static SetupModel Model(SetupAction? start = null, Action<SetupModel>? answers = null, SetupState? state = null)
    {
        var m = new SetupModel(state ?? Snapshots.Sample(), start);
        answers?.Invoke(m);
        return m;
    }

    private static string Pages(SetupModel m) => string.Join(" ", m.Pages());

    // ---- the first page
    [Fact]
    public void A_new_pc_starts_with_a_local_install()
    {
        var m = Model();
        Assert.Equal([SetupAction.Local, SetupAction.Remote, SetupAction.Generate], m.Actions);
        Assert.Equal(SetupAction.Local, m.Action);
    }

    [Fact]
    public void An_installed_pc_starts_with_upgrade()
    {
        var m = Model(state: Snapshots.Sample(installed: "local"));
        Assert.Equal([SetupAction.Change, SetupAction.Upgrade, SetupAction.Repair, SetupAction.Local, SetupAction.Remote, SetupAction.Generate], m.Actions);
        Assert.Equal(SetupAction.Upgrade, m.Action);
    }

    [Fact]
    public void A_newer_install_leaves_only_generating_files()
    {
        var m = Model(SetupAction.Upgrade, state: Snapshots.Sample(installed: "local", conflict: "newer"));
        Assert.Equal([SetupAction.Generate], m.Actions);
        Assert.Equal(SetupAction.Generate, m.Action);
    }

    [Fact]
    public void An_install_this_account_cannot_read_is_worked_with_after_elevating()
    {
        var m = Model(state: Snapshots.Sample(elevated: false, locked: true));
        Assert.Equal([SetupAction.Manage, SetupAction.Generate], m.Actions);
        Assert.True(m.NeedsElevation);
        Assert.Throws<InvalidOperationException>(() => m.Build(false));
        // The elevated wizard, which can read it, starts where one that needed no rights would have.
        Assert.Equal(SetupAction.Upgrade, Model(SetupAction.Manage, state: Snapshots.Sample(installed: "remote")).Action);
    }

    [Theory]
    [InlineData("Local", false, true)]
    [InlineData("Remote", false, true)]
    [InlineData("Generate", false, false)]
    [InlineData("Local", true, false)]
    public void Only_what_changes_the_pc_asks_for_administrator_rights(string action, bool elevated, bool expected) =>
        Assert.Equal(expected, Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(elevated: elevated)).NeedsElevation);

    // ---- which pages
    [Theory]
    [InlineData("Local", "Action Local Options Dashboards Summary")]
    [InlineData("Remote", "Action Influx Account Options Dashboards Grafana Summary")]
    [InlineData("Generate", "Action Influx Options Dashboards Summary")]
    public void Pages_of_a_new_install(string action, string pages) => Assert.Equal(pages, Pages(Model(Enum.Parse<SetupAction>(action))));

    [Theory]
    [InlineData("local", "Change", "Action")]      // the settings window asks the rest
    [InlineData("remote", "Change", "Action")]
    [InlineData("local", "Upgrade", "Action Summary")]
    [InlineData("remote", "Repair", "Action Summary")]
    public void Pages_of_an_existing_install(string mode, string action, string pages) =>
        Assert.Equal(pages, Pages(Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(installed: mode))));

    [Fact]
    public void Lhm_leads_to_the_driver_and_past_hwinfo()
    {
        var state = Snapshots.Sample(collector: "signed", hwinfo: "missing");
        Assert.Equal("Action Local Source Hwinfo Options Dashboards Summary", Pages(Model(state: state)));
        Assert.Equal("Action Local Source Driver Options Dashboards Summary", Pages(Model(state: state, answers: m => m.Source = SetupModel.Lhm)));
        Assert.DoesNotContain(WizardPage.Driver, Model(state: Snapshots.Sample(collector: "signed", pawnio: true), answers: m => m.Source = SetupModel.Lhm).Pages());
    }

    [Fact]
    public void A_1x_install_is_asked_for_its_source_once_on_upgrade_and_never_on_repair()
    {
        Assert.Contains(WizardPage.Source, Model(state: Snapshots.Sample(installed: "local", collector: "signed")).Pages());
        Assert.DoesNotContain(WizardPage.Source, Model(state: Snapshots.Sample(installed: "local", collector: "signed", source: "hwinfo")).Pages());
        Assert.DoesNotContain(WizardPage.Source, Model(SetupAction.Repair, state: Snapshots.Sample(installed: "local", collector: "signed")).Pages());
    }

    private static string Allowed(SetupModel m) => string.Join(" ", m.Build(false).Parameters.Where(p => p.Key.StartsWith("Allow", StringComparison.Ordinal)).Select(p => $"{p.Key}={p.Value}"));

    [Theory]
    [InlineData("Local", "signed", "untrusted", "AllowUntrustedCollector=True")]
    [InlineData("Local", "untrusted", "untrusted", "AllowUntrustedApp=True AllowUntrustedCollector=True")]
    [InlineData("Remote", "untrusted", null, "AllowUntrustedApp=True")]
    [InlineData("Upgrade", "untrusted", "signed", "AllowUntrustedApp=True")]
    [InlineData("Repair", "untrusted", "untrusted", "AllowUntrustedApp=True")]      // of 1.x: no collector is used
    public void Development_builds_need_one_yes(string action, string app, string? collector, string allowed)
    {
        var m = Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(installed: "local", app: app, collector: collector));
        Assert.Single(m.Pages(), WizardPage.Trust);
        Assert.Equal(nameof(m.TrustPackages), m.Check(WizardPage.Trust)?.Field);
        Assert.Equal("", Allowed(m));
        Assert.Contains(m.Summary(), r => r.Name == "Not signed" && r.Value.Contains("not agreed"));
        m.TrustPackages = true;
        Assert.Null(m.Check(WizardPage.Trust));
        Assert.Equal(allowed, Allowed(m));
    }

    [Theory]
    [InlineData("Local", "signed", "pinned")]
    [InlineData("Upgrade", "installed", "installed")]      // the build this PC has already: asked about when it came
    [InlineData("Generate", "untrusted", "untrusted")]     // installs neither
    [InlineData("Local", null, null)]
    public void Nothing_is_asked_or_allowed_without_a_new_development_build(string action, string? app, string? collector)
    {
        var m = Model(Enum.Parse<SetupAction>(action), x => { x.InfluxUrl = "https://influx.example.lan"; x.TrustPackages = true; }, Snapshots.Sample(installed: "local", source: "hwinfo", app: app, collector: collector));
        Assert.DoesNotContain(WizardPage.Trust, m.Pages());
        Assert.Equal("", Allowed(m));
        Assert.DoesNotContain(m.Summary(), r => r.Name == "Not signed");
    }

    [Fact]
    public void A_yes_does_not_cover_a_program_the_page_did_not_name()
    {
        var m = Model(SetupAction.Repair, state: Snapshots.Sample(installed: "local", app: "untrusted", collector: "untrusted"));
        m.TrustPackages = true;
        m.Action = SetupAction.Upgrade;      // brings the collector too
        Assert.False(m.TrustPackages);
        Assert.NotNull(m.Check(WizardPage.Trust));
        Assert.Equal("", Allowed(m));
        m.TrustPackages = true;
        m.Action = SetupAction.Repair;
        Assert.Equal("AllowUntrustedApp=True", Allowed(m));
        m.TrustPackages = false;
        Assert.Equal("", Allowed(m));
    }

    [Theory]
    [InlineData("damaged", "untrusted")]
    [InlineData("untrusted", "damaged")]
    public void A_damaged_package_cannot_be_agreed_to(string app, string collector)
    {
        var m = Model(SetupAction.Upgrade, state: Snapshots.Sample(installed: "local", source: "hwinfo", app: app, collector: collector));
        Assert.Equal([SetupAction.Generate], m.Actions);
        Assert.Contains("SHA-256", m.State.PackageProblem);
        m.TrustPackages = true;
        Assert.DoesNotContain(WizardPage.Trust, m.Pages());
    }

    // ---- defaults and safeguards
    [Fact]
    public void Hwinfo_is_preselected() => Assert.Equal("hwinfo", Model(state: Snapshots.Sample(collector: "signed")).Source);

    [Fact]
    public void Leaving_everything_as_it_is_never_removes_the_sign_in()
    {
        foreach (var action in (SetupAction[])[SetupAction.Change, SetupAction.Local])
        {
            var signIn = Model(action, state: Snapshots.Sample(installed: "local", anonymous: false));
            Assert.Equal(false, signIn.Build(false).Parameters["GrafanaAnonymous"]);
            Assert.Equal(true, Model(action, state: Snapshots.Sample(installed: "local", anonymous: true)).Build(false).Parameters["GrafanaAnonymous"]);
        }
        // Next to the data of an earlier Grafana, whose sign-in setting is not known.
        Assert.False(Model(state: Snapshots.Sample(change: d => d["grafanaExists"] = true)).GrafanaAnonymous);
        Assert.True(Model().GrafanaAnonymous);
    }

    [Fact]
    public void Open_to_the_network_without_sign_in_is_noticed()
    {
        Assert.False(Model().OpensGrafanaToNetwork);
        Assert.True(Model(answers: m => m.GrafanaLan = true).OpensGrafanaToNetwork);
        Assert.False(Model(answers: m => { m.GrafanaLan = true; m.GrafanaAnonymous = false; }).OpensGrafanaToNetwork);
    }

    [Fact]
    public void The_recorded_settings_are_filled_in()
    {
        var m = Model(SetupAction.Change, state: Snapshots.Sample(installed: "local"));
        Assert.Equal("Tall", m.CaseLayout);
        Assert.Equal("Full Case", string.Join(" ", m.Dashboards));      // the 1.x plugin has no overview as a picture
        Assert.True(m.PresentMon);
        Assert.Equal("30", m.RetentionDays);
        var r = Model(SetupAction.Remote, state: Snapshots.Sample(installed: "remote"));
        Assert.Equal("https://influx.example.lan:8086", r.InfluxUrl);
        Assert.Equal("https://grafana.example.lan/d/wintelefluxana-pc-gaming", r.DashboardLink);
    }

    [Theory]
    [InlineData("https://influx.example.lan:8086", 1, true)]
    [InlineData("https://INFLUX.example.lan:8086/", 1, true)]
    [InlineData("https://influx.example.lan", 1, false)]
    [InlineData("http://influx.example.lan:8086", 1, false)]
    [InlineData("https://other.example.lan:8086", 1, false)]
    [InlineData("https://influx.example.lan:8086", 2, false)]
    public void The_saved_password_is_only_for_the_server_it_belongs_to(string url, int major, bool expected) =>
        Assert.Equal(expected, Model(SetupAction.Remote, m => { m.InfluxUrl = url; m.InfluxMajor = major; }, Snapshots.Sample(installed: "remote")).HasSavedCredential);

    [Theory]        // the installer refuses a saved one for another account, and nobody can answer it from the window
    [InlineData(1, "telegraf", null)]
    [InlineData(1, " telegraf ", null)]
    [InlineData(1, "", null)]
    [InlineData(1, "Telegraf", "Password")]
    [InlineData(1, "bob", "Password")]
    [InlineData(2, "home", null)]
    [InlineData(2, "Home", "Token")]
    [InlineData(2, "work", "Token")]
    public void The_saved_credential_is_only_for_its_user_or_organization(int major, string account, string? asksFor)
    {
        var m = Model(SetupAction.Remote, state: Snapshots.Sample(installed: "remote", change: d =>
        {
            d["settings"]!["influxVersion"] = major == 1 ? "1" : "2";
            d["settings"]!["organization"] = "home";
        }));
        m.InfluxMajor = major;
        if (major == 1) m.Username = account; else m.Organization = account;
        Assert.Equal(asksFor is null, m.HasSavedCredential);
        Assert.Equal(asksFor, m.Check(WizardPage.Account)?.Field);
        if (major == 1) m.Password = "x"; else m.Token = "x";
        Assert.Null(m.Check(WizardPage.Account));
    }

    [Fact]
    public void The_tray_for_everyone_is_still_the_tray()
    {
        var m = Model();
        m.SetTray(false);
        m.SetTrayAllUsers(true);
        Assert.True(m.Tray);
        m.SetTray(false);
        Assert.False(m.TrayAllUsers);
    }

    [Fact]
    public void With_lhm_the_collector_gets_the_game_readings_unless_they_are_turned_off()
    {
        var pc = Snapshots.Sample(installed: "local", collector: "signed", source: "lhm");
        var m = Model(SetupAction.Change, state: pc);
        Assert.Contains("Intel PresentMon", Wording.Options(m).Single(o => o.Key == "PresentMon").Description);
        Assert.Equal(true, m.Build(false).Parameters["PresentMon"]);
        m.PresentMon = false;
        Assert.Equal(false, m.Build(false).Parameters["PresentMon"]);
    }

    /// <summary>What the option means depends on the source, so the answer for one is not one for the other.</summary>
    [Fact]
    public void Each_source_has_its_own_answer_about_the_game_readings()
    {
        var pc = Snapshots.Sample(installed: "remote", collector: "signed", source: "hwinfo", change: d => { d["settings"]!["presentMon"] = false; });
        var m = Model(SetupAction.Change, state: pc);
        Assert.False(m.PresentMon);
        m.Source = SetupModel.Lhm;
        Assert.True(m.PresentMon);
        m.PresentMon = false;
        m.Source = SetupModel.Hwinfo;
        m.PresentMon = true;
        m.Source = SetupModel.Lhm;
        Assert.False(m.PresentMon);
        Assert.False(Model(SetupAction.Change, state: Snapshots.Sample(installed: "remote", collector: "signed", source: "lhm", change: d => { d["gameReadings"] = false; })).PresentMon);
    }

    // ---- answers that cannot be right
    [Theory]
    [InlineData("influx")]
    [InlineData("")]
    [InlineData("ftp://influx.example.lan")]
    public void A_wrong_address_is_refused(string url) => Assert.Equal("InfluxUrl", Model(SetupAction.Remote, m => m.InfluxUrl = url).Check(WizardPage.Influx)?.Field);

    [Fact]
    public void A_password_in_an_address_is_refused_and_not_repeated()
    {
        var p = Model(SetupAction.Remote, m => m.InfluxUrl = $"https://me:{Sentinel}@influx.example.lan").Check(WizardPage.Influx);
        Assert.NotNull(p);
        Assert.DoesNotContain(Sentinel, p.Message);
    }

    [Theory]
    [InlineData("30", true)]
    [InlineData("0", true)]
    [InlineData("-1", false)]
    [InlineData("1.5", false)]
    [InlineData("a", false)]
    [InlineData("", false)]
    public void Days_are_a_whole_number(string days, bool good) => Assert.Equal(good, Model(answers: m => m.RetentionDays = days).Check(WizardPage.Local) is null);

    [Theory]
    [InlineData("short", "short", "AdminPassword")]
    [InlineData("long enough", "long enougH", "AdminPasswordAgain")]
    [InlineData("with ${this}", "with ${this}", "AdminPassword")]
    [InlineData("long enough", "long enough", null)]
    public void The_first_admin_password_is_checked(string first, string again, string? field) =>
        Assert.Equal(field, Model(answers: m => { m.GrafanaAnonymous = false; m.AdminPassword = first; m.AdminPasswordAgain = again; }).Check(WizardPage.Local)?.Field);

    [Fact]
    public void An_existing_grafana_keeps_its_password()
    {
        var m = Model(SetupAction.Change, state: Snapshots.Sample(installed: "local", anonymous: false));
        Assert.False(m.NeedsAdminPassword);
        Assert.Null(m.Check(WizardPage.Local));
        Assert.Empty(m.Build(false).Secrets);
    }

    [Fact]
    public void A_token_is_needed_unless_one_is_saved()
    {
        Assert.Equal("Token", Model(SetupAction.Remote, m => { m.InfluxMajor = 3; m.InfluxUrl = "https://x.example.lan"; }).Check(WizardPage.Account)?.Field);
        Assert.Equal("Organization", Model(SetupAction.Remote, m => { m.InfluxMajor = 2; m.InfluxUrl = "https://x.example.lan"; m.Token = "t"; }).Check(WizardPage.Account)?.Field);
    }

    // ---- requests
    [Fact]
    public void A_new_local_install()
    {
        var r = Model().Build(false);
        Assert.Equal("install", r.Operation);
        Assert.Equal("CaseDisplay=None Dashboards=Canvas,Full DiskBuffer=False FirstDashboard=Canvas FrameCapture=False GrafanaAnonymous=True GrafanaLan=False Local=True PresentMon=False ResumeAfterRestart=False RetentionDays=30 Tray=True TrayAllUsers=False WireView=False",
            string.Join(" ", r.Parameters.Select(p => $"{p.Key}={p.Value}")));
        Assert.Empty(r.Secrets);
        Assert.Equal("plan", Model().Build(true).Operation);
    }

    [Fact]
    public void Upgrade_and_repair_send_only_that()
    {
        Assert.Equal(["Upgrade"], Model(SetupAction.Upgrade, state: Snapshots.Sample(installed: "local")).Build(false).Parameters.Keys);
        Assert.Equal(["Repair"], Model(SetupAction.Repair, state: Snapshots.Sample(installed: "local")).Build(false).Parameters.Keys);
    }

    [Fact]
    public void An_upgrade_to_2_brings_the_collector_and_the_source()
    {
        var p = Model(state: Snapshots.Sample(installed: "local", collector: "signed")).Build(false).Parameters;
        Assert.Equal("hwinfo", p["SensorSource"]);
        // Named, the installer would take it for another one than the setup folder's own, and install it again each time.
        Assert.DoesNotContain(p.Keys, k => k is "CollectorDir" or "AppDir");
    }

    [Theory]
    [InlineData("Upgrade", "", "signed", true, "HWiNFO, through the 2.0 collector instead of the 1.x plugin")]
    [InlineData("Change", "", "signed", true, "HWiNFO, through the 2.0 collector instead of the 1.x plugin")]
    [InlineData("Repair", "", "signed", false, "HWiNFO, through the 1.x plugin, as before")]
    [InlineData("Upgrade", "", null, false, "HWiNFO, through the 1.x plugin, as before")]
    [InlineData("Upgrade", "lhm", "signed", false, "LibreHardwareMonitor (can show fewer sensors than HWiNFO)")]
    public void Moving_from_1x_to_the_2_collector_is_said(string action, string recorded, string? collector, bool switches, string sensors)
    {
        var m = Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(installed: "local", source: recorded, collector: collector));
        Assert.Equal(switches, m.SwitchesTo2);
        Assert.Equal(sensors, Assert.Single(m.Summary(), r => r.Name == "Sensors from").Value);
        Assert.Equal(switches, m.Build(false).Parameters.ContainsKey("SensorSource"));
    }

    [Fact]
    public void A_new_install_switches_nothing() => Assert.False(Model(state: Snapshots.Sample(collector: "signed")).SwitchesTo2);

    [Theory]
    [InlineData(1, "Password")]
    [InlineData(2, "Token")]
    [InlineData(3, "Token")]
    public void A_remote_install_for_each_influxdb(int major, string secret)
    {
        var r = Model(SetupAction.Remote, m => { m.InfluxUrl = " https://influx.example.lan:8086 "; m.InfluxMajor = major; m.Organization = "home"; m.Token = m.Password = Sentinel; }).Build(false);
        Assert.Equal("https://influx.example.lan:8086", r.Parameters["InfluxUrl"]);
        Assert.Equal(major.ToString(), r.Parameters["InfluxVersion"]);
        Assert.Equal(major == 2, r.Parameters.ContainsKey("Organization"));
        Assert.Equal(major == 1, r.Parameters.ContainsKey("Username"));
        Assert.Equal([secret], r.Secrets.Keys);
        Assert.DoesNotContain(Sentinel, r.ToString());
        Assert.DoesNotContain(r.Parameters.Values, v => v.ToString()!.Contains(Sentinel));
    }

    [Fact]
    public void An_empty_password_means_none_or_the_saved_one()
    {
        void Server(SetupModel m) { m.InfluxUrl = "https://influx.example.lan:8086"; m.InfluxMajor = 1; }
        Assert.Equal("", Model(SetupAction.Remote, Server).Build(false).Secrets["Password"]);
        Assert.Empty(Model(SetupAction.Remote, Server, Snapshots.Sample(installed: "remote")).Build(false).Secrets);
    }

    [Fact]
    public void Moving_to_a_server_says_what_happens_to_the_local_one()
    {
        void Server(SetupModel m) { m.InfluxUrl = "https://influx.example.lan:8086"; m.InfluxMajor = 1; }
        var state = Snapshots.Sample(installed: "local");
        Assert.Equal(false, Model(SetupAction.Remote, Server, state).Build(false).Parameters["KeepLocalStack"]);
        Assert.Equal(true, Model(SetupAction.Remote, m => { Server(m); m.RemoveLocalStack = false; }, state).Build(false).Parameters["KeepLocalStack"]);
        Assert.False(Model(SetupAction.Remote, Server).Build(false).Parameters.ContainsKey("KeepLocalStack"));
    }

    [Fact]
    public void Generating_files_installs_nothing_extra()
    {
        var r = Model(SetupAction.Generate, m => { m.InfluxUrl = "https://influx.example.lan"; m.InfluxMajor = 1; }).Build(false);
        Assert.Equal(true, r.Parameters["GenerateOnly"]);
        Assert.DoesNotContain(r.Parameters.Keys, k => k is "Tray" or "FrameCapture" or "Local" or "Upgrade" or "InstallHWiNFO");
        Assert.Empty(r.Secrets);
    }

    [Fact]
    public void Pawnio_is_offered_with_lhm_and_can_be_declined()
    {
        var state = Snapshots.Sample(collector: "signed");
        Assert.Equal(true, Model(state: state, answers: m => m.Source = "lhm").Build(false).Parameters["InstallPawnIO"]);
        // The no is sent, so that the installer can record it and later upgrades do not ask again.
        Assert.Equal(false, Model(state: state, answers: m => { m.Source = "lhm"; m.InstallPawnIO = false; }).Build(false).Parameters["InstallPawnIO"]);
        Assert.False(Model(state: state).Build(false).Parameters.ContainsKey("InstallPawnIO"));
        Assert.False(Model(state: Snapshots.Sample(collector: "signed", change: d => d["settings"] = new JsonObject { ["pawnIODeclined"] = true })).InstallPawnIO);
    }

    [Theory]
    [InlineData("Upgrade", true, false)]
    [InlineData("Repair", true, false)]
    [InlineData("Local", true, true)]
    [InlineData("Upgrade", false, true)]
    public void A_recorded_no_to_pawnio_is_not_asked_again_by_an_upgrade(string action, bool declined, bool asked)
    {
        var state = Snapshots.Sample(installed: "local", source: "lhm", collector: "signed", change: d => d["settings"]!["pawnIODeclined"] = declined);
        var m = Model(Enum.Parse<SetupAction>(action), state: state);
        Assert.Equal(asked, m.Pages().Contains(WizardPage.Driver));
        Assert.Equal(asked, m.Build(false).Parameters.ContainsKey("InstallPawnIO"));
    }

    [Fact]
    public void Without_winget_nobody_said_no_to_pawnio()
    {
        var state = Snapshots.Sample(collector: "signed", change: d => d["pawnio"]!["winget"] = false);
        Assert.False(Model(state: state, answers: m => m.Source = "lhm").Build(false).Parameters.ContainsKey("InstallPawnIO"));
    }

    private static JsonElement Hwinfo(string found) => JsonSerializer.SerializeToElement(new { hwinfo = new { state = found, message = "m", winget = true, canStart = true } });

    [Fact]
    public void A_path_that_led_nowhere_is_not_sent_after_another_choice()
    {
        var m = Model(state: Snapshots.Sample(hwinfo: "missing"), answers: x => { x.HwinfoChoice = HwinfoChoice.Portable; x.HwinfoPath = @"C:\wrong"; });
        Assert.Equal(@"C:\wrong", m.StateRequest().Parameters["HWiNFOPath"]);
        m.UpdateHwinfo(Hwinfo("missing"));
        m.HwinfoChoice = HwinfoChoice.Install;
        Assert.False(m.Build(false).Parameters.ContainsKey("HWiNFOPath"));
        m.HwinfoChoice = HwinfoChoice.Myself;
        Assert.Empty(m.StateRequest().Parameters);
        m.UpdateHwinfo(Hwinfo("healthy"));
        Assert.False(m.Build(false).Parameters.ContainsKey("HWiNFOPath"));
    }

    [Fact]
    public void The_path_a_portable_copy_was_found_with_goes_to_the_installer()
    {
        var m = Model(state: Snapshots.Sample(hwinfo: "missing"), answers: x => { x.HwinfoChoice = HwinfoChoice.Portable; x.HwinfoPath = @" C:\hw "; });
        m.UpdateHwinfo(Hwinfo("not-running"));
        Assert.Equal(HwinfoChoice.Configure, m.HwinfoChoice);
        Assert.Equal(@"C:\hw", m.StateRequest().Parameters["HWiNFOPath"]);
        var p = m.Build(false).Parameters;
        Assert.Equal((@"C:\hw", (object)true), (p["HWiNFOPath"], p["ConfigureHWiNFO"]));
    }

    [Theory]
    [InlineData("Local", "healthy", true)]
    [InlineData("Local", "missing", false)]
    [InlineData("Generate", "healthy", false)]
    public void A_preview_is_offered_only_where_it_changes_nothing_and_can_work(string action, string hwinfo, bool offered) =>
        Assert.Equal(offered, Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(hwinfo: hwinfo)).CanPreview);

    [Theory]
    [InlineData("missing", "Install", "ConfigureHWiNFO InstallHWiNFO")]
    [InlineData("missing", "Myself", "")]
    [InlineData("not-running", "Configure", "ConfigureHWiNFO")]
    [InlineData("shm-disabled", "Configure", "")]
    [InlineData("healthy", "Install", "")]
    public void Hwinfo_is_touched_only_with_consent(string found, string choice, string sent) =>
        Assert.Equal(sent, string.Join(" ", Model(state: Snapshots.Sample(hwinfo: found), answers: m => m.HwinfoChoice = Enum.Parse<HwinfoChoice>(choice)).Build(false).Parameters.Keys.Where(k => k.Contains("HWiNFO"))));

    [Fact]
    public void The_older_install_is_replaced_or_kept()
    {
        Assert.Equal(true, Model(state: Snapshots.Sample(legacy: true)).Build(false).Parameters["MigrateLegacy"]);
        Assert.Equal(true, Model(state: Snapshots.Sample(legacy: true), answers: m => m.MigrateLegacy = false).Build(false).Parameters["KeepLegacy"]);
    }

    [Fact]
    public void Grafana_gets_a_token_or_an_account()
    {
        void Server(SetupModel m) { m.InfluxUrl = "https://i.example.lan"; m.InfluxMajor = 1; m.SendDashboard = true; m.GrafanaUrl = "https://grafana.example.lan"; m.GrafanaToken = m.GrafanaPassword = Sentinel; m.GrafanaUser = "wtfa"; }
        var token = Model(SetupAction.Remote, Server).GrafanaTest();
        Assert.Equal(["GrafanaToken"], token.Secrets.Keys);
        Assert.False(token.Parameters.ContainsKey("GrafanaCredential"));
        var account = Model(SetupAction.Remote, m => { Server(m); m.GrafanaUsesToken = false; }).Build(false);
        Assert.Equal("wtfa", account.Parameters["GrafanaCredential"]);
        Assert.Equal(["GrafanaPassword", "Password"], account.Secrets.Keys.Order());
        Assert.False(Model(SetupAction.Remote, m => { Server(m); m.SendDashboard = false; }).Build(false).Parameters.ContainsKey("GrafanaUrl"));
    }

    [Fact]
    public void An_emptied_dashboard_link_is_removed()
    {
        var m = Model(SetupAction.Change, state: Snapshots.Sample(installed: "remote"));
        m.DashboardLink = "";
        Assert.Equal("", m.Build(false).Parameters["DashboardLink"]);
        Assert.False(Model(SetupAction.Remote, x => { x.InfluxUrl = "https://i.example.lan"; x.InfluxMajor = 1; }).Build(false).Parameters.ContainsKey("DashboardLink"));
    }

    /// <summary>Every parameter the wizard can send is one the script lets through, and every secret too.</summary>
    [Fact]
    public void The_script_accepts_every_parameter_the_wizard_sends()
    {
        var script = File.ReadAllText(Path.Combine(Repository.Root, "src", "scripts", "Invoke-Setup.ps1"));
        SetupModel[] all =
        [
            Model(state: Snapshots.Sample(collector: "untrusted", hwinfo: "missing", legacy: true), answers: m => { m.TrustPackages = true; m.HwinfoChoice = HwinfoChoice.Install; m.GrafanaAnonymous = false; m.AdminPassword = "x"; }),
            Model(state: Snapshots.Sample(collector: "signed", legacy: true), answers: m => { m.Source = "lhm"; m.MigrateLegacy = false; }),
            Model(SetupAction.Remote, m => { m.InfluxMajor = 2; m.Token = "t"; m.SendDashboard = true; m.GrafanaToken = "t"; }, Snapshots.Sample(installed: "local")),
            Model(SetupAction.Remote, m => { m.InfluxMajor = 1; m.SendDashboard = true; m.GrafanaUsesToken = false; m.DashboardLink = "https://x"; }),
            Model(SetupAction.Change, state: Snapshots.Sample(installed: "remote")),
            Model(SetupAction.Repair, state: Snapshots.Sample(installed: "remote")),
            Model(SetupAction.Generate, m => { m.HwinfoChoice = HwinfoChoice.Portable; m.HwinfoPath = @"C:\hw"; }, Snapshots.Sample(hwinfo: "missing")),
            Model(state: Snapshots.Sample(hwinfo: "missing"), answers: m => { m.HwinfoChoice = HwinfoChoice.Portable; m.HwinfoPath = @"C:\hw"; }),
        ];
        var requests = all.Select(m => m.Build(false)).ToArray();
        foreach (var name in requests.SelectMany(r => r.Parameters.Keys.Concat(r.Secrets.Keys)).Distinct())
            Assert.Matches($@"\b{name}\b", script);
    }

    /// <summary>The console wizard and this one call everything the same, so the docs hold for both.</summary>
    [Fact]
    public void The_labels_are_those_of_the_console_wizard()
    {
        var console = File.ReadAllText(Path.Combine(Repository.Root, "src", "scripts", "Install-Wizard.ps1")).Replace("''", "'");
        var moving = Model(SetupAction.Remote, state: Snapshots.Sample(installed: "local"));
        var labels = moving.Actions.Select(a => Wording.Action(a).Title)
            // The console wizard does not ask this one: install.ps1 removes them unless -KeepLocalStack is given.
            .Concat(Wording.Options(moving).Where(o => o.Key != "RemoveLocalStack").Select(o => o.Title))
            .Concat(SetupModel.CaseDisplays.Select(c => Wording.CaseDisplay(c).Description))
            .Concat(SetupModel.AllDashboards.SelectMany(d => new[] { Wording.Dashboard(d).Title, Wording.Dashboard(d).Description })).Append(Wording.NoDashboard);
        Assert.All(labels, l => Assert.Contains(l, console));
    }

    // ---- dashboards
    [Theory]
    [InlineData("Local", "Canvas Full Phone Case")]
    [InlineData("Remote", "Canvas Full Phone AllPCs Case")]
    [InlineData("Generate", "Full AllPCs Case")]
    public void Only_dashboards_the_install_can_have_are_offered(string action, string offered) =>
        Assert.Equal(offered, string.Join(" ", SetupModel.AllDashboards.Where(Model(Enum.Parse<SetupAction>(action), state: Snapshots.Sample(collector: "signed")).Offers)));

    [Theory]
    [InlineData("", "None", "none: readings go to InfluxDB only", null)]
    [InlineData("Canvas,Full", "Canvas,Full", "Canvas overview, Full dashboard", "Canvas")]
    [InlineData("Phone,Full", "Full,Phone", "Full dashboard, Phone overview", "Full")]
    [InlineData("Phone", "Phone", "Phone overview", "Phone")]
    [InlineData("Case", "Case", "Case display (Wide)", null)]
    public void The_dashboards_that_are_ticked_are_sent_and_summed_up(string ticked, string sent, string summary, string? first)
    {
        var m = Model(state: Snapshots.Sample(collector: "signed"), answers: x => { foreach (var d in SetupModel.AllDashboards) x.SetMakes(d, ticked.Split(',').Contains(d)); });
        Assert.Equal(sent, m.Build(false).Parameters["Dashboards"]);
        Assert.Equal(ticked == "Case" ? "Wide" : "None", m.Build(false).Parameters["CaseDisplay"]);
        Assert.Contains(("Dashboards", summary), m.Summary());
        Assert.Equal(first, m.OpensFirst);
    }

    // ---- secrets
    [Fact]
    public void The_summary_never_shows_a_secret()
    {
        void Fill(SetupModel m)
        {
            m.InfluxUrl = "https://i.example.lan"; m.SendDashboard = true; m.GrafanaUrl = "https://g.example.lan"; m.GrafanaAnonymous = false;
            m.Password = m.Token = m.AdminPassword = m.AdminPasswordAgain = m.GrafanaToken = m.GrafanaPassword = Sentinel;
        }
        foreach (var action in (SetupAction[])[SetupAction.Local, SetupAction.Remote, SetupAction.Generate])
            foreach (var major in (int[])[1, 2, 3])
            {
                var m = Model(action, x => { Fill(x); x.InfluxMajor = major; });
                Assert.DoesNotContain(m.Summary(), r => (r.Name + r.Value).Contains(Sentinel));
            }
    }

    [Fact]
    public void Secrets_are_forgotten()
    {
        var m = Model(SetupAction.Remote, x => { x.InfluxMajor = 1; x.SendDashboard = true; x.Password = x.Token = x.AdminPassword = x.AdminPasswordAgain = x.GrafanaToken = x.GrafanaPassword = Sentinel; });
        m.ForgetSecrets();
        Assert.DoesNotContain(Sentinel, Encoding.UTF8.GetString(m.Build(false).ToUtf8Json()));
        Assert.Equal("", m.AdminPassword + m.AdminPasswordAgain + m.Token + m.GrafanaPassword);
    }
}

public class SetupProtocolTests
{
    [Fact]
    public void A_request_is_the_contracts_json()
    {
        var r = new SetupRequest("install") { Parameters = { ["Local"] = true, ["RetentionDays"] = 30, ["Database"] = "a\"b" } };
        r.Secrets["Password"] = "p\u00e4ss";
        using var d = JsonDocument.Parse(r.ToUtf8Json());
        Assert.Equal(1, d.RootElement.GetProperty("schema").GetInt32());
        Assert.Equal("install", d.RootElement.GetProperty("operation").GetString());
        Assert.True(d.RootElement.GetProperty("parameters").GetProperty("Local").GetBoolean());
        Assert.Equal(30, d.RootElement.GetProperty("parameters").GetProperty("RetentionDays").GetInt32());
        Assert.Equal("a\"b", d.RootElement.GetProperty("parameters").GetProperty("Database").GetString());
        Assert.Equal("p\u00e4ss", d.RootElement.GetProperty("secrets").GetProperty("Password").GetString());
    }

    [Theory]
    [InlineData("""{"type":"log","level":"warn","text":"careful"}""", "Warn", "careful")]
    [InlineData("""{"type":"log","level":"new","text":"x"}""", "Info", "x")]
    [InlineData("not json", "Info", "not json")]
    [InlineData("""{"type":"result","ok":"yes","exitCode":0}""", "Info", """{"type":"result","ok":"yes","exitCode":0}""")]
    [InlineData("""{"type":"result","ok":true}""", "Info", """{"type":"result","ok":true}""")]
    [InlineData("[1]", "Info", "[1]")]
    public void Log_lines_and_anything_else_are_shown(string line, string level, string text)
    {
        var (log, result) = SetupProtocol.Parse(line);
        Assert.Null(result);
        Assert.Equal((Enum.Parse<LogLevel>(level), text), (log!.Level, log.Text));
    }

    [Fact]
    public void The_result_ends_it()
    {
        var (log, r) = SetupProtocol.Parse("""{"type":"result","ok":false,"exitCode":4,"message":"no","data":{"outputDir":"C:\\x","n":1}}""");
        Assert.Null(log);
        Assert.Equal((false, 4, "no", @"C:\x"), (r!.Ok, r.ExitCode, r.Message, r.Text("outputDir")));
        Assert.Null(r.Text("n"));
        Assert.Null(SetupResult.Failed(1, "x").Text("any"));
    }

    [Fact]
    public void Steps_and_warnings_are_recognised()
    {
        Assert.Equal("Staging", new LogLine(LogLevel.Info, "==> Staging").Step);
        Assert.Null(new LogLine(LogLevel.Info, "    done").Step);
        Assert.Equal("WARNING: careful", new LogLine(LogLevel.Warn, "careful").Display);
    }

    [Fact]
    public void A_state_with_nothing_in_it_is_a_new_pc()
    {
        var s = new SetupState(default);
        Assert.Null(s.Installed);
        Assert.False(s.Hwinfo.Healthy);
        Assert.Equal(SetupAction.Local, new SetupModel(s).Action);
    }
}

internal static class Repository
{
    public static string Root { get; } = Find();

    private static string Find()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
            if (File.Exists(Path.Combine(d.FullName, "src", "install.ps1"))) return d.FullName;
        throw new DirectoryNotFoundException("The repository was not found above the tests.");
    }
}
