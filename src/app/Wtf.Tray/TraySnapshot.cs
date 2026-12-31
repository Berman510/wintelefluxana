using System.Drawing.Imaging;
using Wtf.Branding;

namespace Wtf.Tray;

/// <summary><c>tray --snapshot &lt;folder&gt;</c>: the icons, the menu in its main states and the dialogs as PNG files, made from
/// invented data. For looking at a change; it reads nothing of this PC and starts nothing.</summary>
internal static class TraySnapshot
{
    static readonly DateTimeOffset Now = new(2026, 12, 10, 9, 15, 0, TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026, 12, 10, 9, 15, 0)));

    static readonly TraySettings Installed = new() { Version = "2.0.0", DashboardUrl = "http://127.0.0.1:3000/d/example", CaseDisplayUrl = "http://127.0.0.1:3000/d/example-case", SensorSource = "hwinfo" };

    static readonly TrayModel Healthy = new() { Settings = Installed, Health = Health("hwinfo", "ok") };

    static readonly BenchmarkChoice Recorded = new("20261210-090000-time-spy", "Time Spy", "SomeTest",
        [new("SomeTest", 18432, 162.4, 113.5), new("SomeLauncher", 2790, 93, 30), new("Tom's Overlay & Clock", 1210, 121, 10)]);

    /// <summary>The menu's states, by file name.</summary>
    internal static IReadOnlyDictionary<string, TrayModel> Menus { get; } = new Dictionary<string, TrayModel>
    {
        ["menu-starting"] = new() { Settings = Installed },
        ["menu-healthy"] = Healthy,
        ["menu-hwinfo-closed"] = Healthy with { Health = Health("hwinfo", "failed") },
        ["menu-game-misnamed"] = Healthy with { Health = Health("hwinfo", "ok", "restart HWiNFO: it records SomeGame's frames as powershell") },
        ["menu-lhm-without-pawnio"] = WithoutPawnIo(),
        ["menu-paused"] = Healthy with
        {
            Health = TrayHealth.Evaluate(new HealthInput([], "Stopped", Now) { Pause = new CollectionPause(Now.AddHours(-3), true, false) }),
        },
        ["menu-pausing"] = Healthy with { CollectionAction = new CollectionAction(Pause: true) },
        ["menu-service-missing"] = Healthy with { Health = TrayHealth.Evaluate(new HealthInput([], TrayHealth.ServiceMissing, Now)), ServiceInstalled = false },
        ["menu-benchmark-running"] = Healthy with { Benchmark = new BenchmarkState(new RunningBenchmark("1", "Built-in benchmark, RT & DLSS", Now.AddSeconds(-83)), false, null) },
        ["menu-benchmark-cut-short"] = Healthy with { Benchmark = new BenchmarkState(new RunningBenchmark("1", "Built-in benchmark", Now.AddDays(-1)), true, null) },
        ["menu-benchmark-countdown"] = Healthy with { BenchmarkAction = new BenchmarkAction(true, Now.AddSeconds(-3), 10) },
        ["menu-benchmark-other-game"] = Healthy with { Benchmark = new BenchmarkState(null, false, "completed: Time Spy") { Choice = Recorded } },
        ["menu-update"] = Healthy with { NewVersion = "2.1.0" },
        ["menu-updating"] = Healthy with { NewVersion = "2.1.0", Updating = "2.1.0" },
        ["menu-finish-update"] = Healthy with { Pending = new PendingSetup("2.1.0", @"C:\example", @"C:\example\msi\Open-Setup.ps1") },
        ["menu-remote-without-link"] = Healthy with { Settings = Installed with { DashboardUrl = null, CaseDisplayUrl = null, Remote = true }, Exporting = true },
        ["menu-settings-unreadable"] = new() { SettingsError = "Could not find file 'C:\\example\\tray\\tray.json'." },
    };

    /// <summary>The update window's states, by file name.</summary>
    internal static IReadOnlyDictionary<string, UpdateView> Updates { get; } = new Dictionary<string, UpdateView>
    {
        ["update-checking"] = UpdateView.Checking("2.0.0"),
        ["update-current"] = UpdateView.Current("2.0.0", "2.0.0"),
        ["update-available"] = UpdateView.Available("2.0.0", "2.1.0"),
        ["update-asking"] = UpdateView.Asking("2.0.0", "2.1.0"),
        ["update-not-started"] = UpdateView.Available("2.0.0", "2.1.0", @"The update was not started: C:\example can be changed by EXAMPLE\user. Install the new version from its release page."),
        ["update-not-set-up"] = UpdateView.Pending("2.0.0", new PendingSetup("2.1.0", @"C:\example", @"C:\example\msi\Open-Setup.ps1")),
        ["update-check-failed"] = UpdateView.CheckFailed("2.0.0", "There was no answer from GitHub."),
        ["update-downloading"] = UpdateView.Of("2.1.0", new UpdateProgress(UpdatePhase.Downloading, 42)),
        ["update-checking-download"] = UpdateView.Of("2.1.0", new UpdateProgress(UpdatePhase.Checking)),
        ["update-installing"] = UpdateView.Of("2.1.0", new UpdateProgress(UpdatePhase.Installing)),
        ["update-restart"] = UpdateView.Of("2.1.0", new UpdateResult(UpdateEnd.RestartWanted, "2.0.0", PackageInPlace: true)),
        ["update-failed"] = UpdateView.Of("2.1.0", new UpdateResult(UpdateEnd.Failed, "2.0.0", PackageInPlace: false, "The downloaded package has no valid signature.")),
        ["update-not-finished"] = UpdateView.Of("2.1.0", new UpdateResult(UpdateEnd.Failed, "2.0.0", PackageInPlace: true, "Setup could not be started: Access is denied.")),
    };

    public static void Save(string folder)
    {
        Directory.CreateDirectory(folder);
        void Write(string name, Bitmap picture)
        {
            using (picture)
            {
                picture.Save(Path.Combine(folder, $"{name}.png"), ImageFormat.Png);
            }
        }

        Write("icons", Icons());
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        foreach (var (name, model) in Menus)
        {
            menu.Show(TrayView.Of(model, Now));
            Write(name, Picture(menu.Strip));
        }

        menu.ShowCrashes([
            CrashEvent.From(new LoggedEvent("nvlddmkm", 153, 2, Now.LocalDateTime.AddMinutes(-42), "")),
            CrashEvent.From(new LoggedEvent("Application Error", 1000, 2, Now.LocalDateTime.AddHours(-2), "SomeGame.exe")),
            CrashEvent.From(new LoggedEvent("Microsoft-Windows-Kernel-Power", 41, 1, Now.LocalDateTime.AddHours(-9), "")),
        ]);
        var export = menu.Strip.Items.OfType<ToolStripMenuItem>().Single(i => i.DropDownItems.Count > 0);
        Write("menu-export", Picture(export.DropDown));
        Write("menu-export-crash", Picture(export.DropDownItems.OfType<ToolStripMenuItem>().Single(i => i.DropDownItems.Count > 0).DropDown));

        foreach (var (name, view) in Updates)
        {
            Write(name, Picture(() => new UpdateWindow(), w => ((UpdateWindow)w).Show(view)));
        }

        Write("dialog-benchmark", Picture(() => new BenchmarkDialog(new BenchmarkDefaults("Benchmark", "", 60, 10), ["SomeGame"])));
        Write("dialog-benchmark-last-game", Picture(() => new BenchmarkDialog(new BenchmarkDefaults("Benchmark", "SomeGame", 60, 10), ["SomeGame"])));
        Write("dialog-benchmark-game", Picture(() => new ChooseGameDialog(Recorded)));
        Write("dialog-benchmark-game-other", Picture(() => new ChooseGameDialog(Recorded), d => Check(d, "SomeLauncher")));
        Write("dialog-export", Picture(() => new ExportDialog(new ExportQuestion("Export the last 30 minutes", ExportRequest.Last30Minutes, "30 minutes ago", "now"))));
        Write("dialog-export-not-a-time", Picture(() => new ExportDialog(new ExportQuestion("Export diagnostics", ExportRequest.Custom, "sometime last week", "now"))));
    }

    static TrayModel WithoutPawnIo()
    {
        var settings = Installed with { SensorSource = "lhm", MissingReadings = ["CPU temperature", "CPU power", "fan speeds from the motherboard"] };
        return Healthy with { Settings = settings, Health = Health("lhm", "ok"), Gap = SensorGap.Find(settings, pawnIoInstalled: false) };
    }

    static TrayHealth Health(string source, string state, string frameProblem = "")
    {
        var records = new[] { 20, 10, 0 }.SelectMany(ago =>
        {
            var time = Now.ToUnixTimeSeconds() - ago;
            return new[]
            {
                new StatusRecord("wtf_collector_health", time, new Dictionary<string, string> { ["source"] = source },
                    new Dictionary<string, double> { ["readings"] = 422, ["written"] = state == "ok" ? 422 : 0 }, new Dictionary<string, string> { ["state"] = state }),
                new StatusRecord("internal_write", time, new Dictionary<string, string> { ["output"] = "influxdb" },
                    new Dictionary<string, double> { ["metrics_written"] = 10000 - ago, ["metrics_dropped"] = 0, ["errors"] = 0, ["buffer_size"] = 0, ["buffer_limit"] = 1000 }, new Dictionary<string, string>()),
            };
        });
        return TrayHealth.Evaluate(new HealthInput([.. records], TrayHealth.ServiceRunning, Now) { SensorSource = source, FrameProblem = frameProblem });
    }

    /// <summary>Every state, at the sizes Windows uses, on a dark and a light taskbar; four times as large.</summary>
    static Bitmap Icons()
    {
        int[] sizes = [16, 20, 24, 32];
        var states = Enum.GetValues<HealthState>();
        const int zoom = 4, cell = 36 * zoom;
        var picture = new Bitmap(states.Length * cell, 2 * sizes.Length * cell);
        using var g = Graphics.FromImage(picture);
        g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.NearestNeighbor;
        g.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.Half;
        g.Clear(Color.FromArgb(32, 32, 32));
        g.FillRectangle(Brushes.Gainsboro, 0, sizes.Length * cell, picture.Width, sizes.Length * cell);
        for (var y = 0; y < 2 * sizes.Length; y++)
        {
            var size = sizes[y % sizes.Length];
            for (var x = 0; x < states.Length; x++)
            {
                using var icon = TrayIcons.Draw(states[x], size);
                g.DrawImage(icon, (x * cell) + (2 * zoom), (y * cell) + (2 * zoom), size * zoom, size * zoom);
            }
        }

        return picture;
    }

    static Bitmap Picture(ToolStripDropDown menu)
    {
        menu.CreateControl();
        menu.PerformLayout();
        menu.Size = menu.GetPreferredSize(Size.Empty);
        var picture = new Bitmap(menu.Width, menu.Height);
        menu.DrawToBitmap(picture, new Rectangle(Point.Empty, menu.Size));
        return picture;
    }

    static void Check(Control parent, string text)
    {
        foreach (Control c in parent.Controls)
        {
            if (c is RadioButton button && button.Text == text)
            {
                button.Checked = true;
            }

            Check(c, text);
        }
    }

    /// <summary>A dialog, laid out by Windows far outside the screen.</summary>
    static Bitmap Picture(Func<Form> create, Action<Form>? change = null)
    {
        using var dialog = create();
        dialog.ShowInTaskbar = false;
        dialog.StartPosition = FormStartPosition.Manual;
        dialog.Location = new Point(-32000, -32000);
        dialog.Show();
        change?.Invoke(dialog);
        Application.DoEvents();
        var picture = WindowPicture.Of(dialog);
        dialog.Hide();
        return picture;
    }
}
