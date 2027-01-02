using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>
/// Draws every page in its main variants to PNG files, for review: made-up answers, no engine, nothing on this PC read
/// or changed. Some are drawn once more in a small window and at another display scaling.
/// </summary>
internal static class Snapshots
{
    public static void Write(string folder)
    {
        Directory.CreateDirectory(folder);
        var number = 0;
        int other;
        void Shot(string name, SetupState state, SetupAction? start, Action<SetupModel>? answers, WizardPage page, Action<WizardForm>? then = null, Size? size = null, int dpi = 0)
        {
            using var form = new WizardForm(new SampleEngine(), @"C:\wintelefluxana", start, new SampleShell()) { StartPosition = FormStartPosition.Manual, Location = new Point(-20000, -20000), ShowInTaskbar = false };
            form.UseSample(state);
            answers?.Invoke(form.Model!);
            form.ShowPage(page);
            form.Show();
            if (dpi > 0) ChangeDpi(form, dpi);
            if (size is { } s) form.Size = s;
            form.ShowPage(page);
            then?.Invoke(form);
            Application.DoEvents();
            using var picture = WindowPicture.Of(form);
            picture.Save(Path.Combine(folder, $"{++number:00}-{name}.png"), ImageFormat.Png);
        }

        var fresh = Sample();
        var local = Sample(installed: "local", source: SetupModel.Lhm, anonymous: false, collector: "signed");
        var remote = Sample(installed: "remote", collector: "signed", grafanaToken: true);
        static void Server(SetupModel m) { m.InfluxUrl = "http://influx.example.lan:8086"; m.InfluxMajor = 1; }

        Shot("action-new", fresh, null, null, WizardPage.Action);
        Shot("action-new-not-elevated", Sample(elevated: false), null, null, WizardPage.Action);
        Shot("action-installed", local, null, null, WizardPage.Action);
        Shot("action-locked", Sample(elevated: false, locked: true), null, null, WizardPage.Action);
        Shot("action-conflict", Sample(conflict: "wintelefluxana 9.9.9 is installed, and this is the older 2.0.0. Nothing was changed. Use 9.9.9 or newer."), null, null, WizardPage.Action);
        Shot("action-damaged", Sample(app: "damaged"), null, null, WizardPage.Action);
        Shot("legacy", Sample(legacy: true), null, null, WizardPage.Legacy);
        Shot("influx", fresh, SetupAction.Remote, m => m.InfluxUrl = "", WizardPage.Influx);
        Shot("influx-problem", fresh, SetupAction.Remote, m => m.InfluxUrl = "influx", WizardPage.Influx, f => f.NextAsync().Wait(0));
        Shot("influx-version", fresh, SetupAction.Remote, m => { Server(m); m.AskInfluxVersion = true; }, WizardPage.Influx);
        Shot("influx-generate", fresh, SetupAction.Generate, Server, WizardPage.Influx);
        Shot("account-1", fresh, SetupAction.Remote, Server, WizardPage.Account);
        Shot("account-2", fresh, SetupAction.Remote, m => { m.InfluxUrl = "https://influx.example.lan:8086"; m.InfluxMajor = 2; }, WizardPage.Account);
        Shot("local-open", fresh, SetupAction.Local, null, WizardPage.Local);
        Shot("local-sign-in", fresh, SetupAction.Local, m => m.GrafanaAnonymous = false, WizardPage.Local);
        Shot("source-hwinfo", Sample(collector: "signed"), SetupAction.Local, null, WizardPage.Source);
        Shot("source-lhm", Sample(collector: "signed"), SetupAction.Local, m => m.Source = SetupModel.Lhm, WizardPage.Source);
        Shot("source-from-1x", Sample(installed: "remote", collector: "signed"), SetupAction.Upgrade, null, WizardPage.Source);
        Shot("trust", Sample(app: "untrusted", collector: "untrusted"), SetupAction.Local, null, WizardPage.Trust);
        Shot("trust-problem", Sample(app: "untrusted"), SetupAction.Local, null, WizardPage.Trust, f => f.NextAsync().Wait(0));
        Shot("driver", Sample(collector: "signed"), SetupAction.Local, m => m.Source = SetupModel.Lhm, WizardPage.Driver);
        Shot("hwinfo-missing", Sample(hwinfo: "missing"), SetupAction.Local, null, WizardPage.Hwinfo);
        Shot("hwinfo-portable", Sample(hwinfo: "missing"), SetupAction.Local, m => m.HwinfoChoice = HwinfoChoice.Portable, WizardPage.Hwinfo);
        Shot("hwinfo-closed", Sample(hwinfo: "not-running"), SetupAction.Local, null, WizardPage.Hwinfo);
        Shot("hwinfo-off", Sample(hwinfo: "shm-disabled"), SetupAction.Local, null, WizardPage.Hwinfo);
        Shot("options", fresh, SetupAction.Local, null, WizardPage.Options);
        Shot("options-no-tray", fresh, SetupAction.Local, m => m.SetTray(false), WizardPage.Options);
        Shot("options-lhm", local, SetupAction.Local, null, WizardPage.Options);
        Shot("options-move", local, SetupAction.Remote, Server, WizardPage.Options, f => f.CurrentLayout!.FocusField("RemoveLocalStack"));
        Shot("options-generate", fresh, SetupAction.Generate, null, WizardPage.Options);
        Shot("dashboards", Sample(collector: "signed"), SetupAction.Local, null, WizardPage.Dashboards);
        Shot("dashboards-case", Sample(collector: "signed"), SetupAction.Remote, m => { Server(m); m.SetMakes(SetupModel.Case, true); }, WizardPage.Dashboards);
        Shot("grafana-later", fresh, SetupAction.Remote, Server, WizardPage.Grafana);
        Shot("grafana-token", fresh, SetupAction.Remote, m => { Server(m); m.SendDashboard = true; }, WizardPage.Grafana);
        Shot("grafana-password", fresh, SetupAction.Remote, m => { Server(m); m.SendDashboard = true; m.GrafanaUsesToken = false; }, WizardPage.Grafana);
        Shot("grafana-saved-token", remote, SetupAction.Remote, m => m.SendDashboard = true, WizardPage.Grafana);
        Shot("pc-known", fresh, SetupAction.Remote, m => { Server(m); m.UsePcs(SamplePcs()); }, WizardPage.Pc);
        Shot("pc-name-taken", fresh, SetupAction.Remote, m => { Server(m); m.UsePcs(SamplePcs(taken: true)); }, WizardPage.Pc);
        Shot("pc-read-login", fresh, SetupAction.Remote, m => { Server(m); m.UsePcs(SamplePcs(readable: false)); }, WizardPage.Pc);
        Shot("summary-local", fresh, SetupAction.Local, null, WizardPage.Summary);
        Shot("summary-remote", fresh, SetupAction.Remote, m => { Server(m); m.Password = "x"; m.SendDashboard = true; m.GrafanaUrl = "https://grafana.example.lan"; m.GrafanaChecked = "Grafana 13.4.1: 'sa-wintelefluxana' may create dashboards."; }, WizardPage.Summary);
        Shot("summary-upgrade", remote, SetupAction.Upgrade, null, WizardPage.Summary);
        Shot("summary-development", Sample(app: "untrusted", collector: "untrusted", installed: "local"), SetupAction.Upgrade, m => m.TrustPackages = true, WizardPage.Summary);
        Shot("summary-no-preview", Sample(hwinfo: "missing"), SetupAction.Local, null, WizardPage.Summary);
        Shot("working", fresh, SetupAction.Local, null, WizardPage.Summary, f => _ = f.ApplyAsync(planOnly: false));
        Shot("working-other-installer", Sample(hwinfo: "missing"), SetupAction.Local, null, WizardPage.Summary, f => _ = f.ApplyAsync(planOnly: false));
        foreach (var (name, result, plan) in Results())
            Shot($"result-{name}", fresh, SetupAction.Local, null, WizardPage.Summary, f => { ((SampleEngine)f.Engine).Result = result; _ = f.ApplyAsync(plan); });

        var small = new Size(640, 480);
        // Another scaling than this screen has, so that these are not the same pictures again.
        using (var probe = new Control()) other = probe.DeviceDpi >= 144 ? 96 : 192;
        Shot("small-action", local, null, null, WizardPage.Action, size: small);
        Shot("small-options", fresh, SetupAction.Local, null, WizardPage.Options, size: small);
        Shot("small-result", fresh, SetupAction.Local, null, WizardPage.Summary, f => { ((SampleEngine)f.Engine).Result = Results()[0].Result; _ = f.ApplyAsync(false); }, size: small);
        Shot("scaled-action", local, null, null, WizardPage.Action, dpi: other);
        Shot("scaled-local", fresh, SetupAction.Local, m => m.GrafanaAnonymous = false, WizardPage.Local, dpi: other);
        Shot("scaled-working", fresh, SetupAction.Local, null, WizardPage.Summary, f => _ = f.ApplyAsync(planOnly: false), dpi: other);
    }

