using System.Text;
using System.Text.Json;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>What the settings window sends for what was changed, what it keeps to itself, and what it does not let through.</summary>
public sealed class SettingsModelTests
{
    private const string Sentinel = "S3ntinel-Secret-42";

    private static SettingsModel Remote(Action<SetupModel>? change = null, string source = SetupModel.Hwinfo, string influx = "1", string hwinfo = "healthy", bool token = true,
        Action<System.Text.Json.Nodes.JsonObject>? pc = null, string? app = null, string? collector = "signed")
    {
        var m = new SettingsModel(Snapshots.Sample(installed: "remote", source: source, app: app, collector: collector, hwinfo: hwinfo, grafanaToken: token, change: d =>
        {
            d["settings"]!["influxVersion"] = influx;
            if (influx == "2") d["settings"]!["organization"] = "home";
            pc?.Invoke(d);
        }));
        change?.Invoke(m.Edited);
        return m;
    }

    private static SettingsModel Local(Action<SetupModel>? change = null, bool anonymous = true, bool grafana = true)
    {
        var m = new SettingsModel(Snapshots.Sample(installed: "local", source: SetupModel.Hwinfo, collector: "signed", anonymous: anonymous, change: d => d["grafanaExists"] = grafana));
        change?.Invoke(m.Edited);
        return m;
    }

    private static string Sent(SettingsModel m)
    {
        var r = m.Request();
        return string.Join(" ", r.Parameters.Select(p => $"{p.Key}={p.Value}").Concat(r.Secrets.Keys.Order().Select(k => $"({k})")));
    }

    // ---- what is sent
    [Fact]
    public void Nothing_changed_is_nothing_to_apply()
    {
        SettingsModel[] all =
        [
            Remote(), Remote(source: ""), Remote(source: SetupModel.Lhm), Remote(influx: "2"), Remote(influx: "3"), Remote(token: false), Remote(hwinfo: "missing"), Remote(app: "untrusted", collector: "untrusted"),
            Remote(pc: d => d["legacy"] = true), Remote(pc: d => d["settings"]!["username"] = null), Local(), Local(anonymous: false), Local(anonymous: true, grafana: false),
        ];
        Assert.All(all, m => { Assert.False(m.HasChanges, Sent(m)); Assert.Null(m.Problem); });
    }

    public static TheoryData<string, string, string> Changes => new()
    {
        // what is changed, on which install, what is sent besides Upgrade
        { "Tray", "remote", "Tray=False" },
        { "TrayAllUsers", "remote", "TrayAllUsers=True" },
        { "StayPaused", "remote", "ResumeAfterRestart=True" },
        { "DiskBuffer", "local", "DiskBuffer=True" },
        { "FrameCapture", "remote", "FrameCapture=True" },
        { "PresentMon", "remote", "PresentMon=False" },
        { "CaseLayout", "local", "CaseDisplay=Small" },
        { "NoCase", "local", "CaseDisplay=None Dashboards=Canvas,Full" },
        { "Phone", "remote", "Dashboards=Canvas,Full,Phone,AllPCs,Case" },
        { "NoDashboard", "remote", "CaseDisplay=None Dashboards=None" },
        { "FirstDashboard", "local", "FirstDashboard=Full" },
        { "Database", "remote", "Database=games" },
        { "Username", "remote", "InfluxUrl=https://influx.example.lan:8086 InfluxVersion=1 Username=reader (Password)" },
        { "Password", "remote", "InfluxUrl=https://influx.example.lan:8086 InfluxVersion=1 (Password)" },
        { "RetentionDays", "local", "RetentionDays=7" },
        { "GrafanaLan", "local", "GrafanaLan=True" },
        { "GrafanaAnonymous", "local", "GrafanaAnonymous=False" },
        { "GrafanaDatasource", "remote", "GrafanaDatasource=Other" },
        { "GrafanaToken", "remote", "GrafanaUrl=https://grafana.example.lan (GrafanaToken)" },
        { "DashboardLink", "remote", "DashboardLink=" },
    };

