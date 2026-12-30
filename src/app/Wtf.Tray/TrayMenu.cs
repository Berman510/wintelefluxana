using System.Globalization;

namespace Wtf.Tray;

/// <summary>What a menu item does.</summary>
internal enum TrayCommand
{
    ShowGap,
    FinishUpdate,
    OpenDashboard,
    OpenCaseDisplay,
    PauseOrResume,
    Benchmark,
    CancelBenchmark,
    ChangeGame,
    ExportLast30Minutes,
    ExportCustomRange,
    OpenExports,
    Update,
    Settings,
    RescanHardware,
    Exit,
}

/// <summary>The menu. It only shows a <see cref="TrayView"/> and says what was chosen.</summary>
internal sealed class TrayMenu : IDisposable
{
    readonly TrayIcons icons;
    readonly Font bold;
    readonly ToolStripMenuItem title, collector, sensors, influx, gap, finish, dashboard, caseDisplay, pause, benchmark, cancelBenchmark, changeGame, export, crashes, update;

    public TrayMenu(TrayIcons icons)
    {
        this.icons = icons;
        title = Line("wintelefluxana");
        title.Font = bold = new Font(title.Font, FontStyle.Bold);
        collector = Line("Collector: checking...");
        sensors = Line("HWiNFO: checking...");
        influx = Line("InfluxDB: checking...");
        gap = Item("Not measured", TrayCommand.ShowGap);
        finish = Item("Finish the update...", TrayCommand.FinishUpdate);
        Separator(Strip.Items);
        dashboard = Item("Open dashboard", TrayCommand.OpenDashboard);
        caseDisplay = Item("Open case display", TrayCommand.OpenCaseDisplay);
        Separator(Strip.Items);
        pause = Item("Pause collection...", TrayCommand.PauseOrResume);
        benchmark = Item("Start benchmark...", TrayCommand.Benchmark);
        cancelBenchmark = Item("Cancel benchmark (kept, marked aborted)...", TrayCommand.CancelBenchmark);
        changeGame = Item("Change the game of the last benchmark...", TrayCommand.ChangeGame);
        export = new ToolStripMenuItem("Export diagnostics");
        Strip.Items.Add(export);
        Item("Last 30 minutes...", TrayCommand.ExportLast30Minutes, export);
        crashes = new ToolStripMenuItem("Around a crash");
        export.DropDownItems.Add(crashes);
        crashes.DropDownItems.Add(new ToolStripMenuItem("(reading the event log)") { Enabled = false });
        crashes.DropDownOpening += (_, _) => CrashesOpening?.Invoke();
        Item("Custom range...", TrayCommand.ExportCustomRange, export);
        Separator(export.DropDownItems);
        Item("Open exports folder", TrayCommand.OpenExports, export);
        Separator(Strip.Items);
        update = Item("Check for updates", TrayCommand.Update);
        Item("Settings...", TrayCommand.Settings);
        Item("Rescan hardware...", TrayCommand.RescanHardware);
        Separator(Strip.Items);
        Item("Exit", TrayCommand.Exit);
        gap.Visible = finish.Visible = caseDisplay.Visible = cancelBenchmark.Visible = changeGame.Visible = false;
    }

    public ContextMenuStrip Strip { get; } = new() { Renderer = new ColourRenderer() };

    public event Action<TrayCommand>? Chosen;

    public event Action<CrashEvent>? CrashChosen;

    public event Action? CrashesOpening;

    public void Show(TrayView v)
    {
        Set(title, v.Title);
        Show(collector, v.Collector);
        Show(sensors, v.Sensors);
        Show(influx, v.InfluxDb);
        Show(gap, v.Gap);
        Show(finish, v.Finish);
        Show(dashboard, v.Dashboard);
        Show(caseDisplay, v.CaseDisplay);
        Show(pause, v.Pause);
        Show(benchmark, v.Benchmark);
        Show(cancelBenchmark, v.CancelBenchmark);
        Show(changeGame, v.ChangeGame);
        Show(export, v.Export);
        Show(update, v.Update);
    }

    public void ShowCrashes(IReadOnlyList<CrashEvent> events)
    {
        var old = crashes.DropDownItems.Cast<ToolStripItem>().ToList();
        if (events.Count == 0)
        {
            crashes.DropDownItems.Add(new ToolStripMenuItem($"No crash events in the last {CrashEvent.Hours} hours") { Enabled = false });
        }

        foreach (var e in events)
        {
            var item = new ToolStripMenuItem(Escape(string.Create(CultureInfo.CurrentCulture, $"{e.Time:ddd HH:mm}  {e.What} ({e.Detail})...")));
            item.Click += (_, _) => CrashChosen?.Invoke(e);
            crashes.DropDownItems.Add(item);
        }

        // The new ones first: an open menu that is empty for a moment closes.
        foreach (var item in old)
        {
            crashes.DropDownItems.Remove(item);
            item.Dispose();
        }
    }

    /// <summary>Draws the dots in their colours: Windows Forms greys the image of an item that cannot be chosen, and the lines with
    /// a dot cannot.</summary>
    sealed class ColourRenderer : ToolStripProfessionalRenderer
    {
        protected override void OnRenderItemImage(ToolStripItemImageRenderEventArgs e)
        {
            if (e.Image is { } image)
            {
                e.Graphics.DrawImage(image, e.ImageRectangle);
            }
        }
    }

    public void Dispose()
    {
        Strip.Dispose();
        bold.Dispose();
    }

    void Show(ToolStripMenuItem item, TrayLine line)
    {
        Set(item, line.Text);
        var dot = line.Dot is { } state ? icons.DotOf(state) : null;
        if (item.Image != dot)
        {
            item.Image = dot;
        }
    }

    static void Show(ToolStripMenuItem item, TrayItem shown)
    {
        Set(item, shown.Text);
        item.Enabled = shown.Enabled;
        item.Visible = shown.Visible;
    }

    static void Set(ToolStripMenuItem item, string text)
    {
        var escaped = Escape(text);
        if (item.Text != escaped)
        {
            item.Text = escaped;
        }
    }

    // A single & is an underline in a menu: a benchmark's name keeps its own.
    static string Escape(string text) => text.Replace("&", "&&", StringComparison.Ordinal);

    ToolStripMenuItem Line(string text)
    {
        var item = new ToolStripMenuItem(text) { Enabled = false };
        Strip.Items.Add(item);
        return item;
    }

    ToolStripMenuItem Item(string text, TrayCommand command, ToolStripMenuItem? parent = null)
    {
        var item = new ToolStripMenuItem(text);
        item.Click += (_, _) => Chosen?.Invoke(command);
        (parent?.DropDownItems ?? Strip.Items).Add(item);
        return item;
    }

    static void Separator(ToolStripItemCollection items) => items.Add(new ToolStripSeparator());
}
