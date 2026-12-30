using System.Security.Principal;

namespace Wtf.Tray;

/// <summary>What <c>wintelefluxana.exe tray</c> runs: the icon in the notification area, as the signed-in user and never
/// elevated. It never reads a credential and never changes collection itself: exiting it stops nothing else.</summary>
public static class TrayEntry
{
    const int Ok = 0, BadArguments = 2;

    /// <summary>One tray per Windows session, whichever version: the 1.x tray takes the same lock.</summary>
    internal const string InstanceName = @"Local\wintelefluxana-tray";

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

        var paths = arguments.Root is { } root ? TrayPaths.Under(root) : TrayPaths.Installed(AppContext.BaseDirectory);
        using var platform = new WindowsPlatform();
        if (arguments.Startup && !StartsFor(paths.SettingsFile, platform.Sid))
        {
            return Ok;      // the tray is another account's
        }

        if (IsElevated())
        {
            MessageBox.Show("The wintelefluxana tray does not run as administrator. Start it normally: wintelefluxana in the Start menu.", "wintelefluxana",
                MessageBoxButtons.OK, MessageBoxIcon.Information);
            return Ok;
        }

        // Another root is a test: it may run next to this user's own tray.
        using var instance = SingleInstance.Take(arguments.Root is null ? InstanceName : $"{InstanceName}-test", TimeSpan.FromSeconds(5));
        if (instance is null)
        {
            return Ok;      // already running in this session
        }

        using var app = new TrayApp(paths, platform);
        app.Start();
        Application.Run(app);
        return Ok;
    }

    /// <summary>Whether the tray starts by itself for this account. When its settings cannot be read it does, and its menu says why it knows nothing.</summary>
    internal static bool StartsFor(string settingsFile, string sid)
    {
        try
        {
            return TraySettings.Read(settingsFile).StartsFor(sid);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            return true;
        }
    }

    internal static bool IsElevated()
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

    /// <summary>Whether a copy has it in this session, or waits for it.</summary>
    public static bool IsTaken(string name)
    {
        try
        {
            if (!Mutex.TryOpenExisting(name, out var mutex))
            {
                return false;
            }

            mutex.Dispose();
            return true;
        }
        catch (UnauthorizedAccessException)
        {
            return true;
        }
    }

    /// <summary>On the thread that took it.</summary>
    public void Dispose()
    {
        mutex.ReleaseMutex();
        mutex.Dispose();
    }
}
