using Timer = System.Windows.Forms.Timer;

namespace Wtf.Tray;

/// <summary>The icon in the notification area, its menu, dialogs and timers, around a <see cref="TrayController"/>.</summary>
internal sealed class TrayApp : ApplicationContext, ITrayUi
{
    const string Product = "wintelefluxana";

    readonly TrayIcons icons;
    readonly TrayMenu menu;
    readonly NotifyIcon notify;
    readonly TrayController controller;
    readonly Timer regular = new() { Interval = (int)TrayController.Period.TotalMilliseconds };
    readonly Timer actions = new() { Interval = (int)TrayController.ActionPeriod.TotalMilliseconds };
    UpdateWindow? updateWindow;
    bool disposed;

    /// <summary>The tooltip as Windows has it now (tests).</summary>
    internal string Tooltip => notify.Text;

    /// <param name="visible">Whether the icon is really put in the notification area (not in tests).</param>
    public TrayApp(TrayPaths paths, ITrayPlatform platform, bool visible = true)
    {
        icons = new TrayIcons(Math.Max(16, SystemInformation.SmallIconSize.Width));
        menu = new TrayMenu(icons);
        notify = new NotifyIcon { Icon = icons[HealthState.Unknown], Text = $"{Product}: checking", ContextMenuStrip = menu.Strip };
        controller = new TrayController(paths, this, platform);
        menu.Chosen += command => Run(() => ExecuteAsync(command));
        menu.CrashChosen += crash => Run(() => controller.ExportCrashAsync(crash));
        menu.CrashesOpening += () => Run(controller.ListCrashesAsync, quietly: true);
        menu.Strip.Opening += (_, _) => Run(controller.MenuOpeningAsync, quietly: true);
        notify.DoubleClick += (_, _) => Run(() => ExecuteAsync(TrayCommand.OpenDashboard));
        notify.BalloonTipClicked += (_, _) => Run(controller.BalloonClickedAsync);
        regular.Tick += (_, _) => Run(controller.TickAsync, quietly: true);
        actions.Tick += (_, _) => Run(controller.CheckActionsAsync, quietly: true);
        controller.WaitingChanged += () => actions.Enabled = !disposed && controller.Waiting;
        notify.Visible = visible;
    }

    /// <summary>The first look, then the timer. What it waits for comes back through the message loop.</summary>
    public void Start() => Run(async () =>
    {
        try
        {
            await controller.StartAsync();
        }
        finally
        {
            regular.Enabled = !disposed;
        }
    }, quietly: true);

    Task ExecuteAsync(TrayCommand command)
    {
        switch (command)
        {
            case TrayCommand.FinishUpdate: return controller.FinishUpdateAsync();
            case TrayCommand.PauseOrResume: return controller.PauseOrResumeAsync();
            case TrayCommand.Benchmark: return controller.BenchmarkItemAsync();
            case TrayCommand.CancelBenchmark: return controller.CancelBenchmarkAsync();
            case TrayCommand.ChangeGame: return controller.ChangeGameAsync();
            case TrayCommand.ExportLast30Minutes: return controller.ExportLast30MinutesAsync();
            case TrayCommand.ExportCustomRange: return controller.ExportCustomRangeAsync();
            case TrayCommand.OpenExports: return controller.OpenExportsAsync();
            case TrayCommand.Update: return controller.UpdateItemAsync();
            case TrayCommand.Settings: return controller.OpenSettingsAsync();
            case TrayCommand.RescanHardware: return controller.RescanHardwareAsync();
            case TrayCommand.ShowGap: controller.ShowGap(); break;
            case TrayCommand.OpenDashboard: controller.OpenDashboard(); break;
            case TrayCommand.OpenCaseDisplay: controller.OpenCaseDisplay(); break;
            case TrayCommand.Exit: controller.Exit(); break;
        }

        return Task.CompletedTask;
    }

