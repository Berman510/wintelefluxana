using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>
/// The 2.0 setup wizard: the 1.x script menus (Install-Wizard.ps1) as clickable, branded screens.
/// It walks the same flow — what to do, options, case display, summary — and records the choices,
/// but as a 2.0 design prototype it changes nothing on this PC; the installer that applies them
/// arrives with 2.0. Colours and the logo come from <see cref="Brand"/>.
/// </summary>
internal sealed class WizardForm : Form
{
    public const int StepCount = 6;

    private const int LeftMargin = 28;   // content is positioned explicitly; no container padding
    private const int RowGap = 8;

    private static readonly string[] StepTitles =
        ["Welcome", "What do you want to do?", "Options", "Case display dashboard", "Summary", "Ready"];

    private static readonly (string Key, string Title, string Desc, bool On)[] AllOptions =
    [
        ("presentmon", "Gaming panels (FPS, frame times)", "needs HWiNFO PresentMon support; kept even if no game is running now", true),
        ("wireview", "GPU power connector panels", "Thermal Grizzly WireView Pro II (added automatically when detected)", true),
        ("diskbuffer", "Keep unsent data on disk", "survives Telegraf restarts during an InfluxDB outage; more disk writes", false),
        ("tray", "Tray icon", "collector health, dashboard links, pause/resume and benchmarks in the notification area, for the signed-in user", true),
        ("staypaused", "Stay paused after a restart", "a pause from the tray lasts until you resume it, also across restarts", true),
        ("framecapture", "Exact benchmark FPS (frame capture)", "every frame with Intel PresentMon (MIT, signed): 1% lows, frame times, stutters", false),
        ("trayallusers", "Tray icon for every user", "everyone who signs in to this PC gets the tray, with benchmarks and exports; unticked: only the signed-in user", false),
    ];

    private static readonly Color Ink = Color.FromArgb(0x14, 0x20, 0x2e);
    private static readonly Color Body = Color.FromArgb(0x33, 0x44, 0x55);
    private static readonly Color Muted = Color.FromArgb(0x5a, 0x6b, 0x7d);

    private readonly Dictionary<string, bool> _options = new();
    private string _action = "local";
    private string _caseDisplay = "Wide";
    private readonly List<ChoiceRow> _radioGroup = [];

    private int _step;
    private readonly Panel _body;
    private readonly Label _stepLabel;
    private readonly Button _back;
    private readonly Button _next;

    public WizardForm()
    {
        Text = "wintelefluxana setup";
        Icon = Brand.CreateIcon(32);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(700, 560);
        BackColor = Color.White;
        Font = new Font("Segoe UI", 9f);

        foreach (var o in AllOptions) _options[o.Key] = o.On;

        var header = new Panel { Dock = DockStyle.Top, Height = 84 };
        header.Paint += (s, e) => Brand.DrawHeader(e.Graphics, header.ClientRectangle, "wintelefluxana", "Gaming PC telemetry setup");

        _body = new Panel { Dock = DockStyle.Fill, AutoScroll = true, BackColor = Color.White };

        var footer = new Panel { Dock = DockStyle.Bottom, Height = 64 };
        _stepLabel = new Label { AutoSize = true, Location = new Point(LeftMargin, 24), ForeColor = Muted };
        _back = new Button { Text = "< Back", Size = new Size(92, 32), Location = new Point(404, 16) };
        _next = new Button
        {
            Text = "Next >",
            Size = new Size(100, 32),
            Location = new Point(504, 16),
            FlatStyle = FlatStyle.Flat,
            BackColor = Brand.BarBlue,
            ForeColor = Color.White,
        };
        _next.FlatAppearance.BorderSize = 0;
        _next.FlatAppearance.MouseOverBackColor = Brand.BarSolid;
        var cancel = new Button { Text = "Cancel", Size = new Size(92, 32), Location = new Point(612, 16), DialogResult = DialogResult.Cancel };
        footer.Controls.AddRange([_stepLabel, _back, _next, cancel]);

        _back.Click += (_, _) => GoToStep(_step - 1);
        _next.Click += OnNext;
        cancel.Click += (_, _) => Close();

        // Dock order: the fill body is added first so the top header and bottom footer dock around it.
        Controls.Add(_body);
        Controls.Add(footer);
        Controls.Add(header);
        GoToStep(0);
    }

    private void OnNext(object? s, EventArgs e)
    {
        if (_step >= StepCount - 1) Close();
        else GoToStep(_step + 1);
    }

