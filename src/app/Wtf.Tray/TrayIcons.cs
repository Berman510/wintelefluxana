using System.Drawing.Drawing2D;

namespace Wtf.Tray;

/// <summary>The icon: a bar-chart tile (telemetry) with a status overlay: a green, amber or red dot, a grey pause badge, or a
/// blue "starting" arrow while there is not enough data yet. Drawn at the system's small-icon size (16 to 32 px with display
/// scaling), on a dark tile so it reads on light and dark taskbars. And the dots of the menu's lines.</summary>
internal sealed class TrayIcons : IDisposable
{
    static readonly Color Green = Color.FromArgb(46, 160, 67), Amber = Color.FromArgb(240, 160, 32), Red = Color.FromArgb(229, 72, 77),
        Grey = Color.FromArgb(138, 143, 152), Blue = Color.FromArgb(59, 160, 255), Tile = Color.FromArgb(24, 36, 52), Quiet = Color.FromArgb(140, 140, 140);

    readonly Dictionary<HealthState, Icon> icons = [];
    readonly Dictionary<HealthState, Bitmap> dots = [];

    public TrayIcons(int size)
    {
        foreach (var state in Enum.GetValues<HealthState>())
        {
            using var picture = Draw(state, size);
            icons[state] = Icon.FromHandle(picture.GetHicon());
            dots[state] = Dot(state);
        }
    }

    public Icon this[HealthState state] => icons[state];

    public Image DotOf(HealthState state) => dots[state];

    public void Dispose()
    {
        foreach (var icon in icons.Values)
        {
            // An icon made from a handle does not own it.
            var handle = icon.Handle;
            icon.Dispose();
            NativeMethods.DestroyIcon(handle);
        }

        foreach (var dot in dots.Values)
        {
            dot.Dispose();
        }

        icons.Clear();
        dots.Clear();
    }

    static Color ColorOf(HealthState state) => state switch
    {
        HealthState.Healthy => Green,
        HealthState.Degraded => Amber,
        HealthState.Stale or HealthState.Unavailable => Red,
        HealthState.Paused => Grey,
        _ => Quiet,
    };

    static Bitmap Dot(HealthState state)
    {
        var picture = new Bitmap(16, 16);
        using var g = Graphics.FromImage(picture);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using var brush = new SolidBrush(ColorOf(state));
        g.FillEllipse(brush, 3, 3, 10, 10);
        return picture;
    }

    /// <summary>The icon of a state, <paramref name="size"/> pixels square.</summary>
    public static Bitmap Draw(HealthState state, int size)
    {
        var picture = new Bitmap(size, size);
        using var g = Graphics.FromImage(picture);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.Transparent);
        var u = size / 16f;
        void Ellipse(Color color, float x, float y, float d)
        {
            using var brush = new SolidBrush(color);
            g.FillEllipse(brush, x, y, d, d);
        }

        void Bar(Color color, float x, float y, float w, float h)
        {
            using var brush = new SolidBrush(color);
            g.FillRectangle(brush, x, y, w, h);
        }

        using (var tile = RoundedSquare(0.5f * u, 0.5f * u, 15 * u, 3.5f * u))
        using (var fill = new SolidBrush(Tile))
        using (var edge = new Pen(Color.FromArgb(70, 92, 120), u))
        {
            g.FillPath(fill, tile);
            g.DrawPath(edge, tile);
        }

        foreach (var (x, y, color) in new[] { (2.6f, 8.6f, Color.FromArgb(47, 128, 237)), (5.6f, 5.8f, Blue), (8.6f, 2.8f, Color.FromArgb(120, 200, 255)) })
        {
            Bar(color, x * u, y * u, 2.3f * u, (12.8f - y) * u);
        }

        var badge = 6.6f * u;
        var at = size - badge;
        Ellipse(Tile, at - u, at - u, badge + (2 * u));
        switch (state)
        {
            case HealthState.Paused:
                Ellipse(Grey, at, at, badge);
                Bar(Color.White, at + (1.8f * u), at + (1.6f * u), 1.1f * u, 3.4f * u);
                Bar(Color.White, at + (3.7f * u), at + (1.6f * u), 1.1f * u, 3.4f * u);
                break;
            case HealthState.Unknown or HealthState.Unsupported:
                using (var pen = new Pen(Blue, 1.6f * u))
                using (var brush = new SolidBrush(Blue))
                {
                    g.DrawArc(pen, at + (1.1f * u), at + (1.1f * u), badge - (2.2f * u), badge - (2.2f * u), 300, 270);
                    var (cx, cy) = (at + badge - (1.2f * u), at + (2.0f * u));
                    g.FillPolygon(brush, [new PointF(cx - (2.2f * u), cy - (0.6f * u)), new PointF(cx + (0.9f * u), cy - (2.0f * u)), new PointF(cx + (0.9f * u), cy + (1.4f * u))]);
                }

                break;
            default:
                Ellipse(ColorOf(state), at, at, badge);
                break;
        }

        return picture;
    }

    static GraphicsPath RoundedSquare(float x, float y, float side, float r)
    {
        var p = new GraphicsPath();
        p.AddArc(x, y, 2 * r, 2 * r, 180, 90);
        p.AddArc(x + side - (2 * r), y, 2 * r, 2 * r, 270, 90);
        p.AddArc(x + side - (2 * r), y + side - (2 * r), 2 * r, 2 * r, 0, 90);
        p.AddArc(x, y + side - (2 * r), 2 * r, 2 * r, 90, 90);
        p.CloseFigure();
        return p;
    }
}
