namespace Wtf.Wizard;

/// <summary>What <c>wintelefluxana.exe setup</c> and <c>wintelefluxana.exe settings</c> run.</summary>
public static class WizardEntry
{
    /// <summary>0: done, or closed without a run; 1: the last run failed, or setup could not start; 2: arguments not understood.</summary>
    public static int Run(string[] args) => Run(WizardOptions.Parse(args));

    /// <summary>The settings window. The same exit codes.</summary>
    public static int RunSettings(string[] args) => Run(WizardOptions.Parse(args, settings: true));

    /// <summary>Brings the settings window that is open to the front; false when there is none.</summary>
    public static bool ShowOpenSettings() => OpenWindow.Show();

    private static int Run(WizardOptions? given)
    {
        if (given is not { } options) return 2;
        if (options.SnapshotFolder is { } pictures)
        {
            if (options.Settings) SettingsSnapshots.Write(pictures); else Snapshots.Write(pictures);
            return 0;
        }
        if (SetupFolder.Find(options.SetupFolder, AppContext.BaseDirectory, SetupFolder.RegisteredPackage()) is not { } folder)
        {
            MessageBox.Show("The setup files (install.ps1 and its scripts) were not found next to this program. Start setup from the folder of the wintelefluxana package.",
                "wintelefluxana setup", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
        // A folder that is a program's current folder cannot be renamed, and an install renames some.
        Environment.CurrentDirectory = Environment.SystemDirectory;
        // When it does not start, this one goes on: the installer then says which window is in the way.
        if (SetupFolder.Successor(folder, AppContext.BaseDirectory) is { } program && Elevation.Start(Elevation.Handover(program, folder, options.Start)) is null) return 0;
        if (options.Settings) return OpenSettings(folder);
        using var wizard = new WizardForm(new PowerShellEngine(folder), folder, options.Start, now: options.Now);
        Application.Run(wizard);
        return wizard.LastResult is { Ok: false } ? 1 : 0;
    }

    private static int OpenSettings(string folder)
    {
        var shell = new WizardShell(SettingsForm.Title);
        // Before Windows asks for administrator rights: a window that is open has them already.
        using var instance = SettingsInstance.Take(shell.IsElevated);
        if (instance is null) return 0;
        // The settings can only be read with those rights. After a no the window opens all the same, says so, and can ask again.
        if (!shell.IsElevated && shell.RestartElevated(folder, SetupAction.Change) is null) return 0;
        using var window = new SettingsForm(new PowerShellEngine(folder), folder, shell);
        Application.Run(window);
        return window.LastResult is { Ok: false } ? 1 : 0;
    }
}
