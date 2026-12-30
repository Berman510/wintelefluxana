using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Wtf.Wizard;

/// <summary>What the wizard and the settings window ask of Windows besides their own window. Tests replace it.</summary>
/// <param name="caption">The title of the questions.</param>
internal class WizardShell(string caption = "wintelefluxana setup")
{
    public virtual bool IsElevated => Environment.IsPrivilegedProcess;

    /// <summary>Starts the wizard again with administrator rights. Null when it runs; else why not (empty: the person said no).</summary>
    public virtual string? RestartElevated(string setupFolder, SetupAction action) => Elevation.Restart(setupFolder, action);

    /// <summary>Starts the other window (<see cref="SetupAction.Change"/>: the settings; else setup) with the rights this one has.
    /// Null when it runs; else why not.</summary>
    public virtual string? Continue(string setupFolder, SetupAction? action) => Elevation.Continue(setupFolder, action);

    /// <summary>A question whose safe answer (<paramref name="no"/>) is preselected, and is also what Esc means.</summary>
    public virtual bool Confirm(IWin32Window owner, string heading, string text, string yes, string no)
    {
        var agree = new TaskDialogButton(yes);
        var stay = new TaskDialogButton(no);
        var page = new TaskDialogPage { Caption = caption, Heading = heading, Text = text, Icon = TaskDialogIcon.Warning, Buttons = { agree, stay }, DefaultButton = stay, AllowCancel = true };
        return TaskDialog.ShowDialog(owner, page) == agree;
    }

    public bool ConfirmOpenGrafana(IWin32Window owner) => Confirm(owner, "Open Grafana to your network without signing in?",
        "Anyone who can reach this PC on your network can then open Grafana without a password and read everything that is collected, also with queries of their own. They cannot change anything.",
        "Open it without signing in", "Require signing in");

    /// <summary>What closing the window in the middle of an install means.</summary>
    public bool ConfirmStop(IWin32Window owner) => Confirm(owner, "Setup is still working. Stop it?",
        "Stopping ends the installer in the middle of its work, and it cannot put things back by itself then. Run setup again afterwards to complete it.",
        "Stop setup", "Keep going");

    /// <summary>Opens a web address or a folder through the desktop, so a browser does not inherit setup's administrator rights.</summary>
    public virtual void Open(string target)
    {
        var web = Uri.TryCreate(target, UriKind.Absolute, out var u) && u.Scheme is "http" or "https";
        if (!web && !Directory.Exists(target)) return;
        var info = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe")) { UseShellExecute = false };
        info.ArgumentList.Add(web ? u!.AbsoluteUri : Path.GetFullPath(target));
        try { using var p = Process.Start(info); } catch (Win32Exception) { /* nothing to open it with */ }
    }

    /// <summary>False when another program holds the clipboard.</summary>
    public virtual bool Copy(string text)
    {
        try { Clipboard.SetText(text); return true; } catch (ExternalException) { return false; }
    }

    /// <summary>Has Windows name setup, and wait, when the PC is shut down in the middle of an install.</summary>
    public virtual void BlockShutdown(IntPtr window, bool on)
    {
        if (on) ShutdownBlockReasonCreate(window, "wintelefluxana is being installed."); else ShutdownBlockReasonDestroy(window);
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShutdownBlockReasonCreate(IntPtr window, string reason);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShutdownBlockReasonDestroy(IntPtr window);
}
