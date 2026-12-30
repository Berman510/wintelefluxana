using System.Runtime.InteropServices;

namespace Wtf.Branding;

/// <summary>A picture of a window as Windows shows it, with its real frame. A form that draws itself has an old one instead.</summary>
public static class WindowPicture
{
    const uint RenderFullContent = 2;
    const uint ExtendedFrameBounds = 9;

    public static Bitmap Of(Form form)
    {
        ArgumentNullException.ThrowIfNull(form);
        using var whole = new Bitmap(form.Width, form.Height);
        using (var g = Graphics.FromImage(whole))
        {
            var dc = g.GetHdc();
            bool drawn;
            try { drawn = PrintWindow(form.Handle, dc, RenderFullContent); }
            finally { g.ReleaseHdc(dc); }
            if (!drawn) form.DrawToBitmap(whole, new Rectangle(Point.Empty, form.Size));
        }

        // Without the invisible border for resizing, which comes out black.
        var all = new Rectangle(Point.Empty, whole.Size);
        if (DwmGetWindowAttribute(form.Handle, ExtendedFrameBounds, out var b, Marshal.SizeOf<Bounds>()) != 0) return whole.Clone(all, whole.PixelFormat);
        var seen = Rectangle.Intersect(all, Rectangle.FromLTRB(b.Left - form.Left, b.Top - form.Top, b.Right - form.Left, b.Bottom - form.Top));
        return whole.Clone(seen.IsEmpty ? all : seen, whole.PixelFormat);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Bounds
    {
        public int Left, Top, Right, Bottom;
    }

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);

    [DllImport("dwmapi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern int DwmGetWindowAttribute(IntPtr window, uint attribute, out Bounds value, int size);
}
