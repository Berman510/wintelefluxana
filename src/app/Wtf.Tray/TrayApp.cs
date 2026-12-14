using Wtf.Branding;

namespace Wtf.Tray;

/// <summary>
/// The 2.0 tray: the 1.x tray (Start-Tray.ps1) as a branded notification-area icon with the same
/// menu — dashboard, pause/resume, benchmarks, diagnostics export, settings. As a 2.0 design
/// prototype the actions are not wired to collection yet; each explains that rather than pretending.
/// </summary>
internal sealed class TrayApplicationContext : ApplicationContext
{
    private readonly NotifyIcon _trayIcon;

    public TrayApplicationContext()
    {
        _trayIcon = new NotifyIcon
        {
            Icon = Brand.CreateIcon(32),
            Text = "wintelefluxana 2.0 (prototype)",
            Visible = true,
        };

        var menu = new ContextMenuStrip { Font = new Font("Segoe UI", 9f) };

        var status = new ToolStripMenuItem("wintelefluxana — 2.0 prototype, not collecting")
        {
            Enabled = false,
            Font = new Font("Segoe UI", 9f, FontStyle.Bold),
        };
        menu.Items.Add(status);
        menu.Items.Add(new ToolStripSeparator());

        menu.Items.Add(Item("Open dashboard", Prototype("Open dashboard")));
        menu.Items.Add(Item("Pause collection...", Prototype("Pause collection")));
        menu.Items.Add(Item("Start benchmark...", Prototype("Start a benchmark")));

        var export = new ToolStripMenuItem("Export diagnostics");
        export.DropDownItems.Add(Item("Last 30 minutes...", Prototype("Export the last 30 minutes")));
        export.DropDownItems.Add(Item("Around a crash", Prototype("Export around a crash")));
        export.DropDownItems.Add(Item("Custom range...", Prototype("Export a custom range")));
        export.DropDownItems.Add(new ToolStripSeparator());
        export.DropDownItems.Add(Item("Open exports folder", Prototype("Open the exports folder")));
        menu.Items.Add(export);

        menu.Items.Add(Item("Settings...", Prototype("Open settings")));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(Item("Exit", (_, _) => ExitThread()));

        _trayIcon.ContextMenuStrip = menu;
        _trayIcon.DoubleClick += (_, _) => NotWiredYet("Open dashboard");
    }

    private static ToolStripMenuItem Item(string text, EventHandler onClick)
    {
        var item = new ToolStripMenuItem(text);
        item.Click += onClick;
        return item;
    }

    private static EventHandler Prototype(string what) => (_, _) => NotWiredYet(what);

    private static void NotWiredYet(string what) => MessageBox.Show(
        $"\"{what}\" is not wired up yet.\n\nThis is the 2.0 design prototype: the tray's shape and menu, not the collector. " +
        "The 1.x tray (Start-Tray.ps1) still does these for real.",
        "wintelefluxana 2.0 prototype",
        MessageBoxButtons.OK,
        MessageBoxIcon.Information);

    protected override void ExitThreadCore()
    {
        _trayIcon.Visible = false;
        _trayIcon.Dispose();
        base.ExitThreadCore();
    }
}