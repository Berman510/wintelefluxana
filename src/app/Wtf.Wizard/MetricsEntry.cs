using System.ComponentModel;
using System.Diagnostics;

namespace Wtf.Wizard;

/// <summary>
/// <c>wintelefluxana.exe metrics</c>: the window with this PC's metrics; with <c>--out &lt;file&gt;</c> the list goes to that
/// file (.csv: a table; else text) and no window opens. The files it reads are for administrators, so Windows asks.
/// </summary>
public static class MetricsEntry
{
    /// <summary>0: done; 1: no list, or not saved; 2: arguments not understood.</summary>
    public static int Run(string[] args)
    {
        if (!TryParse(args, out var file)) return 2;
        try
        {
            if (!Environment.IsPrivilegedProcess) return Elevated(file);
            var report = MetricsReport.Load(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "wintelefluxana"));
            if (file is not null) { report.Save(file); return 0; }
            using var window = new MetricsForm(report) { StartPosition = FormStartPosition.CenterScreen, ShowInTaskbar = true };
            Application.Run(window);
            return 0;
        }
        catch (Exception e) when (e is MetricsException or IOException or UnauthorizedAccessException or Win32Exception)
        {
            MessageBox.Show(e.Message, MetricsForm.Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
    }

    /// <summary>The file as a full path: the program that Windows starts as administrator has another current folder.</summary>
    internal static bool TryParse(string[] args, out string? file)
    {
        file = null;
        if (args.Length == 0) return true;
        if (args.Length != 2 || args[0] != "--out" || args[1].Length == 0) return false;
        try { file = Path.GetFullPath(args[1]); return true; }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { return false; }
    }

    private static int Elevated(string? file)
    {
        const int cancelledByUser = 1223;
        var info = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory };
        info.ArgumentList.Add("metrics");
        if (file is not null) { info.ArgumentList.Add("--out"); info.ArgumentList.Add(file); }
        try
        {
            using var p = Process.Start(info);
            if (file is null || p is null) return 0;
            p.WaitForExit();
            return p.ExitCode;
        }
        catch (Win32Exception e) when (e.NativeErrorCode == cancelledByUser) { return 1; }
    }
}