    private static (string Name, SetupResult Result, bool PlanOnly)[] Results() =>
    [
        ("done", new(true, 0, "wintelefluxana is set up, and new readings arrive in InfluxDB.", JsonSerializer.SerializeToElement(new { dashboardUrl = "http://localhost:3000/" })), false),
        ("unchecked", new(true, 10, "wintelefluxana is set up, but the readings could not be checked: the account may write to InfluxDB, not read. Look at the dashboard in Grafana.", default), false),
        ("plan", new(true, 0, "Nothing was changed. The log lists what setup would do, and names the generated files you can look at.", default), true),
        ("failed", SetupResult.Failed(4, "No new readings arrived in InfluxDB within 90 seconds. (rolled back to the previous state)"), false),
        ("other-window", new(false, 2, "Another wintelefluxana settings or setup window is open, and it runs from a folder this install has to replace. Close that window, then press Try again. Nothing was changed.",
            JsonSerializer.SerializeToElement(new { reason = "setup-window" })), false),
        ("stopped", SetupResult.Failed(SetupResult.StoppedByUser, "Setup was stopped before it was done."), false),
    ];

    /// <summary>What the script would say about a made-up PC.</summary>
    internal static SetupState Sample(string? installed = null, bool elevated = true, bool locked = false, string? conflict = null, bool legacy = false, string source = "", bool anonymous = true,
        string? app = null, string? collector = null, string hwinfo = "healthy", bool pawnio = false, bool grafanaToken = false, Action<JsonObject>? change = null)
    {
        var data = new JsonObject
        {
            ["version"] = "2.0.0",
            ["pcName"] = "GAMING-PC",
            ["elevated"] = elevated,
            ["needsAdministrator"] = locked,
            ["conflict"] = conflict is null ? null : new JsonObject { ["code"] = 7, ["message"] = conflict },
            ["frameCapture"] = false,
            ["localStack"] = installed == "local",
            ["grafanaExists"] = installed == "local",
            ["grafanaTokenSaved"] = grafanaToken,
            ["folders"] = new JsonObject { ["program"] = @"C:\Program Files\wintelefluxana", ["data"] = @"C:\ProgramData\wintelefluxana" },
            ["legacy"] = legacy,
            ["outputDir"] = @"C:\wintelefluxana\output",
            ["app"] = Package("app", app),
            ["collector"] = Package("collector", collector),
            ["pawnio"] = new JsonObject { ["installed"] = pawnio, ["winget"] = true },
            ["sourceNote"] = new JsonArray("Sensor source: LibreHardwareMonitor, without HWiNFO. It can show fewer sensors than HWiNFO, which is the default.",
                "Often missing: some CPU, GPU and memory temperatures, voltages and power readings. Game FPS and frame times come from Intel PresentMon, which is installed with it."),
            ["hwinfo"] = new JsonObject
            {
                ["state"] = hwinfo,
                ["message"] = hwinfo switch
                {
                    "not-running" => "HWiNFO 8.70 is installed but not running, so no sensor readings are being collected.",
                    "shm-disabled" => "HWiNFO 8.70 is running but Shared Memory Support is off. Turn it on in HWiNFO: Settings > Shared Memory Support (or close HWiNFO and let the installer change the setting).",
                    _ => "",
                },
                ["winget"] = true,
                ["canStart"] = true,
                ["changes"] = new JsonArray("Shared Memory Support (required: this is how readings reach Telegraf)", "Sensors-only mode (opens just the sensors window; less to load)"),
            },
            ["installed"] = installed is null ? null : new JsonObject { ["version"] = "1.15.0", ["mode"] = installed, ["installedAt"] = "2026-12-01" },
            ["settings"] = installed is null ? new JsonObject() : new JsonObject
            {
                ["retentionDays"] = 30, ["grafanaAnonymous"] = anonymous, ["grafanaLan"] = false, ["tray"] = true, ["caseDisplay"] = "Tall", ["dashboards"] = installed == "remote" ? "Canvas,Full,AllPCs,Case" : "Canvas,Full,Case", ["presentMon"] = true, ["sensorSource"] = source,
                ["influxUrl"] = installed == "remote" ? "https://influx.example.lan:8086" : null, ["influxVersion"] = "1", ["database"] = "pcmetrics", ["username"] = "telegraf",
                ["dashboardLink"] = installed == "remote" ? "https://grafana.example.lan/d/wintelefluxana-pc-gaming" : null, ["grafanaUrl"] = grafanaToken ? "https://grafana.example.lan" : null,
            },
        };
        change?.Invoke(data);
        return new SetupState(JsonSerializer.SerializeToElement(data));

        // damaged: files that are not the ones of its manifest; installed: a development build this PC has already.
        static JsonObject Package(string name, string? trust) => new()
        {
            ["package"] = trust is null ? null : $@"C:\wintelefluxana\{name}",
            ["trust"] = trust switch { "damaged" => null, "installed" => "untrusted", _ => trust },
            ["problem"] = trust == "damaged" ? $@"The {name} package in 'C:\wintelefluxana\{name}' was not accepted: {(name == "app" ? "wintelefluxana" : "Wtf.Collector")}.exe is not the file its manifest lists (SHA-256 differs)." : null,
            ["consent"] = trust == "untrusted",
        };
    }

