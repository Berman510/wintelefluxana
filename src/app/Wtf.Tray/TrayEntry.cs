namespace Wtf.Tray;

/// <summary>What <c>wintelefluxana.exe tray</c> runs.</summary>
public static class TrayEntry
{
    public static int Run(string[] args)
    {
        using var context = new TrayApplicationContext();
        Application.Run(context);
        return 0;
    }
}