    [Theory]
    [MemberData(nameof(Changes))]
    public void Only_what_changed_is_sent(string setting, string mode, string sent)
    {
        void Change(SetupModel m)
        {
            switch (setting)
            {
                case "Tray": m.SetTray(false); break;
                case "TrayAllUsers": m.SetTrayAllUsers(true); break;
                case "StayPaused": m.StayPaused = false; break;
                case "DiskBuffer": m.DiskBuffer = true; break;
                case "FrameCapture": m.FrameCapture = true; break;
                case "PresentMon": m.PresentMon = false; break;
                case "CaseLayout": m.CaseLayout = "Small"; break;
                case "NoCase": m.SetMakes(SetupModel.Case, false); break;
                case "Phone": m.SetMakes(SetupModel.Phone, true); break;
                case "NoDashboard": foreach (var d in SetupModel.AllDashboards) m.SetMakes(d, false); break;
                case "FirstDashboard": m.FirstDashboard = SetupModel.FullDashboard; break;
                case "Database": m.Database = "games"; break;
                case "Username": m.Username = "reader"; m.Password = Sentinel; break;
                case "Password": m.Password = Sentinel; break;
                case "RetentionDays": m.RetentionDays = "7"; break;
                case "GrafanaLan": m.GrafanaLan = true; break;
                case "GrafanaAnonymous": m.GrafanaAnonymous = false; break;
                case "GrafanaDatasource": m.GrafanaDatasource = "Other"; break;
                case "GrafanaToken": m.GrafanaToken = Sentinel; break;
                case "DashboardLink": m.DashboardLink = ""; break;
                default: throw new ArgumentException(setting);
            }
        }
        var s = mode == "local" ? Local(Change) : Remote(Change);
        Assert.Equal($"{sent} Upgrade=True".Split(' ').Order(), Sent(s).Split(' ').Order());
        Assert.True(s.HasChanges);
        Assert.Null(s.Problem);
        Assert.Equal("install", s.Request().Operation);
    }

    [Fact]
    public void Unticking_says_what_happens_to_the_dashboard()
    {
        Assert.Equal("", Remote().UntickedNote);
        Assert.StartsWith("Case display: removed from Grafana when you apply. One that you edited there stays", Remote(m => m.SetMakes(SetupModel.Case, false)).UntickedNote);
        Assert.Equal("All PCs: no longer updated from this PC. It stays in Grafana, since other PCs may use it.", Remote(m => m.SetMakes(SetupModel.AllPCs, false)).UntickedNote);
        Assert.Contains("delete in Grafana yourself", Remote(m => m.SetMakes(SetupModel.Case, false), token: false).UntickedNote);
    }

    [Fact]
    public void Changed_back_is_not_changed()
    {
        var m = Remote(x => { x.DiskBuffer = true; x.InfluxUrl = "https://other.example.lan"; });
        Assert.True(m.HasChanges);
        m.Edited.DiskBuffer = false;
        m.Edited.InfluxUrl = " https://influx.example.lan:8086 ";
        Assert.False(m.HasChanges);
    }

    [Fact]
    public void The_script_accepts_every_parameter_the_settings_send()
    {
        var script = File.ReadAllText(Path.Combine(Repository.Root, "src", "scripts", "Invoke-Setup.ps1"));
        SettingsModel[] all = [Remote(m => m.SendDashboard = false), Remote(m => m.Source = SetupModel.Lhm), Remote(m => { m.InfluxMajor = 2; m.Organization = "o"; m.Token = "t"; })];
        foreach (var m in all) m.DashboardUpdate = "Keep";
        var choices = Remote(m => m.TrayStartup = false, pc: d => { d["catalog"] = SampleCatalog.Catalog(); d["choices"] = SampleCatalog.Off(); });
        // Another sensor in each: one that is not collected cannot be hidden.
        foreach (var (list, i) in new[] { choices.Choices!.Collected, choices.Choices.ShownSensors, choices.Choices.ShownPanels }.Select((l, i) => (l, i))) list.Toggle([list.Groups[0].Items[i]]);
        Assert.Superset(new HashSet<string> { "ExcludeSensor", "HideSensor", "HidePanel", "TrayStartup" }, choices.Request().Parameters.Keys.ToHashSet());
        var requests = all.Append(choices).Select(m => m.Request()).Append(Remote(m => m.GrafanaDatasource = "x").Edited.GrafanaTest()).ToArray();
        foreach (var name in requests.SelectMany(r => r.Parameters.Keys.Concat(r.Secrets.Keys)).Distinct()) Assert.Matches($@"\b{name}\b", script);
        Assert.Contains(requests, r => r.Parameters.ContainsKey("ForgetGrafanaToken"));
        Assert.Contains(requests, r => r.Parameters.ContainsKey("SavedGrafanaToken"));
    }