    /// <summary>Navigates to a step (public so the snapshot mode can walk the wizard).</summary>
    public void GoToStep(int step)
    {
        _step = Math.Clamp(step, 0, StepCount - 1);
        _radioGroup.Clear();
        _body.SuspendLayout();
        _body.Controls.Clear();
        _body.AutoScrollPosition = Point.Empty;

        switch (_step)
        {
            case 0: BuildWelcome(); break;
            case 1: BuildWhatToDo(); break;
            case 2: BuildOptions(); break;
            case 3: BuildCaseDisplay(); break;
            case 4: BuildSummary(); break;
            case 5: BuildDone(); break;
        }

        _stepLabel.Text = $"{_step + 1} of {StepCount}  ·  {StepTitles[_step]}";
        _back.Enabled = _step > 0;
        _next.Text = _step >= StepCount - 1 ? "Finish" : "Next >";
        _body.ResumeLayout();
    }

    // Leaves room for the scroll bar a long step gets: rows are laid out before it appears, and a row
    // wrapped for the wider body would be cut at its right edge once it does.
    private int RowWidth => Math.Max(320, _body.ClientSize.Width - (_body.VerticalScroll.Visible ? 0 : SystemInformation.VerticalScrollBarWidth) - 2 * LeftMargin);

    private Label Heading(string text) => new()
    {
        Text = text,
        AutoSize = true,
        Font = new Font("Segoe UI", 13f, FontStyle.Bold),
        ForeColor = Ink,
        Location = new Point(LeftMargin, 14),
    };

    private Label Paragraph(string text, int y, float size = 9.75f, int width = 600) => new()
    {
        Text = text,
        AutoSize = true,
        MaximumSize = new Size(width, 0),
        Font = new Font("Segoe UI", size),
        ForeColor = Body,
        Location = new Point(LeftMargin, y),
    };

    /// <summary>Where content starts under the step's heading (the last control added): measured, so
    /// a heading that is taller at high display scaling does not overlap the rows.</summary>
    private int BelowHeading()
    {
        var heading = _body.Controls[_body.Controls.Count - 1];
        return heading.Top + heading.GetPreferredSize(Size.Empty).Height + 12;
    }

    private void AddRow(ChoiceRow row, int y)
    {
        row.Location = new Point(LeftMargin, y);
        row.LayoutFor(RowWidth);
        row.Anchor = AnchorStyles.Top | AnchorStyles.Left;   // the dialog is fixed-size; the width already leaves room for the scroll bar
        _body.Controls.Add(row);
    }

    private void BuildWelcome()
    {
        var title = new Label
        {
            Text = "Welcome to wintelefluxana",
            AutoSize = true,
            Font = new Font("Segoe UI", 16f, FontStyle.Bold),
            ForeColor = Ink,
            Location = new Point(LeftMargin, 24),
        };
        var tagline = new Label
        {
            Text = "Gaming PC telemetry: HWiNFO64 → Telegraf → InfluxDB → Grafana.",
            AutoSize = true,
            Font = new Font("Segoe UI", 10.5f),
            ForeColor = Body,
        };
        tagline.Top = title.Top + title.GetPreferredSize(Size.Empty).Height + 8;
        tagline.Left = LeftMargin;
        var body = Paragraph(
            "This setup asks a few questions and installs everything needed to watch this PC's temperature, " +
            "clocks, power and gaming performance.\n\n" +
            "2.0 replaces the old script menus with these screens. This is a design prototype: it records your " +
            "choices but makes no changes to this PC.", tagline.Top + tagline.GetPreferredSize(Size.Empty).Height + 16);
        _body.Controls.AddRange([title, tagline, body]);
    }

    private void BuildWhatToDo()
    {
        _body.Controls.Add(Heading("What do you want to do?"));
        var actions = new (string Id, string Title, string Desc)[]
        {
            ("local", "Install InfluxDB + Grafana on this PC", "recommended for a first install"),
            ("remote", "Send to an existing InfluxDB server", "if you already run InfluxDB + Grafana elsewhere"),
            ("generate", "Only generate the files", "Telegraf config + dashboard; installs nothing (no admin needed)"),
        };
        var y = BelowHeading();
        foreach (var a in actions)
        {
            var row = new ChoiceRow(a.Title, a.Desc, multi: false, selected: a.Id == _action);
            row.Changed += on =>
            {
                if (!on) return;
                foreach (var other in _radioGroup) other.SetChecked(other == row);
                _action = a.Id;
            };
            _radioGroup.Add(row);
            AddRow(row, y);
            y += row.Height + RowGap;
        }

        var note = Paragraph("An existing install also offers change, upgrade and repair here, pre-filled from its recorded settings.", y + 8, 9f);
        note.ForeColor = Muted;
        _body.Controls.Add(note);
    }

