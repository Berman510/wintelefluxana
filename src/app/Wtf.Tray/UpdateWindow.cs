using System.ComponentModel;
using System.Windows.Forms.Automation;
using Wtf.Branding;

namespace Wtf.Tray;

/// <summary>The update window: the tray's, which says whether there is an update, and the one of the update itself, which runs as
/// administrator. It shows an <see cref="UpdateView"/> and says what was chosen; it decides nothing.</summary>
internal sealed class UpdateWindow : Form
{
    const int ContentWidth = 440;

    // One for all: an icon made from a picture is never given back.
    static readonly Icon Logo = Brand.CreateIcon(32);

    readonly Label heading = new() { AutoSize = true, UseMnemonic = false, MaximumSize = new Size(ContentWidth, 0), Margin = new Padding(20, 16, 20, 4), LiveSetting = AutomationLiveSetting.Polite };
    readonly Label text = NewText();
    readonly Label problem = NewText();
    readonly LinkLabel link = new() { AutoSize = true, UseMnemonic = false, MaximumSize = new Size(ContentWidth, 0), Margin = new Padding(20, 6, 20, 6), TabIndex = 0 };
    readonly ProgressBar bar = new() { Height = 10, Anchor = AnchorStyles.Left | AnchorStyles.Right, Margin = new Padding(22, 8, 22, 6), AccessibleName = "Progress" };
    readonly Button action = NewButton(1);
    readonly Button close = NewButton(2);
    UpdateView view = new("", "");
    bool dismissed;

    public UpdateWindow()
    {
        SuspendLayout();
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        Text = "wintelefluxana update";
        Icon = Logo;
        Font = new Font("Segoe UI", 9f);
        heading.Font = new Font("Segoe UI Semibold", 12f);
        problem.ForeColor = Color.Firebrick;
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = SystemColors.Window;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;

        var header = new Panel { Height = 64, MinimumSize = new Size(ContentWidth + 40, 64), Dock = DockStyle.Fill, Margin = Padding.Empty };
        header.Paint += (_, e) => Brand.DrawHeader(e.Graphics, header.ClientRectangle, "wintelefluxana", "Update");
        var buttons = new FlowLayoutPanel
        {
            FlowDirection = FlowDirection.RightToLeft, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Fill, Margin = new Padding(0, 12, 0, 0),
            Padding = new Padding(12, 10, 12, 10), BackColor = SystemColors.Control,
        };
        buttons.Controls.AddRange([close, action]);
        var table = new TableLayoutPanel { ColumnCount = 1, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Fill };
        table.Controls.AddRange([header, heading, problem, text, link, bar, buttons]);
        Controls.Add(table);
        (AcceptButton, CancelButton) = (action, close);
        action.Click += (_, _) => Chosen?.Invoke();
        close.Click += (_, _) => Close();
        link.LinkClicked += (_, _) => LinkChosen?.Invoke();
        ResumeLayout(false);
        PerformLayout();
    }

    /// <summary>The button that goes on was chosen.</summary>
    public event Action? Chosen;

    public event Action? LinkChosen;

    /// <summary>Somebody wants to close the window: false keeps it open, for whoever says so to close it later.</summary>
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Func<bool> Closable { get; set; } = () => true;

    public UpdateView View => view;

    public void Show(UpdateView next)
    {
        var before = view;
        view = next;
        SuspendLayout();
        heading.Text = next.Heading;
        text.Text = next.Text;
        (problem.Text, problem.Visible) = (next.Problem ?? "", next.Problem is not null);
        (link.Text, link.Visible) = (next.ReleaseVersion is { } version ? $"What is new in version {version} (release page)" : "", next.ReleaseVersion is not null);
        bar.Visible = next.Busy;
        bar.Style = next.Percent is null ? ProgressBarStyle.Marquee : ProgressBarStyle.Continuous;
        bar.Value = Math.Clamp(next.Percent ?? 0, 0, 100);
        (action.Text, action.Visible, action.Enabled) = (next.Action ?? "", next.Action is not null, next.ActionEnabled);
        (close.Text, close.Enabled) = (next.Close, next.CanClose);
        ResumeLayout(true);
        if (before.Heading == next.Heading && before.Action == next.Action && before.Problem == next.Problem)
        {
            return;      // the same, further on: the keyboard stays where it is
        }

        ActiveControl = next is { Action: not null, ActionEnabled: true } ? action : close;
        if (IsHandleCreated)
        {
            heading.AccessibilityObject.RaiseLiveRegionChanged();
        }
    }

    /// <summary>Closes the window without asking whether it may.</summary>
    public void Dismiss()
    {
        dismissed = true;
        Close();
    }

    /// <summary>In front of the other windows, also when it was minimized.</summary>
    public void ToFront()
    {
        if (WindowState == FormWindowState.Minimized)
        {
            WindowState = FormWindowState.Normal;
        }

        Show();
        Activate();
        BringToFront();
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        // Windows does not wait for a window when it shuts down.
        if (!dismissed && e.CloseReason == CloseReason.UserClosing && !(view.CanClose && Closable()))
        {
            e.Cancel = true;
        }

        base.OnFormClosing(e);
    }

    static Label NewText() => new() { AutoSize = true, UseMnemonic = false, MaximumSize = new Size(ContentWidth, 0), Margin = new Padding(20, 4, 20, 6) };

    static Button NewButton(int tab) => new() { AutoSize = true, MinimumSize = new Size(96, 30), Padding = new Padding(8, 0, 8, 0), Margin = new Padding(8, 0, 0, 0), UseVisualStyleBackColor = true, UseMnemonic = false, TabIndex = tab };
}
