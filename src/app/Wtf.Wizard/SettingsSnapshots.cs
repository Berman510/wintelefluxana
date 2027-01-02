using System.Drawing.Imaging;
using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>Draws the settings window in its main variants to PNG files, for review: made-up installs, nothing on this PC read or changed.</summary>
internal static class SettingsSnapshots
{
    public static void Write(string folder)
    {
        Directory.CreateDirectory(folder);
        var number = 0;
        void Shot(string name, SetupState state, SettingsTab tab, Action<SettingsModel>? answers = null, Action<SettingsForm>? then = null, Size? size = null, int dpi = 0)
        {
            using var form = new SettingsForm(new Snapshots.SampleEngine { Result = new(true, 0, "done", default) }, @"C:\wintelefluxana", new Snapshots.SampleShell()) { StartPosition = FormStartPosition.Manual, Location = new Point(-20000, -20000), ShowInTaskbar = false };
            form.Use(state);
            form.Show();
            if (dpi > 0) Snapshots.ChangeDpi(form, dpi);
            if (size is { } s) form.Size = new Size(s.Width.Px(form.DeviceDpi), s.Height.Px(form.DeviceDpi));
            if (form.Model is { } m)
            {
                answers?.Invoke(m);
                form.ShowSettings();
                form.Tabs!.SelectedIndex = (int)tab;
            }
            then?.Invoke(form);
            Application.DoEvents();
            using var picture = WindowPicture.Of(form);
            picture.Save(Path.Combine(folder, $"{++number:00}-{name}.png"), ImageFormat.Png);
        }

        SetupState Remote(string source = SetupModel.Hwinfo, string hwinfo = "healthy", string? app = null, bool token = true, bool localStack = false, bool catalog = true, string startup = "on") =>
            Snapshots.Sample(installed: "remote", source: source, collector: "signed", app: app, hwinfo: hwinfo, grafanaToken: token, change: d =>
            {
                d["localStack"] = localStack;
                d["trayStartup"] = startup;
                if (!catalog || source.Length == 0) return;
                d["catalog"] = SampleCatalog.Catalog();
                d["choices"] = SampleCatalog.Off(notCollected: [SampleCatalog.Id("cpu", "Core 3 VID"), .. Enumerable.Range(1, 60).Select(i => SampleCatalog.Id("other", $"Probe {i}"))], hiddenSensors: [SampleCatalog.Id("gpu0", "GPU Fan1")], hiddenPanels: ["p104", "p304"]);
            });
        static void Find(SettingsForm f, string list, string words) => ((ChoiceView)f.Field(list).Parent!).Search.Text = words;
        static void Open(SettingsForm f, string list, int group) => ((ChoiceTree)f.Field(list)).Nodes[group].Expand();
        SetupState Local(bool anonymous = true) => Snapshots.Sample(installed: "local", source: SetupModel.Hwinfo, collector: "signed", anonymous: anonymous);

        Shot("general", Remote(), SettingsTab.General);
        Shot("general-changed", Remote(), SettingsTab.General, m => m.Edited.DiskBuffer = true);
        Shot("general-startup-disabled", Remote(startup: "disabled"), SettingsTab.General);
        Shot("general-no-tray", Remote(), SettingsTab.General, m => m.Edited.SetTray(false));
        Shot("sensors", Remote(), SettingsTab.Sensors);
        Shot("sensors-open", Remote(), SettingsTab.Sensors, null, f => Open(f, "Choices", 0));
        Shot("sensors-search", Remote(), SettingsTab.Sensors, null, f => Find(f, "Choices", "temperature gpu"));
        Shot("sensors-none", Remote(), SettingsTab.Sensors, m => m.Choices!.Collected.SetShown(false));
        Shot("sensors-not-listed", Remote(catalog: false), SettingsTab.Sensors);
        Shot("sensors-to-lhm", Remote(), SettingsTab.Sensors, m => m.Edited.Source = SetupModel.Lhm);
        Shot("sensors-1x", Remote(source: ""), SettingsTab.Sensors);
        Shot("sensors-1x-to-2", Remote(source: ""), SettingsTab.Sensors, m => m.Edited.Source = SetupModel.Hwinfo);
        Shot("sensors-hwinfo-closed", Remote(hwinfo: "not-running"), SettingsTab.Sensors);
        Shot("sensors-hwinfo-missing", Remote(hwinfo: "missing"), SettingsTab.Sensors, m => { m.Edited.HwinfoChoice = HwinfoChoice.Portable; m.Edited.DiskBuffer = true; });
        Shot("dashboard-panels", Remote(), SettingsTab.Dashboard, null, f => { Open(f, "HiddenPanels", 0); Open(f, "HiddenPanels", 1); });
        Shot("dashboard-panels-empty", Remote(), SettingsTab.Dashboard, null, f => Open(f, "HiddenPanels", 6));
        Shot("dashboard-sensors", Remote(token: false), SettingsTab.Dashboard, null, f => { ((RadioButton)f.Field("ShowSensors")).Checked = true; Open(f, "HiddenSensors", 0); });
        Shot("dashboard-sensors-not-collected", Remote(), SettingsTab.Dashboard, null, f => { ((RadioButton)f.Field("ShowSensors")).Checked = true; Open(f, "HiddenSensors", 13); });
        Shot("dashboard-changed", Remote(), SettingsTab.Dashboard, m => { m.Edited.SetMakes(SetupModel.Phone, true); m.Edited.SetMakes(SetupModel.Case, false); m.Edited.SetMakes(SetupModel.AllPCs, false); });
        Shot("dashboard-none", Local(), SettingsTab.Dashboard, m => { foreach (var d in SetupModel.AllDashboards) m.Edited.SetMakes(d, false); });
        Shot("dashboard-1x", Remote(source: ""), SettingsTab.Dashboard);
        Shot("database", Remote(), SettingsTab.Database);
        Shot("database-2", Remote(localStack: true), SettingsTab.Database, m => m.Edited.InfluxMajor = 2);
        Shot("database-tested", Remote(), SettingsTab.Database, null, f => { ((Snapshots.SampleEngine)f.Engine).Result = new(true, 0, "InfluxDB 1.8.10 answers at https://influx.example.lan:8086", default); f.Press("TestInflux"); });
        Shot("database-local", Local(), SettingsTab.Database);
        Shot("database-continue-pc", Remote(), SettingsTab.Database, m => { m.Edited.UsePcs(Snapshots.SamplePcs(ask: false), choose: true); m.Edited.PcAnswer = SetupModel.PcNew; }, f => f.FocusField(nameof(SetupModel.PcName)));
        Shot("database-read-login", Remote(), SettingsTab.Database, m => m.Edited.UsePcs(Snapshots.SamplePcs(readable: false), choose: true), f => f.FocusField("ContinuePc"));
        Shot("grafana", Remote(), SettingsTab.Grafana);
        Shot("grafana-off", Remote(token: false), SettingsTab.Grafana);
        Shot("grafana-password", Remote(token: false), SettingsTab.Grafana, m => { m.Edited.SendDashboard = true; m.Edited.GrafanaUrl = "https://grafana.example.lan"; m.Edited.GrafanaUsesToken = false; });
        Shot("grafana-refused", Remote(), SettingsTab.Grafana, null, f => { ((Snapshots.SampleEngine)f.Engine).Result = SetupResult.Failed(2, "Grafana at https://grafana.example.lan did not accept the token."); f.Press("TestGrafana"); });
        Shot("grafana-local", Local(), SettingsTab.Grafana);
        Shot("grafana-local-new-password", Snapshots.Sample(installed: "local", source: SetupModel.Hwinfo, collector: "signed", change: d => d["grafanaExists"] = false), SettingsTab.Grafana, m => m.Edited.GrafanaAnonymous = false);
        Shot("about", Remote(), SettingsTab.About);
        Shot("administrators-only", Snapshots.Sample(elevated: false, locked: true), SettingsTab.General);
        Shot("not-installed", Snapshots.Sample(), SettingsTab.General);
        Shot("damaged", Snapshots.Sample(installed: "remote", app: "damaged"), SettingsTab.General);
        Shot("working", Remote(), SettingsTab.General, m => m.Edited.DiskBuffer = true, f => { ((Snapshots.SampleEngine)f.Engine).Result = null; _ = f.ApplyAsync(close: false); });
        Shot("applied", Remote(), SettingsTab.General, m => m.Edited.DiskBuffer = true, f =>
            { ((Snapshots.SampleEngine)f.Engine).Result = new(true, 0, "wintelefluxana is set up, and new readings arrive in InfluxDB.", default); _ = f.ApplyAsync(close: false); });
        Shot("failed", Remote(), SettingsTab.General, m => m.Edited.DiskBuffer = true, f =>
            { ((Snapshots.SampleEngine)f.Engine).Result = SetupResult.Failed(4, "No new readings arrived in InfluxDB within 90 seconds. (rolled back to the previous state)"); _ = f.ApplyAsync(close: false); });

        foreach (var dpi in (int[])[96, 144, 192])
        {
            // What fits on a 1366x768 screen at 100 %, a laptop at 150 % and a 4K screen at 200 %.
            Shot($"scaled-{dpi * 100 / 96}-sensors", Remote(), SettingsTab.Sensors, m => m.Edited.Source = SetupModel.Lhm, dpi: dpi);
            Shot($"scaled-{dpi * 100 / 96}-sensors-open", Remote(), SettingsTab.Sensors, null, f => Open(f, "Choices", 0), dpi: dpi);
            Shot($"scaled-{dpi * 100 / 96}-dashboard", Remote(), SettingsTab.Dashboard, null, f => Open(f, "HiddenPanels", 1), dpi: dpi);
            Shot($"scaled-{dpi * 100 / 96}-grafana", Remote(), SettingsTab.Grafana, dpi: dpi);
        }
        using (var list = new MetricsForm(SampleCatalog.Metrics()) { StartPosition = FormStartPosition.Manual, Location = new(-20000, -20000) })
        {
            list.Show();
            list.Search.Text = "gpu 0 temp";
            Application.DoEvents();
            using var picture = WindowPicture.Of(list);
            picture.Save(Path.Combine(folder, $"{++number:00}-metrics.png"), ImageFormat.Png);
            Snapshots.ChangeDpi(list, 192);
            Application.DoEvents();
            using var scaled = WindowPicture.Of(list);
            scaled.Save(Path.Combine(folder, $"{++number:00}-metrics-scaled-200.png"), ImageFormat.Png);
        }
        Shot("small-general", Remote(), SettingsTab.General, size: new Size(480, 380));
        Shot("small-sensors", Remote(), SettingsTab.Sensors, size: new Size(480, 380));
        Shot("small-dashboard", Remote(), SettingsTab.Dashboard, size: new Size(480, 380));
        Shot("small-database", Remote(), SettingsTab.Database, m => m.Edited.InfluxUrl = "influx", size: new Size(480, 380));
    }
}
