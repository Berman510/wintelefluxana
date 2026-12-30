using System.ComponentModel;
using System.Globalization;

namespace Wtf.Tray;

/// <summary>What the dialogs share: fixed size, on top, in the middle, as large as what is in them.</summary>
internal abstract class TrayDialog : Form
{
    protected TrayDialog(string title, int columns)
    {
        SuspendLayout();
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        Text = $"{title} - wintelefluxana";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = ShowIcon = false;
        StartPosition = FormStartPosition.CenterScreen;
        TopMost = true;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Padding = new Padding(10);
        Table = new TableLayoutPanel { ColumnCount = columns, AutoSize = true, Dock = DockStyle.Fill };
        Controls.Add(Table);
    }

    protected TableLayoutPanel Table { get; }

    /// <summary>Shows what is wrong with what was typed; the dialog stays open.</summary>
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Action<string> Warn { get; init; } = _ => { };

    /// <summary>What the OK button accepts, or false to keep the dialog open.</summary>
    protected abstract bool Accept();

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (DialogResult == DialogResult.OK)
        {
            try
            {
                e.Cancel = !Accept();
            }
            catch (InvalidRequestException ex)
            {
                Warn(ex.Message);
                e.Cancel = true;
            }
        }

        base.OnFormClosing(e);
    }

    protected void AddWide(Control control)
    {
        Table.Controls.Add(control);
        Table.SetColumnSpan(control, Table.ColumnCount);
    }

    /// <summary>The buttons; the end of the layout. Returns the OK button.</summary>
    protected Button AddButtons(string ok)
    {
        var buttons = new FlowLayoutPanel { FlowDirection = FlowDirection.RightToLeft, AutoSize = true, Dock = DockStyle.Fill };
        var cancel = new Button { Text = "Cancel", AutoSize = true, DialogResult = DialogResult.Cancel };
        var start = new Button { Text = ok, AutoSize = true, DialogResult = DialogResult.OK, UseMnemonic = false };
        buttons.Controls.Add(cancel);
        buttons.Controls.Add(start);
        AddWide(buttons);
        (AcceptButton, CancelButton) = (start, cancel);
        ResumeLayout(false);
        PerformLayout();
        return start;
    }

    protected static Label NewLabel(string text = "", bool grey = false) => new()
    {
        Text = text, AutoSize = true, MaximumSize = new Size(520, 0), Anchor = AnchorStyles.Left, Margin = new Padding(3, 6, 3, 3),
        ForeColor = grey ? SystemColors.GrayText : SystemColors.ControlText, UseMnemonic = false,
    };
}

internal sealed class BenchmarkDialog : TrayDialog
{
    /// <summary>The first entry of the list of games, for no name at all.</summary>
    internal const string Detect = "Detect automatically";

    readonly bool capturesFrames;
    readonly TextBox name = new() { Width = 260, MaxLength = 100, AccessibleName = "Name" };
    readonly ComboBox game = new() { Width = 260, MaxLength = 64, DropDownStyle = ComboBoxStyle.DropDown, AccessibleName = "Game" };
    readonly NumericUpDown length = new() { Maximum = 7200, Width = 80, AccessibleName = "Length in seconds" };
    readonly NumericUpDown delay = new() { Maximum = 600, Width = 80, AccessibleName = "Delay in seconds" };
    readonly TextBox notes = new() { Width = 260, MaxLength = 500, AccessibleName = "Notes" };

    /// <param name="games">The programs with a window, to choose from.</param>
    public BenchmarkDialog(BenchmarkDefaults defaults, IReadOnlyList<string> games) : base("Start a benchmark", 3)
    {
        name.Text = defaults.Name;
        capturesFrames = defaults.CapturesFrames;

        // The last game is chosen again only while it runs: else it may be a launcher that is closed, or another game. It stays in the list.
        var runs = games.FirstOrDefault(g => g.Equals(defaults.Game, StringComparison.OrdinalIgnoreCase));
        game.Items.AddRange([Detect, .. games, .. runs is null && defaults.Game.Length > 0 ? new[] { defaults.Game } : []]);
        game.Text = runs ?? Detect;
        length.Value = defaults.DurationSeconds;
        delay.Value = defaults.DelaySeconds;
        Row("Name", name, "same name before and after a change, to compare");
        Row("Game", game, "also finds games and tests that open later; or pick yours, or type its name");
        Row("Length (s)", length, "0 = until you stop it from this menu");
        Row("Delay (s)", delay, "time to switch to the game first");
        Row("Notes", notes, "optional, e.g. driver version or setting changed");
        AddButtons("Start (administrator)");
    }

    /// <summary>The running programs, to find the one that is meant.</summary>
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Func<IReadOnlyList<RunningProgram>> Running { get; init; } = () => [];

    /// <summary>Whether to start for a program that is not running.</summary>
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Func<string, bool> StartAnyway { get; init; } = _ => false;

    public BenchmarkRequest? Request { get; private set; }

    void Row(string label, Control control, string hint) => Table.Controls.AddRange([NewLabel(label), control, NewLabel(hint, grey: true)]);

    protected override bool Accept()
    {
        var typed = game.Text.Trim().Equals(Detect, StringComparison.OrdinalIgnoreCase) ? "" : game.Text;
        var request = BenchmarkRequest.Create(name.Text, notes.Text, typed, (int)length.Value, (int)delay.Value);
        if (request.Game.Length > 0)
        {
            if (GameNames.Resolve(request.Game, Running()) is { } found)
            {
                request = request.WithGame(found);
            }
            else if (!capturesFrames && !StartAnyway($"No program named '{request.Game}' is running. This is the program's name, which is often not the game's title: "
                + $"start the game and pick it from the list, or choose '{Detect}'.\n\nStart the benchmark anyway? It has FPS only if that program starts during the delay."))
            {
                return false;
            }
        }

        Request = request;
        return true;
    }
}

