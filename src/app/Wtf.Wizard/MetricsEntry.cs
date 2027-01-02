using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Principal;
using System.Text;

namespace Wtf.Wizard;

/// <summary>
/// <c>wintelefluxana.exe metrics</c>: the window with this PC's metrics; with <c>--out &lt;file&gt;</c> the list goes to that
/// file (.csv: a table; else text) and no window opens. The files it reads are for administrators, so Windows asks. The
/// program that then runs as administrator writes no file of a caller's choosing: it hands the list back through a pipe
/// (<c>--hand-back</c>), and this one writes the file with the rights of the person who asked.
/// </summary>
public static class MetricsEntry
{
    private const int MaxCharacters = 32 << 20;

    internal enum Kind { NotUnderstood, Window, File, HandBack }

    /// <summary>0: done; 1: no list, or not saved; 2: arguments not understood.</summary>
    public static int Run(string[] args)
    {
        var (kind, value, table) = Parse(args);
        if (kind == Kind.NotUnderstood) return 2;
        try
        {
            if (!Environment.IsPrivilegedProcess) return kind switch { Kind.File => SaveElevated(value), Kind.Window => StartElevated(["metrics"]) is null ? 1 : 0, _ => 1 };
            var report = MetricsReport.Load(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "wintelefluxana"));
            if (kind == Kind.File) { report.Save(value); return 0; }
            if (kind == Kind.HandBack) { HandBack(value, table ? report.ToCsv() : report.ToText()); return 0; }
            using var window = new MetricsForm(report) { StartPosition = FormStartPosition.CenterScreen, ShowInTaskbar = true };
            Application.Run(window);
            return 0;
        }
        catch (Exception e) when (e is MetricsException or IOException or UnauthorizedAccessException or Win32Exception or TimeoutException)
        {
            MessageBox.Show(e.Message, MetricsForm.Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
    }

    /// <summary>The value is the file as a full path, or the pipe's name; Table: the content is a table.</summary>
    internal static (Kind Kind, string Value, bool Table) Parse(string[] args)
    {
        if (args.Length == 0) return (Kind.Window, "", false);
        if (args is ["--hand-back", var name, "csv" or "text"] && Guid.TryParseExact(name, "N", out _)) return (Kind.HandBack, name, args[2] == "csv");
        if (args is not ["--out", { Length: > 0 } file]) return (Kind.NotUnderstood, "", false);
        try { return (Kind.File, Path.GetFullPath(file), MetricsReport.IsTable(file)); }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { return (Kind.NotUnderstood, "", false); }
    }

    private static int SaveElevated(string file)
    {
        var name = Guid.NewGuid().ToString("N");
        using var pipe = new NamedPipeServerStream(Pipe(name), PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
        using var p = StartElevated(["metrics", "--hand-back", name, MetricsReport.IsTable(file) ? "csv" : "text"]);
        if (p is null) return 1;
        if (Receive(pipe, p.WaitForExitAsync()) is not { } content) return 1;      // it said why
        MetricsReport.Write(file, content);
        return 0;
    }

    /// <summary>What the other side sends; null when it ended without sending all of it.</summary>
    internal static string? Receive(NamedPipeServerStream pipe, Task ended)
    {
        var connected = pipe.WaitForConnectionAsync();
        if (Task.WaitAny(connected, ended) != 0 && !connected.IsCompletedSuccessfully) return null;
        using var reader = new StreamReader(pipe, Encoding.UTF8);
        var content = reader.ReadToEnd();
        // The last character says that it is all there.
        return content.Length is > 0 and <= MaxCharacters && content[^1] == '\0' ? content[..^1] : null;
    }

    /// <summary>The one that receives has fewer rights: it may see who this is, not act as it.</summary>
    internal static void HandBack(string name, string content)
    {
        using var pipe = new NamedPipeClientStream(".", Pipe(name), PipeDirection.Out, PipeOptions.None, TokenImpersonationLevel.Identification);
        pipe.Connect(10_000);
        pipe.Write(new UTF8Encoding(false).GetBytes(content + '\0'));
        pipe.WaitForPipeDrain();
    }

    internal static string Pipe(string name) => $"wintelefluxana-metrics-{name}";

    /// <summary>Null when the person said no.</summary>
    private static Process? StartElevated(string[] arguments)
    {
        const int cancelledByUser = 1223;
        var info = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory };
        foreach (var a in arguments) info.ArgumentList.Add(a);
        try { return Process.Start(info); }
        catch (Win32Exception e) when (e.NativeErrorCode == cancelledByUser) { return null; }
    }
}
