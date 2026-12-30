using System.Windows.Forms.Automation;

namespace Wtf.Wizard;

/// <summary>
/// A titled frame of the settings window with names on the left and what they are about on the right. As high as its
/// content at the width there is: text wraps, and what does not apply is left out without a gap.
/// </summary>
internal sealed class SettingsGroup : GroupBox
{
    private readonly int _dpi;
    private readonly TableLayoutPanel _grid = new() { ColumnCount = 2 };

    public SettingsGroup(string title, Font font, int dpi)
    {
        _dpi = dpi;
        Text = title;
        AccessibleName = title;
        Font = font;
        AutoSize = true;
        Anchor = AnchorStyles.Left | AnchorStyles.Right;
        Margin = new Padding(0, 0, 0, Px(8));
        _grid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, Px(130)));
        _grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        Controls.Add(_grid);
    }

    private int Px(int logical) => logical.Px(_dpi);

    private Rectangle Inside(int width)
    {
        var top = Font.Height + Px(7);
        return new Rectangle(Px(12), top, Math.Max(1, width - Px(20)), 0);
    }

    public override Size GetPreferredSize(Size proposedSize)
    {
        var width = proposedSize.Width is > 1 and < short.MaxValue ? proposedSize.Width : Width;
        var r = Inside(width);
        return new Size(width, r.Top + _grid.GetPreferredSize(new Size(r.Width, 0)).Height + Px(6));
    }

    protected override void OnLayout(LayoutEventArgs e)
    {
        var r = Inside(Width);
        _grid.SetBounds(r.X, r.Y, r.Width, _grid.GetPreferredSize(new Size(r.Width, 0)).Height);
        base.OnLayout(e);
    }

    /// <summary>As high as its content is now: the grid does not tell the tab by itself.</summary>
    public void Fit()
    {
        if (Visible && Height != GetPreferredSize(new Size(Width, 0)).Height) Parent?.PerformLayout(this, nameof(PreferredSize));
    }

    /// <summary>A setting with its name in front. The name's Alt key goes to it.</summary>
    public Label AddRow(string label, Control control)
    {
        var row = NextRow();
        var name = new Label { Text = label, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, Px(3), Px(6), Px(3)) };
        control.Margin = new Padding(0, Px(3), Px(22), Px(3));      // room on the right for the mark of a problem
        control.AccessibleName ??= label.Replace("&", "");
        _grid.Controls.Add(name, 0, row);
        _grid.Controls.Add(control, 1, row);
        return name;
    }

    /// <summary>Something under the setting before it, in the column of the values.</summary>
    public T AddUnder<T>(T control) where T : Control
    {
        _grid.Controls.Add(control, 1, NextRow());
        return control;
    }

    /// <summary>Something over the whole width.</summary>
    public T AddWide<T>(T control) where T : Control
    {
        _grid.Controls.Add(control, 0, NextRow());
        _grid.SetColumnSpan(control, 2);
        return control;
    }

    private int NextRow()
    {
        _grid.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        return _grid.RowCount++;
    }

    public CheckBox AddCheck(string title)
    {
        return AddWide(new CheckBox { Text = title, AccessibleName = title, UseMnemonic = false, AutoSize = true, Margin = new Padding(0, Px(3), 0, 0) });
    }

    /// <summary>Radio buttons of one question share the group they are in.</summary>
    public RadioButton AddRadio(string title) =>
        AddWide(new RadioButton { Text = title, AccessibleName = title, UseMnemonic = false, AutoSize = true, Margin = new Padding(0, Px(3), 0, 0) });

    /// <summary>A short explanation in small, quiet text.</summary>
    /// <param name="indent">Under the text of a check box instead of its box.</param>
    public Label AddNote(string text, bool indent = false) => AddWide(Note(text, indent ? Px(17) : 0));

    public Label AddNoteUnder(string text) => AddUnder(Note(text, 0));

    private Label Note(string text, int left) => new()
    {
        Text = text, AutoSize = true, UseMnemonic = false, ForeColor = SettingsForm.Quiet, Margin = new Padding(left, Px(1), 0, Px(4)), LiveSetting = AutomationLiveSetting.Polite,
    };

    public LinkLabel AddLink(string text, Action click)
    {
        var l = AddWide(new LinkLabel { Text = text, AccessibleName = text, AutoSize = true, UseMnemonic = false, LinkColor = Theme.Link, ActiveLinkColor = Theme.Link, Margin = new Padding(0, Px(3), 0, Px(4)) });
        l.LinkClicked += (_, _) => click();
        return l;
    }
}

/// <summary>
/// One settings window for a signed-in session. Windows' own lock says that there is one; the window itself is then found
/// by its title, and comes to the front.
/// </summary>
internal sealed class SettingsInstance : IDisposable
{
    private readonly Mutex? _lock;

    private SettingsInstance(Mutex? held) => _lock = held;

    /// <summary>Null when a window that is open already was brought to the front.</summary>
    /// <param name="elevated">Without administrator rights nothing is locked: this program only asks for them, and the one that gets them takes the lock.</param>
    public static SettingsInstance? Take(bool elevated) => Take(elevated, @"Local\wintelefluxana-settings", TimeSpan.FromSeconds(5), OpenWindow.Show);

    /// <param name="show">Brings the window that is open to the front; false when there is none to be seen (yet).</param>
    internal static SettingsInstance? Take(bool elevated, string name, TimeSpan patience, Func<bool> show)
    {
        if (!elevated) return show() ? null : new SettingsInstance(null);
        var until = Environment.TickCount64 + (long)patience.TotalMilliseconds;
        do
        {
            if (TryLock(name) is { } held) return new SettingsInstance(held);
            if (show()) return null;
            Thread.Sleep(100);      // it is just opening or closing
        } while (Environment.TickCount64 < until);
        return new SettingsInstance(null);      // held, with no window to show: better a second one than none
    }

    private static Mutex? TryLock(string name)
    {
        Mutex mutex;
        try { mutex = new Mutex(initiallyOwned: false, name); }
        catch (UnauthorizedAccessException) { return null; }      // held by another account
        try { if (mutex.WaitOne(0)) return mutex; }
        catch (AbandonedMutexException) { return mutex; }      // the one before was ended: ours now
        mutex.Dispose();
        return null;
    }

    /// <summary>On the thread that took it.</summary>
    public void Dispose()
    {
        if (_lock is null) return;
        _lock.ReleaseMutex();
        _lock.Dispose();
    }
}
