using System.Windows.Forms.Automation;

namespace Wtf.Wizard;

/// <summary>
/// The content of one page, one thing under the other. Nothing has a fixed position or height: text wraps to the width
/// there is, so large text, high display scaling and small windows only make the page longer (it scrolls).
/// </summary>
internal sealed class PageLayout : TableLayoutPanel
{
    private readonly Font _font;
    private readonly int _dpi;
    private readonly Dictionary<string, Control> _fields = new(StringComparer.Ordinal);
    private Label? _problem;

    public PageLayout(string title, Font font, int width, int dpi)
    {
        _font = font;
        _dpi = dpi;
        Dock = DockStyle.Top;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Width = width;
        ColumnCount = 1;
        ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        Padding = new Padding(Px(28), Px(16), Px(28), Px(16));
        BackColor = Theme.Page;
        AccessibleRole = AccessibleRole.Grouping;
        AccessibleName = title;
        Title = title;
        Say(title, 1.45f, Theme.Ink, FontStyle.Bold, 10);
    }

    public string Title { get; }

    public int Px(int logical) => logical.Px(_dpi);

    public Label Say(string text, float size = 1.05f, Color? color = null, FontStyle style = FontStyle.Regular, int below = 10)
    {
        var l = new Label { Text = text, AutoSize = true, UseMnemonic = false, Font = new Font(_font.FontFamily, _font.Size * size, style), ForeColor = color ?? Theme.Body, Margin = new Padding(0, 0, 0, Px(below)) };
        Controls.Add(l);
        return l;
    }

    public Label Hint(string text, int below = 12) => Say(text, 0.95f, Theme.Muted, below: below);

    /// <summary>Something to know before going on, set apart from the rest.</summary>
    public Label Note(string text) => Box(text, Theme.NoteBack);

    private Label Box(string text, Color back)
    {
        var l = new Label
        {
            Text = text, AutoSize = true, UseMnemonic = false, Font = _font, ForeColor = Theme.Ink, BackColor = back, Anchor = AnchorStyles.Left | AnchorStyles.Right,
            Padding = new Padding(Px(12), Px(8), Px(12), Px(8)), Margin = new Padding(0, 0, 0, Px(12)), LiveSetting = AutomationLiveSetting.Polite,
        };
        l.Paint += (_, e) => { using var pen = new Pen(Theme.NoteEdge); e.Graphics.DrawRectangle(pen, 0, 0, l.Width - 1, l.Height - 1); };
        Controls.Add(l);
        return l;
    }

    public TextBox Field(string name, string label, string value, Action<string> changed, string hint = "", bool secret = false)
    {
        var caption = Say(label, 1f, Theme.Ink, FontStyle.Bold, 3);
        var box = new TextBox
        {
            Text = value, Font = new Font(_font.FontFamily, _font.Size * 1.05f), Anchor = AnchorStyles.Left | AnchorStyles.Right, UseSystemPasswordChar = secret,
            AccessibleName = label, AccessibleDescription = hint, Margin = new Padding(0, 0, 0, Px(hint.Length > 0 ? 3 : 14)), MaxLength = 2000,
        };
        caption.AccessibleRole = AccessibleRole.None;
        box.TextChanged += (_, _) => changed(box.Text);
        Controls.Add(box);
        _fields[name] = box;
        if (hint.Length > 0) Hint(hint, 14);
        return box;
    }

    public ChoiceGroup Choices<T>(string name, string question, IEnumerable<(T Value, string Title, string Description)> options, T selected, Action<T> chosen)
    {
        var group = new ChoiceGroup(question);
        foreach (var (value, title, description) in options)
            group.Add(new ChoiceRow(title, description, multi: false, EqualityComparer<T>.Default.Equals(value, selected), _font, _dpi), () => chosen(value));
        Controls.Add(group);
        _fields[name] = group;
        return group;
    }

    public ChoiceRow Check(string name, string title, string description, bool selected, Action<bool> changed)
    {
        var row = new ChoiceRow(title, description, multi: true, selected, _font, _dpi);
        row.Changed += changed;
        Controls.Add(row);
        _fields[name] = row;
        return row;
    }

    public Button Button(string text, Action click)
    {
        var b = new Button { Text = text, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(Px(10), Px(4), Px(10), Px(4)), Margin = new Padding(0, Px(2), 0, Px(12)), UseVisualStyleBackColor = true };
        b.Click += (_, _) => click();
        Controls.Add(b);
        return b;
    }

    public LinkLabel Link(string text, string address, Action<string> open)
    {
        var l = new LinkLabel { Text = text, AutoSize = true, UseMnemonic = false, Font = _font, LinkColor = Theme.Link, ActiveLinkColor = Theme.Link, Margin = new Padding(0, 0, 0, Px(12)) };
        l.LinkClicked += (_, _) => open(address);
        Controls.Add(l);
        return l;
    }

    /// <summary>Two columns of text: what was asked, and the answer. Each line can be read as one.</summary>
    public void Rows(IEnumerable<(string Name, string Value)> rows)
    {
        var t = new TableLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 2, Anchor = AnchorStyles.Left | AnchorStyles.Right, Margin = new Padding(0, 0, 0, Px(8)) };
        t.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, Px(170)));
        t.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        foreach (var (name, value) in rows)
        {
            t.Controls.Add(new Label { Text = name, AutoSize = true, UseMnemonic = false, Font = new Font(_font, FontStyle.Bold), ForeColor = Theme.Ink, Margin = new Padding(0, 0, Px(10), Px(8)), AccessibleRole = AccessibleRole.None });
            t.Controls.Add(new Label { Text = value, AutoSize = true, UseMnemonic = false, Font = _font, ForeColor = Theme.Body, Margin = new Padding(0, 0, 0, Px(8)), AccessibleName = $"{name}: {value}" });
        }
        Controls.Add(t);
    }

    /// <summary>Says what is wrong at the top of the page (read out by a screen reader) and goes to the answer it is about.</summary>
    public void ShowProblem(AnswerProblem problem)
    {
        ClearProblem();
        SuspendLayout();
        _problem = Box(problem.Message, Theme.ProblemBack);
        _problem.ForeColor = Theme.Problem;
        _problem.LiveSetting = AutomationLiveSetting.Assertive;
        Controls.SetChildIndex(_problem, 1);
        ResumeLayout(true);
        FocusField(problem.Field);
        _problem.AccessibilityObject.RaiseLiveRegionChanged();
        if (Parent is ScrollableControl p) p.ScrollControlIntoView(_problem);
    }

    public void ClearProblem()
    {
        if (_problem is null) return;
        Controls.Remove(_problem);
        _problem.Dispose();
        _problem = null;
    }

    public string? ProblemText => _problem?.Text;

    public void FocusField(string name)
    {
        if (!_fields.TryGetValue(name, out var c)) return;
        if (c is TextBox t) { t.Focus(); t.SelectAll(); }
        else if (c is ChoiceGroup g) g.FocusChosen();
        else if (c is ChoiceRow r) r.FocusBox();
    }

    /// <summary>The first thing to answer gets the keyboard.</summary>
    public bool FocusFirst()
    {
        foreach (Control c in Controls)
        {
            if (c is ChoiceGroup g) { g.FocusChosen(); return true; }
            if (c is ChoiceRow r) { r.FocusBox(); return true; }
            if (c is TextBox t) { t.Focus(); return true; }
        }
        return false;
    }
}