/// <summary>After a benchmark that recorded more than one program: which one was it? The likely one is chosen already, and keeping it
/// needs nothing more.</summary>
internal sealed class ChooseGameDialog : TrayDialog
{
    readonly BenchmarkChoice choice;
    readonly List<RadioButton> programs = [];

    public ChooseGameDialog(BenchmarkChoice choice) : base("Which one was the game?", 4)
    {
        this.choice = choice;
        AddWide(NewLabel($"More than one program drew frames during '{choice.Benchmark}'. Pick the one the result should be about: its FPS, and the temperatures, power and load while it was drawing."));
        Table.Controls.AddRange([Cell("Program", grey: true), Cell("Frames", grey: true), Cell("Drew for", grey: true), Cell("Average", grey: true)]);
        foreach (var p in choice.Programs)
        {
            var button = new RadioButton { Text = p.App, Tag = p.App, Checked = p.App == choice.Used, AutoSize = true, UseMnemonic = false, AutoEllipsis = true, MaximumSize = new Size(300, 0), Anchor = AnchorStyles.Left };
            button.AccessibleName = $"{p.App}, {Frames(p)} frames, {Seconds(p)}, {Fps(p)}";
            programs.Add(button);
            Table.Controls.AddRange([button, Cell(Frames(p)), Cell(Seconds(p)), Cell(Fps(p))]);
        }

        AddWide(NewLabel("If you pick another one, its result is worked out from the recorded frames and replaces this one. You can also do that later, from the tray's menu.", grey: true));
        var ok = AddButtons(Verb());
        programs.ForEach(b => b.CheckedChanged += (_, _) => ok.Text = Verb());
    }

    /// <summary>The chosen program.</summary>
    public string App => (string)programs.First(b => b.Checked).Tag!;

    protected override bool Accept() => true;

    string Verb() => App == choice.Used ? "Keep this result" : "Use the other one (administrator)";

    static string Frames(RecordedProgram p) => p.Frames.ToString("N0", CultureInfo.CurrentCulture);

    static string Seconds(RecordedProgram p) => p.Seconds >= 90 ? string.Create(CultureInfo.CurrentCulture, $"{p.Seconds / 60:0.0} min") : string.Create(CultureInfo.CurrentCulture, $"{p.Seconds:0} s");

    static string Fps(RecordedProgram p) => string.Create(CultureInfo.CurrentCulture, $"{p.Fps:0} FPS");

    static Label Cell(string text, bool grey = false)
    {
        var cell = NewLabel(text, grey);
        cell.Margin = new Padding(3, 6, 20, 3);
        return cell;
    }
}

internal sealed class ExportDialog : TrayDialog
{
    readonly ExportQuestion question;
    readonly TextBox from = new() { Width = 300, MaxLength = 60, AccessibleName = "From" };
    readonly TextBox to = new() { Width = 300, MaxLength = 60, AccessibleName = "To" };
    readonly Label fromSeen = NewLabel(grey: true), toSeen = NewLabel(grey: true), window = NewLabel();
    readonly RadioButton full = new()
    {
        AutoSize = true, Text = "Full (for your own analysis): everything recorded, with this PC's name and event messages. Do not post it.",
    };

    public ExportDialog(ExportQuestion question) : base(question.Title, 2)
    {
        this.question = question;
        (from.Text, to.Text) = (question.From, question.To);
        Table.Controls.AddRange([NewLabel("From"), from, NewLabel(), fromSeen, NewLabel("To"), to, NewLabel(), toSeen]);
        AddWide(NewLabel("For example: 30 minutes ago, now, yesterday at 10pm, last monday 22:30, 2026-12-08 21:14", grey: true));
        AddWide(window);
        var kinds = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, AutoSize = true, Margin = new Padding(0, 6, 0, 0) };
        kinds.Controls.Add(new RadioButton
        {
            AutoSize = true, Checked = true,
            Text = "Shareable (for a vendor or a forum): hardware telemetry and event IDs; no names, serial numbers, messages or notes",
        });
        kinds.Controls.Add(full);
        AddWide(kinds);
        AddWide(NewLabel("Exports this PC's measurements, Windows events and markers, and an incident report, as one ZIP in your exports "
            + "folder. Reading InfluxDB needs administrator rights. Nothing is uploaded.", grey: true));
        from.TextChanged += (_, _) => ShowTimes();
        to.TextChanged += (_, _) => ShowTimes();
        AddButtons("Export (administrator)");
        ShowTimes();
    }

    public ExportRequest? Request { get; private set; }

    protected override bool Accept()
    {
        var now = DateTime.Now;
        Request = ExportRequest.Create(TypedTime.Parse(from.Text, now), TypedTime.Parse(to.Text, now), question.Label, full.Checked, new DateTimeOffset(now));
        return true;
    }

    /// <summary>Shown back as understood, while typing.</summary>
    void ShowTimes()
    {
        var now = DateTime.Now;
        window.Text = ExportRequest.DescribeWindow(Seen(from, fromSeen, now), Seen(to, toSeen, now));
    }

    static DateTime? Seen(TextBox typed, Label seen, DateTime now)
    {
        try
        {
            var t = TypedTime.Parse(typed.Text, now);
            (seen.Text, seen.ForeColor) = (t.ToString("dddd yyyy-MM-dd HH:mm:ss", CultureInfo.CurrentCulture), SystemColors.GrayText);
            return t;
        }
        catch (InvalidRequestException ex)
        {
            (seen.Text, seen.ForeColor) = (ex.Message, Color.Firebrick);
            return null;
        }
    }
}
