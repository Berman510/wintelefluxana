namespace Wtf.Wizard;

/// <summary>What <c>wintelefluxana.exe setup</c> runs.</summary>
public static class WizardEntry
{
    /// <summary>0: done, or closed without a run; 1: the last run failed, or setup could not start; 2: arguments not understood.</summary>
    public static int Run(string[] args)
    {
        if (WizardOptions.Parse(args) is not { } options) return 2;
        if (options.SnapshotFolder is { } pictures) { Snapshots.Write(pictures); return 0; }
        if (SetupFolder.Find(options.SetupFolder, AppContext.BaseDirectory, SetupFolder.RegisteredPackage()) is not { } folder)
        {
            MessageBox.Show("The setup files (install.ps1 and its scripts) were not found next to this program. Start setup from the folder of the wintelefluxana package.",
                "wintelefluxana setup", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
        using var wizard = new WizardForm(new PowerShellEngine(folder), folder, options.Start);
        Application.Run(wizard);
        return wizard.LastResult is { Ok: false } ? 1 : 0;
    }
}
