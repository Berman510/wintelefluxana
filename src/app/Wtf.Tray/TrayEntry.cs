using System.Security.Principal;

namespace Wtf.Tray;

/// <summary>What <c>wintelefluxana.exe tray</c> runs: the icon in the notification area, as the signed-in user and never
/// elevated. It never reads a credential and never changes collection itself: exiting it stops nothing else.</summary>
public static class TrayEntry
{
    const int Ok = 0, BadArguments = 2;

    /// <summary>One tray per Windows session, whichever version: the 1.x tray takes the same lock.</summary>
    const string InstanceName = @"Local\wintelefluxana-tray";

    public static int Run(string[] args)
    {
        ArgumentNullException.ThrowIfNull(args);
        if (TrayArguments.Parse(args) is not { } arguments)
        {
            return BadArguments;
        }

        if (arguments.SnapshotFolder is { } folder)
        {
            TraySnapshot.Save(folder);
            return Ok;
        }

        if (IsElevated())
        {
            MessageBox.Show("The wintelefluxana tray does not run as administrator. Start it normally (it starts by itself when you sign in).", "wintelefluxana",
                MessageBoxButtons.OK, MessageBoxIcon.Information);
            return Ok;
        }

        // Another root is a test: it may run next to this user's own tray.
        using var instance = SingleInstance.Take(arguments.Root is null ? InstanceName : $"{InstanceName}-test", TimeSpan.FromSeconds(5));
        if (instance is null)
        {
            return Ok;      // already running in this session
        }

        using var platform = new WindowsPlatform();
        using var app = new TrayApp(arguments.Root is { } root ? TrayPaths.Under(root) : TrayPaths.Installed(AppContext.BaseDirectory), platform);
        app.Start();
        Application.Run(app);
        return Ok;
    }

    static bool IsElevated()
    {
        using var me = WindowsIdentity.GetCurrent();
        return new WindowsPrincipal(me).IsInRole(WindowsBuiltInRole.Administrator);
    }
}

/// <summary>The lock that keeps a second copy out.</summary>
internal sealed class SingleInstance : IDisposable
{
    readonly Mutex mutex;

    SingleInstance(Mutex mutex) => this.mutex = mutex;

    /// <summary>Null when another copy keeps it for the whole wait. One that was just ended (an upgrade, a sign-out) may not have
    /// released it yet: its lock arrives as abandoned, which is ours to take.</summary>
    public static SingleInstance? Take(string name, TimeSpan wait)
    {
        var mutex = new Mutex(initiallyOwned: false, name);
        try
        {
            if (!mutex.WaitOne(wait))
            {
                mutex.Dispose();
                return null;
            }
        }
        catch (AbandonedMutexException)
        {
            // ours now
        }

        return new SingleInstance(mutex);
    }

    /// <summary>On the thread that took it.</summary>
    public void Dispose()
    {
        mutex.ReleaseMutex();
        mutex.Dispose();
    }
}
