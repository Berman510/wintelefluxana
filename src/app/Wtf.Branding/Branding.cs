using System.Drawing.Drawing2D;

namespace Wtf.Branding;

/// <summary>
/// The wintelefluxana brand: the website logo (wintelefluxana-infra site/assets/logo.svg) drawn
/// with GDI+, plus the palette, so the 2.0 tray and wizard match the product. The logo is drawn
/// rather than shipped as a binary so it stays crisp at any size and the repo gains no image to
/// keep in sync. Colours mirror the SVG exactly.
/// </summary>
public static class Brand
{
    /// <summary>Where the releases of wintelefluxana and their notes are.</summary>
    public const string ReleasesPage = "https://github.com/Berman510/wintelefluxana/releases";

    /// <summary>The website of wintelefluxana.</summary>
    public const string Website = "https://wtfa.bermanoc.net/";

    public static readonly Color BackdropTop = Color.FromArgb(0x17, 0x28, 0x3a);    // #17283a
    public static readonly Color BackdropBottom = Color.FromArgb(0x0b, 0x14, 0x21); // #0b1421
    public static readonly Color Edge = Color.FromArgb(0x52, 0x6b, 0x85);           // #526b85
    public static readonly Color BarLight = Color.FromArgb(0xa0, 0xe8, 0xff);       // #a0e8ff
    public static readonly Color BarBlue = Color.FromArgb(0x21, 0x96, 0xf3);        // #2196f3
    public static readonly Color BarSolid = Color.FromArgb(0x25, 0x8f, 0xe3);       // #258fe3
    public static readonly Color StatusGreen = Color.FromArgb(0x2b, 0xd2, 0x6c);    // #2bd26c

    /// <summary>Draws the 64x64 logo design fitted to <paramref name="bounds"/>.</summary>
    public static void DrawLogo(Graphics g, RectangleF bounds)
    {
        var state = g.Save();
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TranslateTransform(bounds.X, bounds.Y);
        g.ScaleTransform(bounds.Width / 64f, bounds.Height / 64f);

        using (var backdrop = RoundedRect(4f, 4f, 56f, 56f, 13f))
        using (var fill = VerticalGradient(4f, 4f, 56f, 56f, BackdropTop, BackdropBottom))
        using (var edge = new Pen(Edge, 2f))
        {
            g.FillPath(fill, backdrop);
            g.DrawPath(edge, backdrop);
        }

        // Three ascending bars: solid middle, light-to-blue outer two (as in the SVG).
        using (var solid = new SolidBrush(BarSolid))
            g.FillPath(solid, RoundedRect(27f, 24f, 9f, 26f, 2f));
        FillBar(g, 14f, 35f, 9f, 15f);
        FillBar(g, 40f, 13f, 9f, 37f);

        // Green status dot, bottom-right, with a dark ring.
        using (var dot = new SolidBrush(StatusGreen))
        using (var ring = new Pen(BackdropBottom, 4f))
        {
            g.FillEllipse(dot, 43f, 42f, 18f, 18f);
            g.DrawEllipse(ring, 43f, 42f, 18f, 18f);
        }

        g.Restore(state);
    }

    /// <summary>Fills a header band with the brand gradient and optional logo + title text.</summary>
    public static void DrawHeader(Graphics g, Rectangle bounds, string title, string subtitle)
    {
        var state = g.Save();
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var fill = VerticalGradient(0, 0, bounds.Width, bounds.Height, BackdropTop, BackdropBottom))
            g.FillRectangle(fill, bounds);
        using (var edge = new Pen(Edge))
            g.DrawLine(edge, 0, bounds.Height - 1, bounds.Width, bounds.Height - 1);

        var logoSize = bounds.Height - 28;
        DrawLogo(g, new RectangleF(16, (bounds.Height - logoSize) / 2f, logoSize, logoSize));

        var textLeft = 16 + logoSize + 14;
        using var titleFont = new Font("Segoe UI Semibold", 13f, FontStyle.Regular);
        using var subFont = new Font("Segoe UI", 9f, FontStyle.Regular);
        using var titleBrush = new SolidBrush(Color.White);
        using var subBrush = new SolidBrush(Color.FromArgb(0xc9, 0xd6, 0xe4));
        // Measured, not fixed offsets: fonts are in points, so at more than 100% scaling the text is
        // taller in pixels and a fixed gap would let the subtitle overlap the title.
        var titleHeight = g.MeasureString(title, titleFont).Height;
        var subHeight = subtitle.Length > 0 ? g.MeasureString(subtitle, subFont).Height : 0f;
        var titleY = (bounds.Height - titleHeight - subHeight) / 2f;
        g.DrawString(title, titleFont, titleBrush, textLeft, titleY);
        if (subtitle.Length > 0)
            g.DrawString(subtitle, subFont, subBrush, textLeft + 1, titleY + titleHeight - 2);
        g.Restore(state);
    }

    private static void FillBar(Graphics g, float x, float y, float w, float h)
    {
        using var path = RoundedRect(x, y, w, h, 2f);
        using var brush = VerticalGradient(x, y, w, h, BarLight, BarBlue);
        g.FillPath(brush, path);
    }

    private static LinearGradientBrush VerticalGradient(float x, float y, float w, float h, Color top, Color bottom)
        => new(new RectangleF(x, y, w, h), top, bottom, LinearGradientMode.Vertical);

    private static GraphicsPath RoundedRect(float x, float y, float w, float h, float r)
    {
        var p = new GraphicsPath();
        p.AddArc(x, y, r * 2, r * 2, 180, 90);
        p.AddArc(x + w - r * 2, y, r * 2, r * 2, 270, 90);
        p.AddArc(x + w - r * 2, y + h - r * 2, r * 2, r * 2, 0, 90);
        p.AddArc(x, y + h - r * 2, r * 2, r * 2, 90, 90);
        p.CloseFigure();
        return p;
    }

    /// <summary>A square logo bitmap.</summary>
    public static Bitmap CreateLogoBitmap(int size)
    {
        var bmp = new Bitmap(size, size);
        using var g = Graphics.FromImage(bmp);
        DrawLogo(g, new RectangleF(0, 0, size, size));
        return bmp;
    }

    /// <summary>The logo as an icon, for the tray and window. The HICON lives for the session.</summary>
    public static Icon CreateIcon(int size = 32)
    {
        using var bmp = CreateLogoBitmap(size);
        return Icon.FromHandle(bmp.GetHicon());
    }
}