    // ---- passwords and tokens
    [Fact]
    public void An_empty_password_field_keeps_the_saved_one_and_is_never_sent_as_empty()
    {
        foreach (var influx in (string[])["1", "2", "3"]) Assert.Empty(Remote(m => m.DiskBuffer = true, influx: influx).Request().Secrets);
        // The same address in another spelling: the installer uses the saved one.
        var same = Remote(m => m.InfluxUrl = "https://INFLUX.example.lan:8086/");
        Assert.Empty(same.Request().Secrets);
        Assert.Null(same.Problem);
    }

    /// <summary>The installer stops when the saved password is for another server, so that has to get an answer of its own.</summary>
    [Fact]
    public void The_saved_password_never_goes_to_another_server()
    {
        var other = Remote(m => m.InfluxUrl = "https://other.example.lan:8086").Request();
        Assert.Equal("", other.Secrets["Password"]);
        Assert.Equal("https://other.example.lan:8086", other.Parameters["InfluxUrl"]);
        // Another port or path can be another server, and http sends it unencrypted.
        foreach (var url in (string[])["https://influx.example.lan:8087", "https://influx.example.lan:8086/influx", "http://influx.example.lan:8086"])
            Assert.Equal("", Remote(m => m.InfluxUrl = url).Request().Secrets["Password"]);
        var token = Remote(m => m.InfluxUrl = "https://other.example.lan:8086", influx: "2");
        Assert.Equal((SettingsTab.Database, nameof(SetupModel.Token)), (token.Problem!.Value.Tab, token.Problem.Value.Problem.Field));
        var version = Remote(m => { m.InfluxMajor = 2; m.Organization = "home"; });
        Assert.Equal(nameof(SetupModel.Token), version.Problem!.Value.Problem.Field);
    }

    [Fact]
    public void Another_user_needs_a_password_of_its_own()
    {
        var m = Remote(x => x.Username = "reader");
        Assert.Equal(nameof(SetupModel.Password), m.Problem!.Value.Problem.Field);
        m.Edited.Password = Sentinel;
        Assert.Null(m.Problem);
        Assert.Null(Remote(x => x.Username = "").Problem);
    }

    [Fact]
    public void A_recorded_server_without_a_user_shows_none() => Assert.Equal("", Remote(pc: d => d["settings"]!["username"] = null).Edited.Username);

    [Fact]
    public void The_saved_grafana_token_is_used_only_for_its_own_address()
    {
        var same = Remote(m => m.GrafanaDatasource = "Other");
        Assert.True(same.GrafanaChanged);
        Assert.Null(same.Problem);
        Assert.Equal(true, same.Edited.GrafanaTest().Parameters["SavedGrafanaToken"]);
        Assert.Empty(same.Edited.GrafanaTest().Secrets);
        var other = Remote(m => m.GrafanaUrl = "https://other.example.lan");
        Assert.Equal((SettingsTab.Grafana, nameof(SetupModel.GrafanaToken)), (other.Problem!.Value.Tab, other.Problem.Value.Problem.Field));
        Assert.False(other.Edited.GrafanaTest().Parameters.ContainsKey("SavedGrafanaToken"));
        other.Edited.GrafanaToken = Sentinel;
        Assert.Null(other.Problem);
    }

    [Fact]
    public void Not_sending_the_dashboard_any_more_deletes_the_token_and_sends_no_address()
    {
        var m = Remote(x => { x.SendDashboard = false; x.GrafanaToken = Sentinel; });
        Assert.Equal("ForgetGrafanaToken=True Upgrade=True", Sent(m));
        Assert.False(m.GrafanaChanged);
        Assert.False(Remote(token: false).Edited.SendDashboard);
    }

