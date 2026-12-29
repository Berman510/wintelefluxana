namespace Wtf.Wizard;

/// <summary>
/// Measures for the screen the window is on. A control that is not in the window yet only knows the scaling of the main
/// screen, so whatever builds one passes the window's.
/// </summary>
internal static class Measure
{
    public static int Px(this int logical, int dpi) => (int)Math.Round(logical * dpi / 96.0);
}

/// <summary>The wizard's colours; with a Windows contrast theme, the theme's own.</summary>
internal static class Theme
{
    private static Color Pick(int r, int g, int b, Color contrast) => SystemInformation.HighContrast ? contrast : Color.FromArgb(r, g, b);

    public static Color Page => SystemInformation.HighContrast ? SystemColors.Window : Color.White;
    public static Color Ink => Pick(0x14, 0x20, 0x2e, SystemColors.WindowText);
    public static Color Body => Pick(0x33, 0x44, 0x55, SystemColors.WindowText);
    public static Color Muted => Pick(0x5a, 0x6b, 0x7d, SystemColors.WindowText);
    public static Color Card => Pick(0xf6, 0xf9, 0xfc, SystemColors.Window);
    public static Color CardHover => Pick(0xec, 0xf3, 0xfa, SystemColors.Window);
    public static Color Border => Pick(0xdc, 0xe7, 0xf1, SystemColors.WindowText);
    public static Color Focus => Pick(0x1b, 0x74, 0xc5, SystemColors.Highlight);
    public static Color Link => Pick(0x0b, 0x5c, 0xad, SystemColors.HotTrack);
    public static Color Button => Pick(0x1b, 0x74, 0xc5, SystemColors.Highlight);
    public static Color ButtonHover => Pick(0x15, 0x60, 0xa6, SystemColors.Highlight);
    public static Color ButtonText => SystemInformation.HighContrast ? SystemColors.HighlightText : Color.White;
    public static Color Good => Pick(0x1b, 0x7a, 0x3d, SystemColors.WindowText);
    public static Color Problem => Pick(0xb3, 0x26, 0x1e, SystemColors.WindowText);
    public static Color NoteBack => Pick(0xff, 0xf6, 0xe0, SystemColors.Window);
    public static Color ProblemBack => Pick(0xfd, 0xec, 0xea, SystemColors.Window);
    public static Color NoteEdge => Pick(0xe0, 0xb2, 0x4c, SystemColors.WindowText);
}
