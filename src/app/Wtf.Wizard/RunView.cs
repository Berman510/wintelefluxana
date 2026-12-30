using System.Diagnostics;
using System.Text;
using System.Windows.Forms.Automation;

namespace Wtf.Wizard;

/// <summary>
/// The page of a run: what it is doing now and its log, then how it ended. The log is a plain read-only text box:
/// selectable, readable by screen readers, and copied whole with one button.
/// </summary>
internal sealed class RunView : TableLayoutPanel
{
    private const string DoneStep = "Done";

    private readonly Label _title;
    private readonly Label _text;
    private readonly ProgressBar _bar;
    private readonly FlowLayoutPanel _buttons;
    private readonly TextBox _log;
    private readonly System.Windows.Forms.Timer _clock = new() { Interval = 1000 };
    private readonly Stopwatch _elapsed = new();
    private readonly List<LogLine> _lines = [];
    private readonly SetupAction _action;
    private readonly int _dpi;
    private readonly string _asks;      // what the person may have to answer in another program's window while this runs
    private string _step = "Starting";

    public RunView(bool planOnly, SetupAction action, string asks, Font font, Size size, int dpi)
    {
        PlanOnly = planOnly;
        _action = action;
        _asks = asks;
        _dpi = dpi;
        Size = size;
        Dock = DockStyle.Fill;
        BackColor = Theme.Page;
        ColumnCount = 1;
        ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        Padding = new Padding(Px(28), Px(16), Px(28), Px(16));
        AutoScroll = true;
        AccessibleRole = AccessibleRole.Grouping;
        AccessibleName = "Progress";

        _title = new Label { AutoSize = true, UseMnemonic = false, Font = new Font(font.FontFamily, font.Size * 1.45f, FontStyle.Bold), ForeColor = Theme.Ink, Margin = new Padding(0, 0, 0, Px(8)), LiveSetting = AutomationLiveSetting.Polite };
        _text = new Label { AutoSize = true, UseMnemonic = false, Font = new Font(font.FontFamily, font.Size * 1.05f), ForeColor = Theme.Body, Margin = new Padding(0, 0, 0, Px(10)) };
        _bar = new ProgressBar { Style = ProgressBarStyle.Marquee, Height = Px(8), Anchor = AnchorStyles.Left | AnchorStyles.Right, Margin = new Padding(0, 0, 0, Px(12)), AccessibleName = "Setup is working" };
        _buttons = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Margin = Padding.Empty, Visible = false };
        _log = new TextBox
        {
            Multiline = true, ReadOnly = true, WordWrap = true, ScrollBars = ScrollBars.Vertical, Font = new Font("Consolas", font.Size), BackColor = Theme.Card, ForeColor = Theme.Ink,
            Dock = DockStyle.Fill, MinimumSize = new Size(0, Px(120)), Margin = Padding.Empty, AccessibleName = "Log", TabStop = true,
        };
        for (var i = 0; i < 4; i++) RowStyles.Add(new RowStyle(SizeType.AutoSize));
        RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        Controls.AddRange([_title, _text, _bar, _buttons, _log]);
        _clock.Tick += (_, _) => ShowProgress();
    }

    public bool PlanOnly { get; }
    public SetupResult? Result { get; private set; }

    public string TitleText => _title.Text;
    public string BodyText => _text.Text;

    private int Px(int logical) => logical.Px(_dpi);

    public void Start()
    {
        _elapsed.Start();
        _clock.Start();
        _title.Text = Heading();
        ShowProgress();
    }

    public void Add(LogLine line)
    {
        if (IsDisposed) return;
        _lines.Add(line);
        _log.AppendText((_log.TextLength == 0 ? "" : Environment.NewLine) + line.Display);
        if (line.Step is { } step && step != _step && Result is null)
        {
            _step = step;
            _title.Text = Heading();
            if (IsHandleCreated) _title.AccessibilityObject.RaiseLiveRegionChanged();
        }
    }

    private string Heading() => PlanOnly ? "Working out what would be done" : _step.TrimEnd('.') + "...";

    private void ShowProgress() =>
        _text.Text = $"{(_asks.Length > 0 ? _asks + "\n" : "")}{(PlanOnly ? "Nothing is changed." : "This can take several minutes, longer when programs have to be downloaded.")} {_elapsed.Elapsed:m\\:ss} so far.";

    /// <param name="again">Runs it once more; null when that is not offered.</param>
    public void Finish(SetupResult result, WizardShell shell, Action? again)
    {
        Result = result;
        _clock.Stop();
        _elapsed.Stop();
        SuspendLayout();
        _bar.Visible = false;
        _title.Text = Wording.ResultTitle(result, PlanOnly, _action);
        _title.ForeColor = result.Ok ? Theme.Good : Theme.Problem;
        _text.Text = Explain(result);
        AccessibleName = "Result";

        if (result.Text("dashboardUrl") is { } url && SetupModel.AddressProblem(url, "") is null) AddButton("&Open the dashboard", () => shell.Open(url));
        if (result.Text("outputDir") is { } folder) AddButton("Open the &folder", () => shell.Open(folder));
        Button copy = null!;
        copy = AddButton("&Copy the log", () => copy.Text = shell.Copy(LogText()) ? "Copied" : "The clipboard is busy: try again");
        if (again is not null) AddButton("&Try again", again);
        _buttons.Visible = true;
        ResumeLayout(true);
        if (IsHandleCreated) _title.AccessibilityObject.RaiseLiveRegionChanged();
    }

    private string Explain(SetupResult r)
    {
        var text = new StringBuilder(r.Message);
        if (r.ExitCode == SetupResult.StoppedByUser && !PlanOnly && _action != SetupAction.Generate) text.Append(" The install is unfinished: run setup again to complete it.");
        var warnings = _lines.Count(l => l.Level == LogLevel.Warn);
        if (warnings > 0) text.Append($"\n{(warnings == 1 ? "There is 1 warning" : $"There are {warnings} warnings")} in the log.");
        // The installer's own last words: where things are, and what is left to do.
        if (r.Ok && !PlanOnly)
        {
            var done = _lines.FindLastIndex(l => l.Step is { } s && s.StartsWith(DoneStep, StringComparison.Ordinal));
            foreach (var l in done < 0 ? [] : _lines.Skip(done + 1).Where(l => l.Text.Trim().Length > 0).Take(10)) text.Append('\n').Append(l.Text.Trim());
        }
        return text.ToString();
    }

    /// <summary>How it ended and all it wrote. The script has blanked out every password and token already.</summary>
    public string LogText() => string.Join(Environment.NewLine, new[] { TitleText, Result?.Message ?? "", "" }.Concat(_lines.Select(l => l.Display)));

    private Button AddButton(string text, Action click)
    {
        var b = new Button { Text = text, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(Px(10), Px(4), Px(10), Px(4)), Margin = new Padding(0, 0, Px(8), Px(12)), UseVisualStyleBackColor = true };
        b.Click += (_, _) => click();
        _buttons.Controls.Add(b);
        return b;
    }

    public void FocusLog() => _log.Focus();

    public void FocusTitle(Button fallback)
    {
        if (_buttons.Controls.Count > 0) _buttons.Controls[0].Focus(); else fallback.Focus();
        AutoScrollPosition = Point.Empty;      // the outcome first, also in a low window
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) _clock.Dispose();
        base.Dispose(disposing);
    }
}