    [Fact]
    public void A_grafana_password_goes_with_its_user_and_address()
    {
        var m = Remote(x => { x.SendDashboard = true; x.GrafanaUrl = "https://grafana.example.lan"; x.GrafanaUsesToken = false; x.GrafanaUser = "editor"; x.GrafanaPassword = Sentinel; }, token: false);
        Assert.Equal("GrafanaCredential=editor GrafanaUrl=https://grafana.example.lan Upgrade=True (GrafanaPassword)", Sent(m));
        Assert.True(m.GrafanaChanged);
    }

    [Fact]
    public void Nothing_that_describes_a_request_shows_a_secret()
    {
        var m = Remote(x => { x.Password = x.GrafanaToken = Sentinel; });
        Assert.DoesNotContain(Sentinel, m.Request() + Sent(m) + m.ApplyNote + m.Problem);
        m.Edited.ForgetSecrets();
        Assert.DoesNotContain(Sentinel, Encoding.UTF8.GetString(m.Request().ToUtf8Json()));
        Assert.False(m.HasChanges);
    }

    // ---- the sensor source
    [Fact]
    public void An_install_of_1x_stays_on_its_plugin_until_another_source_is_chosen()
    {
        var m = Remote(source: "");
        Assert.Equal("", m.Edited.Source);
        m.Edited.DiskBuffer = true;
        Assert.DoesNotContain("SensorSource", Sent(m));
        m.Edited.Source = SetupModel.Hwinfo;
        Assert.Contains("SensorSource=hwinfo", Sent(m));
        Assert.NotNull(Remote(source: "", collector: null).WhyNot(nameof(SetupModel.Source)));
        Assert.Null(m.WhyNot(nameof(SetupModel.Source)));
    }

    [Fact]
    public void The_driver_is_offered_when_switching_and_not_installed_unasked()
    {
        var to = Remote(m => m.Source = SetupModel.Lhm);
        Assert.Contains("InstallPawnIO=True", Sent(to));
        to.Edited.InstallPawnIO = false;
        Assert.Contains("InstallPawnIO=False", Sent(to));      // a no is recorded
        var on = Remote(m => m.DiskBuffer = true, source: SetupModel.Lhm);
        Assert.DoesNotContain("PawnIO", Sent(on));
        on.Edited.InstallPawnIO = true;
        Assert.Contains("InstallPawnIO=True", Sent(on));
    }

    [Fact]
    public void What_does_not_apply_says_why()
    {
        var m = Remote();
        Assert.Contains("2.0 collector", m.WhyNot(nameof(SetupModel.WireView)));
        Assert.Null(m.WhyNot(nameof(SetupModel.PresentMon)));
        Assert.Null(Remote(source: "").WhyNot(nameof(SetupModel.WireView)));
        m.Edited.Source = SetupModel.Lhm;
        Assert.Null(m.WhyNot(nameof(SetupModel.PresentMon)));
        Assert.Contains("WinGet", Remote(source: SetupModel.Lhm, pc: d => d["pawnio"]!["winget"] = false).WhyNot(nameof(SetupModel.InstallPawnIO)));
        Assert.NotNull(Remote(token: false).WhyNot(nameof(SettingsModel.DashboardUpdate)));
        Assert.Null(Local().WhyNot(nameof(SettingsModel.DashboardUpdate)));
    }

    // ---- HWiNFO
    [Fact]
    public void Nothing_is_applied_while_hwinfo_cannot_be_read_unless_setup_can_help()
    {
        Assert.Equal(nameof(SetupModel.HwinfoChoice), Remote(m => m.DiskBuffer = true, hwinfo: "shm-disabled").Problem!.Value.Problem.Field);
        var closed = Remote(m => m.DiskBuffer = true, hwinfo: "not-running");
        Assert.Null(closed.Problem);
        Assert.Contains("ConfigureHWiNFO=True", Sent(closed));
        closed.Edited.HwinfoChoice = HwinfoChoice.Myself;
        Assert.Equal((SettingsTab.Sensors, nameof(SetupModel.HwinfoChoice)), (closed.Problem!.Value.Tab, closed.Problem.Value.Problem.Field));
        var portable = Remote(m => { m.DiskBuffer = true; m.HwinfoChoice = HwinfoChoice.Portable; }, hwinfo: "missing");
        Assert.Equal(nameof(SetupModel.HwinfoPath), portable.Problem!.Value.Problem.Field);
        portable.Edited.HwinfoPath = @"D:\tools\HWiNFO64.exe";
        Assert.Contains("Look again", portable.Problem!.Value.Problem.Message);
        portable.Edited.UpdateHwinfo(JsonSerializer.SerializeToElement(new { hwinfo = new { state = "healthy" } }));
        Assert.Null(portable.Problem);
        Assert.Contains(@"HWiNFOPath=D:\tools\HWiNFO64.exe", Sent(portable));
        // Moving to the other source is the way out.
        Assert.Null(Remote(m => m.Source = SetupModel.Lhm, hwinfo: "missing").Problem);
    }

