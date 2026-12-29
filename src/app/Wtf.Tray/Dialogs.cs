using System.ComponentModel;
using System.Globalization;

namespace Wtf.Tray;

/// <summary>What the two dialogs share: fixed size, on top, in the middle, as large as what is in them.</summary>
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

    /// <summary>The buttons; the end of the layout.</summary>
    protected void AddButtons(string ok)
    {
        var buttons = new FlowLayoutPanel { FlowDirection = FlowDirection.RightToLeft, AutoSize = true, Dock = DockStyle.Fill };
        var cancel = new Button { Text = "Cancel", AutoSize = true, DialogResult = DialogResult.Cancel };
        var start = new Button { Text = ok, AutoSize = true, DialogResult = DialogResult.OK };
        buttons.Controls.Add(cancel);
        buttons.Controls.Add(start);
        AddWide(buttons);
        (AcceptButton, CancelButton) = (start, cancel);
        ResumeLayout(false);
        PerformLayout();
    }

    protected static Label NewLabel(string text = "", bool grey = false) => new()
    {
        Text = text, AutoSize = true, MaximumSize = new Size(520, 0), Anchor = AnchorStyles.Left, Margin = new Padding(3, 6, 3, 3),
        ForeColor = grey ? SystemColors.GrayText : SystemColors.ControlText, UseMnemonic = false,
    };
}

internal sealed class BenchmarkDialog : TrayDialog
{
    readonly TextBox name = new() { Width = 260, MaxLength = 100, AccessibleName = "Name" };
    readonly ComboBox game = new() { Width = 260, MaxLength = 64, DropDownStyle = ComboBoxStyle.DropDown, AccessibleName = "Game" };
    readonly NumericUpDown length = new() { Maximum = 7200, Width = 80, AccessibleName = "Length in seconds" };
    readonly NumericUpDown delay = new() { Maximum = 600, Width = 80, AccessibleName = "Delay in seconds" };
    readonly TextBox notes = new() { Width = 260, MaxLength = 500, AccessibleName = "Notes" };

    /// <param name="games">The programs with a window, to choose from.</param>
    public BenchmarkDialog(BenchmarkDefaults defaults, IReadOnlyList<string> games) : base("Start a benchmark", 3)
    {
        name.Text = defaults.Name;
        game.Items.AddRange([.. games]);
        game.Text = defaults.Game;
        length.Value = defaults.DurationSeconds;
        delay.Value = defaults.DelaySeconds;
        Row("Name", name, "same name before and after a change, to compare");
        Row("Game", game, "its program, from the list (optional): FPS comes from it");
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
        var request = BenchmarkRequest.Create(name.Text, notes.Text, game.Text, (int)length.Value, (int)delay.Value);
        if (request.Game.Length > 0)
        {
            if (GameNames.Resolve(request.Game, Running()) is { } found)
            {
                request = request.WithGame(found);
            }
            else if (!StartAnyway($"No program named '{request.Game}' is running. This is the program's name, which is often not the game's title: "
                + "start the game and pick it from the list.\n\nStart the benchmark anyway? It has FPS only if that program starts during the delay."))
            {
                return false;
            }
        }

        Request = request;
        return true;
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
