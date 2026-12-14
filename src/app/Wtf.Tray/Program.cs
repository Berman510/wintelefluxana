namespace Wtf.Tray;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        ApplicationConfiguration.Initialize();
        using var context = new TrayApplicationContext();
        Application.Run(context);
    }
}

/// <summary>
/// Phase 1 skeleton: the tray's shape (icon, menu, clean exit) without collection yet. The
/// collector runs separately until the app wires them together (2.0 plan phase 1).
/// </summary>
internal sealed class TrayApplicationContext : ApplicationContext
{
    private readonly NotifyIcon _trayIcon;

    public TrayApplicationContext()
    {
        _trayIcon = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "wintelefluxana (2.0 skeleton)",
            Visible = true,
        };

        var status = new ToolStripMenuItem("2.0 skeleton - not collecting yet") { Enabled = false };
        var menu = new ContextMenuStrip();
        menu.Items.Add(status);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Exit", null, (_, _) => ExitThread());
        _trayIcon.ContextMenuStrip = menu;
    }

    protected override void ExitThreadCore()
    {
        _trayIcon.Visible = false;
        _trayIcon.Dispose();
        base.ExitThreadCore();
    }
}