    /// <summary>What the script would say about which PC this is: known after a reinstall, a name another PC has, or no login that can read.</summary>
    internal static JsonElement SamplePcs(bool taken = false, bool readable = true, bool ask = true, bool others = true, bool failed = false)
    {
        if (failed) readable = false;
        object Question(string title, string text, string? selected, string proposed, params (string Name, string About)[] pcs) => new
        {
            title, text, selected, proposed,
            options = pcs.Select(p => new { name = p.Name, label = $"Continue {p.Name}", description = p.About }).ToArray(),
            @new = new { label = "Use a name of its own", description = $"suggested: {proposed}. Windows' own PC name does not change" },
        };
        const string old = "last seen 3 days ago, AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090, Windows";
        var question = failed ? Question("The database could not be searched", "The look-up of the PCs it knows failed (timeout reached). So nobody can tell whether it knows this PC from before, or whether another PC has this name: then the data of both would mix.", null, "GAMING-PC")
            : !readable || !ask ? null : taken
            ? Question("The name is taken", "Another PC already stores its data as GAMING-PC. Two PCs with one name would mix their data.", null, "GAMING-PC-7f3a", ("GAMING-PC", "last seen now, AMD Ryzen 7 5800X; Radeon RX 6800, Windows"))
            : Question("This PC is known", "This PC's hardware is in the database as TEST-OLD-PC. Continuing adds to its history.", "TEST-OLD-PC", "GAMING-PC-7f3a", ("TEST-OLD-PC", old));
        var choose = !readable || !others ? null : Question("Continue which PC?", "From now on this PC's data goes on under that name. What it recorded until now stays under its present name; nothing is moved.", null, "GAMING-PC-7f3a",
            ("TEST-OLD-PC", old), ("TEST-DECK", "last seen 2 hours ago, AMD Custom APU 0405, Linux"));
        return JsonSerializer.SerializeToElement(new { @checked = readable, present = "GAMING-PC", action = question is null ? "keep" : "ask", reason = "", name = "GAMING-PC", message = "", question, choose });
    }

