namespace Wtf.Wizard;

/// <summary>
/// One clickable option row, matching the 1.x wizard's Label + Description menus: a check or radio
/// box, a bold title and a grey description. Clicking anywhere on the row selects it; radio rows are
/// made exclusive by the form that hosts them. Hover highlights the row. The box carries the row's
/// title and description as its accessible name and description: it has no text of its own, and is
/// what keyboard and screen-reader users reach.
/// </summary>
internal sealed class ChoiceRow : Panel
{
    private static readonly Color Card = Color.FromArgb(0xf6, 0xf9, 0xfc);
    private static readonly Color CardHover = Color.FromArgb(0xec, 0xf3, 0xfa);
    private static readonly Color Border = Color.FromArgb(0xdc, 0xe7, 0xf1);
    private static readonly Color BorderHover = Color.FromArgb(0x9a, 0xc4, 0xe8);
    private static readonly Color Ink = Color.FromArgb(0x1b, 0x2a, 0x3a);
    private static readonly Color Muted = Color.FromArgb(0x5a, 0x6b, 0x7d);

    private readonly CheckBox? _check;
    private readonly RadioButton? _radio;
    private readonly Label _title;
    private readonly Label _desc;
    private bool _hover;

    public event Action<bool>? Changed;

    public ChoiceRow(string title, string desc, bool multi, bool selected)
    {
        Height = 56;
        Cursor = Cursors.Hand;

        if (multi)
        {
            _check = new CheckBox { AutoSize = true, Checked = selected, Location = new Point(16, 18), AccessibleName = title, AccessibleDescription = desc };
            _check.CheckedChanged += (_, _) => Changed?.Invoke(_check.Checked);
        }
        else
        {
            _radio = new RadioButton { AutoSize = true, Checked = selected, Location = new Point(16, 18), AccessibleName = title, AccessibleDescription = desc };
            _radio.CheckedChanged += (_, _) => Changed?.Invoke(_radio.Checked);
        }

        _title = new Label
        {
            Text = title,
            AutoSize = true,
            Location = new Point(48, 9),
            Font = new Font("Segoe UI", 9.75f, FontStyle.Bold),
            ForeColor = Ink,
        };
        _desc = new Label
        {
            Text = desc,
            AutoSize = true,
            Location = new Point(48, 30),
            Font = new Font("Segoe UI", 8.25f),
            ForeColor = Muted,
        };

        if (_check is not null) Controls.Add(_check);
        else Controls.Add(_radio!);
        Controls.Add(_title);
        Controls.Add(_desc);

        LayoutFor(Width);
        ApplyColors();

        Click += (_, _) => Toggle();
        _title.Click += (_, _) => Toggle();
        _desc.Click += (_, _) => Toggle();
        MouseEnter += (_, _) => { _hover = true; ApplyColors(); };
        MouseLeave += (_, _) => { _hover = false; ApplyColors(); };
    }

    /// <summary>Lays the row out for <paramref name="width"/>: the description wraps inside the row, and
    /// the labels are stacked by measured text height rather than fixed pixels (fonts are in points, so
    /// at more than 100% display scaling the labels are taller and fixed positions would overlap).</summary>
    public void LayoutFor(int width)
    {
        Width = width;
        var wrap = Math.Max(120, width - _desc.Left - 12);
        _desc.MaximumSize = new Size(wrap, 0);
        _desc.Top = _title.Top + _title.GetPreferredSize(Size.Empty).Height;
        Height = _desc.Top + _desc.GetPreferredSize(new Size(wrap, 0)).Height + 9;
        Control box = _check is not null ? _check : _radio!;
        box.Top = (Height - box.GetPreferredSize(Size.Empty).Height) / 2;
    }

    public bool IsMulti => _check is not null;

    public bool IsChecked => _check is not null ? _check.Checked : _radio!.Checked;

    /// <summary>Selects this row: a radio checks itself, a check box toggles.</summary>
    public void Toggle()
    {
        if (_check is not null) _check.Checked = !_check.Checked;
        else if (_radio is not null && !_radio.Checked) _radio.Checked = true;
    }

    public void SetChecked(bool value)
    {
        if (_check is not null)
        {
            if (_check.Checked != value) _check.Checked = value;
        }
        else if (_radio is not null && _radio.Checked != value) _radio.Checked = value;
    }

    private void ApplyColors()
    {
        var bg = _hover ? CardHover : Card;
        BackColor = bg;
        _title.BackColor = bg;
        _desc.BackColor = bg;
        if (_check is not null) _check.BackColor = bg;
        if (_radio is not null) _radio.BackColor = bg;
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        using var pen = new Pen(_hover ? BorderHover : Border);
        e.Graphics.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
    }
}