    private void BuildOptions()
    {
        _body.Controls.Add(Heading("Options"));
        var shown = AllOptions.Where(o => _action != "generate" || o.Key is "presentmon" or "wireview" or "diskbuffer");
        var y = BelowHeading();
        foreach (var o in shown)
        {
            var row = new ChoiceRow(o.Title, o.Desc, multi: true, selected: _options[o.Key]);
            row.Changed += on => _options[o.Key] = on;
            AddRow(row, y);
            y += row.Height + RowGap;
        }

        if (_action == "generate")
        {
            var note = Paragraph("Generating files only skips the tray and benchmark extras.", y + 8, 9f);
            note.ForeColor = Muted;
            _body.Controls.Add(note);
        }
    }

    private void BuildCaseDisplay()
    {
        _body.Controls.Add(Heading("Case display dashboard"));
        var shapes = new (string Id, string Title, string Desc)[]
        {
            ("Wide", "Wide", "one row of large tiles: bar screens such as 1920x480"),
            ("Tall", "Tall", "one column: the same screens mounted upright"),
            ("Small", "Small", "two rows: 800x480 / 1024x600 panels, tablets"),
            ("None", "None", "only the full dashboard"),
        };
        var y = BelowHeading();
        foreach (var s in shapes)
        {
            var row = new ChoiceRow(s.Title, s.Desc, multi: false, selected: s.Id == _caseDisplay);
            row.Changed += on =>
            {
                if (!on) return;
                foreach (var other in _radioGroup) other.SetChecked(other == row);
                _caseDisplay = s.Id;
            };
            _radioGroup.Add(row);
            AddRow(row, y);
            y += row.Height + RowGap;
        }
    }

    private void BuildSummary()
    {
        _body.Controls.Add(Heading("Summary"));
        var actionTitle = _action switch
        {
            "local" => "Install InfluxDB + Grafana on this PC",
            "remote" => "Send to an existing InfluxDB server",
            "generate" => "Only generate the files",
            _ => _action,
        };
        var relevant = AllOptions.Where(o => _action != "generate" || o.Key is "presentmon" or "wireview" or "diskbuffer");
        var optionsText = string.Join(", ", relevant.Where(o => _options[o.Key]).Select(o => o.Title));
        if (optionsText.Length == 0) optionsText = "none";

        var rows = new (string Key, string Value)[]
        {
            ("Action", actionTitle),
            ("Options", optionsText),
            ("Case display", _caseDisplay),
        };
        var y = BelowHeading();
        foreach (var (key, value) in rows)
        {
            var k = new Label { Text = key, AutoSize = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold), ForeColor = Ink, Location = new Point(LeftMargin, y) };
            var v = new Label { Text = value, AutoSize = true, MaximumSize = new Size(500, 0), Font = new Font("Segoe UI", 9.5f), ForeColor = Body, Location = new Point(LeftMargin + 130, y) };
            _body.Controls.Add(k);
            _body.Controls.Add(v);
            y += Math.Max(k.PreferredHeight, v.GetPreferredSize(new Size(500, 0)).Height) + 12;
        }
    }

    private void BuildDone()
    {
        var ring = new Panel { Size = new Size(56, 56), Location = new Point(LeftMargin, 24), BackColor = Color.Transparent };
        ring.Paint += (s, e) =>
        {
            e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            using var fill = new SolidBrush(Brand.StatusGreen);
            e.Graphics.FillEllipse(fill, 2, 2, 52, 52);
            using var pen = new Pen(Color.White, 5) { StartCap = System.Drawing.Drawing2D.LineCap.Round, EndCap = System.Drawing.Drawing2D.LineCap.Round };
            e.Graphics.DrawLines(pen, [new Point(16, 29), new Point(25, 38), new Point(41, 20)]);
        };
        var title = new Label
        {
            Text = "Your choices are recorded",
            AutoSize = true,
            Font = new Font("Segoe UI", 15f, FontStyle.Bold),
            ForeColor = Ink,
            Location = new Point(LeftMargin + 72, 32),
        };
        var body = Paragraph(
            "This is a 2.0 design prototype: it shows the new graphical setup and makes no changes to this PC. " +
            "The installer that applies these choices arrives with 2.0.\n\n" +
            "Until then, the 1.x setup (install.ps1) still installs everything.", 96);
        body.Location = new Point(LeftMargin + 72, 96);
        _body.Controls.AddRange([ring, title, body]);
    }
}