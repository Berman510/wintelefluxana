using System.Runtime.InteropServices;

namespace Wtf.Branding;

/// <summary>A picture of a window as Windows shows it, with its real frame. A form that draws itself has an old one instead.</summary>
public static class WindowPicture
{
    const uint RenderFullContent = 2;
    const uint ExtendedFrameBounds = 9;

    const int Tries = 10;

    public static Bitmap Of(Form form)
    {
        ArgumentNullException.ThrowIfNull(form);
        form.Update();
        using var whole = new Bitmap(form.Width, form.Height);
        var client = form.RectangleToScreen(form.ClientRectangle);
        client.Offset(-form.Left, -form.Top);
        // On a busy PC the first picture can be empty: Windows has not put the new window together yet, and says it worked.
        var drawn = false;
        for (var i = 0; i < Tries && !drawn; i++)
        {
            if (i > 0) Thread.Sleep(50);
            _ = DwmFlush();
            drawn = Print(form, whole) && !IsEmpty(whole, client);
        }
        if (!drawn) form.DrawToBitmap(whole, new Rectangle(Point.Empty, form.Size));

        // Without the invisible border for resizing, which comes out black.
        var all = new Rectangle(Point.Empty, whole.Size);
        if (DwmGetWindowAttribute(form.Handle, ExtendedFrameBounds, out var b, Marshal.SizeOf<Bounds>()) != 0) return whole.Clone(all, whole.PixelFormat);
        var seen = Rectangle.Intersect(all, Rectangle.FromLTRB(b.Left - form.Left, b.Top - form.Top, b.Right - form.Left, b.Bottom - form.Top));
        return whole.Clone(seen.IsEmpty ? all : seen, whole.PixelFormat);
    }

    static bool Print(Form form, Bitmap to)
    {
        using var g = Graphics.FromImage(to);
        var dc = g.GetHdc();
        try { return PrintWindow(form.Handle, dc, RenderFullContent); }
        finally { g.ReleaseHdc(dc); }
    }

    /// <summary>Whether this part of the picture has one colour only: nothing in the window was drawn.</summary>
    public static bool IsEmpty(Bitmap picture, Rectangle part)
    {
        ArgumentNullException.ThrowIfNull(picture);
        part.Intersect(new Rectangle(Point.Empty, picture.Size));
        if (part.IsEmpty) return true;
        var first = picture.GetPixel(part.Left, part.Top);
        for (var y = part.Top; y < part.Bottom; y += 3)
            for (var x = part.Left; x < part.Right; x++)
                if (picture.GetPixel(x, y) != first) return false;
        return true;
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
    static extern int DwmFlush();

    [DllImport("dwmapi.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    static extern int DwmGetWindowAttribute(IntPtr window, uint attribute, out Bounds value, int size);
}
