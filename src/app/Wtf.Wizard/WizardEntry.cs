namespace Wtf.Wizard;

/// <summary>What <c>wintelefluxana.exe setup</c> runs.</summary>
public static class WizardEntry
{
    public static int Run(string[] args)
    {
        using var wizard = new WizardForm();
        Application.Run(wizard);
        return 0;
    }
}