    internal sealed class SampleShell : WizardShell
    {
        public override bool IsElevated => true;
        public override string? Continue(string setupFolder, SetupAction? action) => "";
        public override string? RestartElevated(string setupFolder, SetupAction action) => "";
        public override bool Confirm(IWin32Window owner, string heading, string text, string yes, string no) => true;
        public override void Open(string target) { }
        public override bool Copy(string text) => true;
        public override void BlockShutdown(IntPtr window, bool on) { }
    }

    /// <summary>Writes a short made-up log and then ends with <see cref="Result"/>, or never when there is none.</summary>
    internal sealed class SampleEngine : ISetupEngine
    {
        public SetupResult? Result { get; set; }

        public Task<SetupResult> RunAsync(SetupRequest request, Action<LogLine> log, CancellationToken cancel)
        {
            log(new(LogLevel.Info, "==> Preflight (wintelefluxana 2.0.0)"));
            log(new(LogLevel.Ok, "    HWiNFO 8.70 publishes fresh readings through shared memory (422 readings, updated 1 s ago)"));
            log(new(LogLevel.Warn, "HWiNFO64 does not appear to start with Windows. Enable HWiNFO Settings > \"Auto Start\" so metrics resume after a reboot."));
            log(new(LogLevel.Info, "==> Staging (nothing running is touched yet)"));
            log(new(LogLevel.Ok, "    Telegraf 1.40.4: SHA-256 verified, signed by InfluxData"));
            if (Result is not { } result)
            {
                var stopped = new TaskCompletionSource<SetupResult>();
                cancel.Register(() => stopped.TrySetResult(SetupResult.Failed(SetupResult.StoppedByUser, "Setup was stopped before it was done.")));
                return stopped.Task;
            }
            if (result.Ok) foreach (var l in (string[])["==> Done", @"    Telegraf:   C:\Program Files\wintelefluxana\telegraf (service 'wintelefluxana-telegraf')", "    Grafana:    http://localhost:3000  (no sign-in needed; to change settings sign in as admin)"]) log(new(LogLevel.Info, l));
            else log(new(LogLevel.Error, "ERROR: " + result.Message));
            return Task.FromResult(result);
        }
    }

    /// <summary>What Windows sends when a window moves to a screen with another scaling.</summary>
    internal static void ChangeDpi(Form form, int dpi)
    {
        const int wmDpiChanged = 0x02E0;
        var scale = dpi / (double)form.DeviceDpi;
        var r = new[] { form.Left, form.Top, form.Left + (int)(form.Width * scale), form.Top + (int)(form.Height * scale) };
        var p = Marshal.AllocHGlobal(16);
        try { Marshal.Copy(r, 0, p, 4); SendMessage(form.Handle, wmDpiChanged, dpi | (dpi << 16), p); }
        finally { Marshal.FreeHGlobal(p); }
    }

    [DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern IntPtr SendMessage(IntPtr window, int message, nint wide, IntPtr low);
}