    // ---- the rest
    [Fact]
    public void Wrong_answers_are_found_on_their_tab()
    {
        static (SettingsTab, string) At(SettingsModel m) => (m.Problem!.Value.Tab, m.Problem.Value.Problem.Field);
        Assert.Equal((SettingsTab.Database, nameof(SetupModel.InfluxUrl)), At(Remote(m => m.InfluxUrl = "influx")));
        Assert.Equal((SettingsTab.Database, nameof(SetupModel.Database)), At(Remote(m => m.Database = " ")));
        Assert.Equal((SettingsTab.Grafana, nameof(SetupModel.GrafanaUrl)), At(Remote(m => m.GrafanaUrl = "grafana")));
        Assert.Equal((SettingsTab.Grafana, nameof(SetupModel.GrafanaDatasource)), At(Remote(m => { m.SendDashboard = false; m.GrafanaDatasource = ""; })));
        Assert.Equal((SettingsTab.Grafana, nameof(SetupModel.DashboardLink)), At(Remote(m => m.DashboardLink = "here")));
        Assert.Equal((SettingsTab.Grafana, nameof(SetupModel.AdminPassword)), At(Local(m => m.GrafanaAnonymous = false, grafana: false)));
    }

    [Fact]
    public void What_to_do_with_an_edited_dashboard_is_sent_only_when_it_is_not_the_default()
    {
        var m = Local();
        m.DashboardUpdate = "Replace";
        Assert.Equal("DashboardUpdate=Replace Upgrade=True", Sent(m));
        var none = Remote(token: false);
        none.DashboardUpdate = "Replace";
        Assert.False(none.HasChanges);
    }

    [Fact]
    public void An_older_install_beside_this_one_stays_as_it_is() => Assert.Contains("KeepLegacy=True", Sent(Remote(m => m.DiskBuffer = true, pc: d => d["legacy"] = true)));

    [Fact]
    public void Development_builds_are_allowed_only_with_a_yes()
    {
        var m = Remote(x => x.DiskBuffer = true, app: "untrusted", collector: "untrusted");
        Assert.DoesNotContain("AllowUntrusted", Sent(m));
        var agreed = m.Request(trustPackages: true).Parameters;
        Assert.True(agreed.ContainsKey("AllowUntrustedApp") && agreed.ContainsKey("AllowUntrustedCollector"));
        Assert.DoesNotContain("AllowUntrusted", Sent(m));      // the yes held for that request
    }

    [Fact]
    public void Applying_says_what_it_does()
    {
        Assert.Contains("restarts briefly", Remote().ApplyNote);
        Assert.Contains("upgrades version 1.15.0 to 2.0.0", Remote().ApplyNote);
        Assert.DoesNotContain("upgrades", Remote(pc: d => d["installed"]!["version"] = "2.0.0").ApplyNote);
    }

    [Fact]
    public void The_version_a_server_says_is_taken_over()
    {
        static SetupResult Says(int major) => new(true, 0, "", JsonSerializer.SerializeToElement(new { major }));
        var m = Remote();
        Assert.False(m.FoundInflux(Says(1)));
        Assert.True(m.FoundInflux(Says(2)));
        Assert.Equal(2, m.Edited.InfluxMajor);
        Assert.False(m.FoundInflux(SetupResult.Failed(3, "no")));
        Assert.False(m.FoundInflux(new(true, 0, "", default)));
    }
}