    /// <summary>An action from the menu says when it did not work; the timers try again (<paramref name="quietly"/>).</summary>
    async void Run(Func<Task> action, bool quietly = false)
    {
        try
        {
            await action();
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            if (!quietly && !disposed)
            {
                ((ITrayUi)this).Message($"That did not work: {ex.Message}", Severity.Warning);
            }
        }
    }

    // ---------------------------------------------------------------- ITrayUi

    void ITrayUi.Show(TrayView view)
    {
        if (disposed)
        {
            return;
        }

        menu.Show(view);
        if (notify.Icon != icons[view.Icon])
        {
            notify.Icon = icons[view.Icon];
        }

        if (notify.Text != view.Tooltip)
        {
            notify.Text = view.Tooltip;
        }
    }

    void ITrayUi.Balloon(int milliseconds, string title, string text, Severity severity)
    {
        if (!disposed)
        {
            notify.ShowBalloonTip(milliseconds, title, text, severity == Severity.Warning ? ToolTipIcon.Warning : ToolTipIcon.Info);
        }
    }

    void ITrayUi.ShowUpdate(UpdateView? view, bool toFront)
    {
        if (view is null || disposed)
        {
            updateWindow?.Dismiss();
            return;
        }

        if (updateWindow is not { } window)
        {
            window = updateWindow = new UpdateWindow();
            window.Chosen += () => Run(controller.UpdateActionAsync);
            window.LinkChosen += () => Run(controller.OpenReleasePageAsync);
            window.FormClosed += (_, _) =>
            {
                updateWindow = null;
                controller.UpdateWindowClosed();
            };
        }

        window.Show(view);
        if (toFront)
        {
            window.ToFront();
        }
    }

    void ITrayUi.Message(string text, Severity severity) =>
        MessageBox.Show(text, Product, MessageBoxButtons.OK, severity == Severity.Warning ? MessageBoxIcon.Warning : MessageBoxIcon.Information);

    bool ITrayUi.Ask(string text, bool yesNo) =>
        MessageBox.Show(text, Product, yesNo ? MessageBoxButtons.YesNo : MessageBoxButtons.OKCancel, MessageBoxIcon.Information) is DialogResult.OK or DialogResult.Yes;

    BenchmarkRequest? ITrayUi.AskBenchmark(BenchmarkDefaults defaults)
    {
        using var dialog = new BenchmarkDialog(defaults, RunningProgram.WithWindows(RunningProgram.All()))
        {
            Warn = Warn,
            Running = RunningProgram.All,
            StartAnyway = text => MessageBox.Show(text, Product, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.Yes,
        };
        return dialog.ShowDialog() == DialogResult.OK ? dialog.Request : null;
    }

    string? ITrayUi.AskGame(BenchmarkChoice choice)
    {
        using var dialog = new ChooseGameDialog(choice) { Warn = Warn };
        return dialog.ShowDialog() == DialogResult.OK ? dialog.App : null;
    }

    ExportRequest? ITrayUi.AskExport(ExportQuestion question)
    {
        using var dialog = new ExportDialog(question) { Warn = Warn };
        return dialog.ShowDialog() == DialogResult.OK ? dialog.Request : null;
    }

    void Warn(string text) => ((ITrayUi)this).Message(text, Severity.Warning);

    void ITrayUi.ShowCrashes(IReadOnlyList<CrashEvent> events)
    {
        if (!disposed)
        {
            menu.ShowCrashes(events);
        }
    }

    void ITrayUi.Exit() => ExitThread();

    protected override void Dispose(bool disposing)
    {
        if (disposing && !disposed)
        {
            disposed = true;
            regular.Dispose();
            actions.Dispose();
            controller.Dispose();
            updateWindow?.Dispose();
            notify.Visible = false;
            notify.Dispose();
            menu.Dispose();
            icons.Dispose();
        }

        base.Dispose(disposing);
    }
}
