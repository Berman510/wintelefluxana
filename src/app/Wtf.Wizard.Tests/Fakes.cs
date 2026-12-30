using System.Windows.Forms;
using Xunit;

namespace Wtf.Wizard.Tests;

/// <summary>
/// The tests with windows run one after the other. With two UI threads in one process, which the program never has, Windows
/// Forms now and then measures a table's rows wrong.
/// </summary>
[CollectionDefinition(Name)]
public static class WindowTests
{
    public const string Name = "windows";
}

/// <summary>Answers at once what a test prepared, and remembers what it was asked.</summary>
internal sealed class FakeEngine : ISetupEngine
{
    public List<SetupRequest> Requests { get; } = [];
    public Dictionary<string, Func<SetupResult>> Answers { get; } = [];
    public bool Hang { get; set; }

    public async Task<SetupResult> RunAsync(SetupRequest request, Action<LogLine> log, CancellationToken cancel)
    {
        Requests.Add(request);
        await Task.Yield();
        log(new(LogLevel.Info, "==> Preflight"));
        if (Hang)
        {
            try { await Task.Delay(Timeout.Infinite, cancel); } catch (OperationCanceledException) { }
            return SetupResult.Failed(SetupResult.StoppedByUser, "stopped");
        }
        return Answers.TryGetValue(request.Operation, out var a) ? a() : new SetupResult(true, 0, "done", default);
    }
}

/// <summary>Stands in for everything a window asks of Windows.</summary>
internal sealed class FakeShell : WizardShell
{
    public List<string> Asked { get; } = [];
    public bool Yes { get; set; }
    public Action? WhileAsking { get; set; }
    /// <summary>Null: Windows starts the other window; else why it does not.</summary>
    public string? Refuses { get; set; } = "";
    public SetupAction? Restarted { get; private set; }
    public List<SetupAction?> Continued { get; } = [];
    public bool Blocked { get; private set; }
    public string Copied { get; private set; } = "";

    public override string? RestartElevated(string setupFolder, SetupAction action) { Restarted = action; return Refuses; }
    public override string? Continue(string setupFolder, SetupAction? action) { Continued.Add(action); return Refuses; }
    public override bool Confirm(IWin32Window owner, string heading, string text, string yes, string no) { Asked.Add(heading); WhileAsking?.Invoke(); return Yes; }
    public string Opened { get; private set; } = "";
    public override void Open(string target) => Opened = target;
    public override bool Copy(string text) { Copied = text; return true; }
    public override void BlockShutdown(IntPtr window, bool on) => Blocked = on;
}
