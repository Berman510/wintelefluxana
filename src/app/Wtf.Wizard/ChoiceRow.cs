using System.ComponentModel;

namespace Wtf.Wizard;

/// <summary>
/// One option of a question, as the 1.x menus show them: a radio button or check box with its name, and the explanation
/// under it. The whole card can be clicked. The button carries the name and the explanation for screen readers, and it is
/// what the keyboard reaches.
/// </summary>
internal sealed class ChoiceRow : TableLayoutPanel
{
    private readonly ButtonBase _box;
    private bool _hover;

    public event Action<bool>? Changed;

    public ChoiceRow(string title, string description, bool multi, bool selected, Font font, int dpi)
    {
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Anchor = AnchorStyles.Left | AnchorStyles.Right;
        ColumnCount = 1;
        ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        Cursor = Cursors.Hand;
        Margin = new Padding(0, 0, 0, 8.Px(dpi));
        Padding = new Padding(14.Px(dpi), 8.Px(dpi), 12.Px(dpi), 9.Px(dpi));
        DoubleBuffered = true;
        AccessibleName = title;      // without one, Windows names the card after the text above it

        if (multi)
        {
            var check = new CheckBox { Checked = selected };
            check.CheckedChanged += (_, _) => Changed?.Invoke(check.Checked);
            _box = check;
        }
        else
        {
            var radio = new RadioButton { Checked = selected, TabStop = selected };
            radio.CheckedChanged += (_, _) => Changed?.Invoke(radio.Checked);
            _box = radio;
        }
        _box.Text = title;
        _box.UseMnemonic = false;
        _box.AutoSize = true;
        _box.Margin = Padding.Empty;
        _box.Font = new Font(font.FontFamily, font.Size * 1.05f, FontStyle.Bold);
        _box.AccessibleName = title;
        _box.AccessibleDescription = description;
        _box.GotFocus += (_, _) => Invalidate();
        _box.LostFocus += (_, _) => Invalidate();
        Controls.Add(_box);

        var text = new Label { Text = description, AutoSize = true, UseMnemonic = false, Font = font, Margin = new Padding(17.Px(dpi), 1.Px(dpi), 0, 0) };
        // The button says it already: a second, separate element would be read twice.
        text.AccessibleRole = AccessibleRole.None;
        if (description.Length > 0) Controls.Add(text);

        foreach (var c in (Control[])[this, text]) c.Click += (_, _) => { if (Enabled) { _box.Focus(); Toggle(); } };
        foreach (var c in (Control[])[this, text, _box])
        {
            c.MouseEnter += (_, _) => SetHover(true);
            c.MouseLeave += (_, _) => SetHover(ClientRectangle.Contains(PointToClient(MousePosition)));
        }
        EnabledChanged += (_, _) => Colour(text);
        Colour(text);
    }

    public string Title => _box.Text;

    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public bool Checked
    {
        get => _box is CheckBox c ? c.Checked : ((RadioButton)_box).Checked;
        set { if (_box is CheckBox c) c.Checked = value; else ((RadioButton)_box).Checked = value; }
    }

    public bool HasFocus => _box.Focused;

    public void FocusBox() => _box.Focus();

    /// <summary>What a click does: a check box changes, a radio button is chosen.</summary>
    public void Toggle()
    {
        if (_box is CheckBox c) c.Checked = !c.Checked; else Checked = true;
    }

    private void SetHover(bool on)
    {
        if (_hover == on) return;
        _hover = on;
        BackColor = on && Enabled ? Theme.CardHover : Theme.Card;
        Invalidate();
    }

    private void Colour(Label text)
    {
        BackColor = Theme.Card;
        _box.ForeColor = Theme.Ink;
        text.ForeColor = Theme.Muted;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        var width = _box.Focused ? 2.Px(DeviceDpi) : 1;
        using var pen = new Pen(_box.Focused || _hover ? Theme.Focus : Theme.Border, width) { Alignment = System.Drawing.Drawing2D.PenAlignment.Inset };
        e.Graphics.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
    }

    protected override void OnSizeChanged(EventArgs e)
    {
        base.OnSizeChanged(e);
        Invalidate();
    }
}

/// <summary>
/// The options of one question, of which one is chosen. Each option is in a card of its own, so what Windows does for
/// radio buttons side by side is done here: one of them is on, and the arrow keys move between them.
/// </summary>
internal sealed class ChoiceGroup : TableLayoutPanel
{
    private readonly List<ChoiceRow> _rows = [];
    private bool _moving;

    public ChoiceGroup(string question)
    {
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Anchor = AnchorStyles.Left | AnchorStyles.Right;
        Margin = Padding.Empty;
        ColumnCount = 1;
        ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        AccessibleRole = AccessibleRole.Grouping;
        AccessibleName = question;
    }

    public IReadOnlyList<ChoiceRow> Rows => _rows;

    public void Add(ChoiceRow row, Action chosen)
    {
        _rows.Add(row);
        Controls.Add(row);
        row.Changed += on =>
        {
            if (!on || _moving) return;
            _moving = true;
            foreach (var other in _rows) if (other != row) other.Checked = false;
            _moving = false;
            chosen();
        };
    }

    public void FocusChosen() => (_rows.FirstOrDefault(r => r.Checked) ?? _rows[0]).FocusBox();

    protected override bool ProcessDialogKey(Keys keyData)
    {
        var step = keyData switch { Keys.Down or Keys.Right => 1, Keys.Up or Keys.Left => -1, _ => 0 };
        var at = _rows.FindIndex(r => r.HasFocus);
        if (step == 0 || at < 0) return base.ProcessDialogKey(keyData);
        var next = _rows[(at + step + _rows.Count) % _rows.Count];
        next.FocusBox();
        next.Checked = true;
        return true;
    }
}
