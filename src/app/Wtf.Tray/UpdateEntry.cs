namespace Wtf.Tray;

/// <summary>What <c>wintelefluxana.exe update --version X.Y.Z</c> runs: the update window's Update button starts it as administrator.</summary>
public static class UpdateEntry
{
    const int HandedOver = 0, NotDone = 1, BadArguments = 2;

    /// <summary>0: the new version's setup window took over; 1: it was cancelled or failed; 2: arguments not understood.</summary>
    public static int Run(string[] args)
    {
        ArgumentNullException.ThrowIfNull(args);
        if (Parse(args) is not { } version)
        {
            return BadArguments;
        }

        if (!TrayEntry.IsElevated())
        {
            MessageBox.Show("The update is started from the wintelefluxana tray: choose 'Check for updates' in its menu.", "wintelefluxana", MessageBoxButtons.OK, MessageBoxIcon.Information);
            return NotDone;
        }

        Environment.CurrentDirectory = Environment.SystemDirectory;
        using var platform = new WindowsPlatform();
        using var web = new ReleaseDownload();
        var updater = new Updater(TrayPaths.Installed(AppContext.BaseDirectory), new WindowsUpdateSystem(platform), web, Publisher.Own);
        using var window = new UpdateWindow();
        using var session = new UpdateSession(window, version, updater.RunAsync);
        Application.Run(window);
        return session.Result?.End == UpdateEnd.HandedOver ? HandedOver : NotDone;
    }

    /// <summary>The version; null when the arguments are not understood.</summary>
    internal static string? Parse(IReadOnlyList<string> args) => args is ["--version", { } version] && TrayVersion.IsPackageVersion(version) ? version : null;
}

/// <summary>An update in its window: starts it when the window opens, shows how far it is, and closes the window when setup took over or the
/// update was cancelled.</summary>
internal sealed class UpdateSession : IDisposable
{
    readonly UpdateWindow window;
    readonly string version;
    readonly Func<string, IProgress<UpdateProgress>, CancellationToken, Task<UpdateResult>> update;
    CancellationTokenSource? work;

    public UpdateSession(UpdateWindow window, string version, Func<string, IProgress<UpdateProgress>, CancellationToken, Task<UpdateResult>> update)
    {
        (this.window, this.version, this.update) = (window, version, update);
        window.Show(UpdateView.Of(version, new UpdateProgress(UpdatePhase.Preparing)));
        window.Closable = MayClose;
        window.Chosen += Start;
        window.Shown += (_, _) =>
        {
            window.Activate();
            Start();
        };
    }

    /// <summary>How the last try ended; null while one is under way.</summary>
    public UpdateResult? Result { get; private set; }

    async void Start()
    {
        if (work is not null)
        {
            return;
        }

        Result = null;
        using var cancel = work = new CancellationTokenSource();
        window.Show(UpdateView.Of(version, new UpdateProgress(UpdatePhase.Preparing)));
        // Made on this thread: what it is told arrives here, and before the result does.
        var progress = new Progress<UpdateProgress>(p =>
        {
            // After a cancel only what can no longer be stopped is shown.
            if (!window.IsDisposed && (work is not { IsCancellationRequested: true } || p.Phase >= UpdatePhase.Installing))
            {
                window.Show(UpdateView.Of(version, p));
            }
        });
        var result = await Task.Run(() => update(version, progress, cancel.Token));
        work = null;
        Result = result;
        if (window.IsDisposed)
        {
            return;
        }

        if (result.End is UpdateEnd.HandedOver or UpdateEnd.Cancelled)
        {
            window.Dismiss();
            return;
        }

        window.Show(UpdateView.Of(version, result));
    }

    /// <summary>A running update stops first, and removes what it downloaded: then the window closes by itself.</summary>
    bool MayClose()
    {
        if (work is not { } running)
        {
            return true;
        }

        window.Show(UpdateView.Cancelling(version));
        running.Cancel();
        return false;
    }

    public void Dispose() => work?.Cancel();
}
