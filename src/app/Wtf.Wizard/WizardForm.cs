using System.Windows.Forms.Automation;
using Wtf.Branding;

namespace Wtf.Wizard;

/// <summary>
/// The setup wizard's window: the frame, the way through the pages, and the runs of the engine. The answers and what
/// follows from them are in <see cref="SetupModel"/>; what each page shows is in WizardForm.Pages.cs.
/// </summary>
internal sealed partial class WizardForm : Form
{
    private readonly ISetupEngine _engine;
    private readonly WizardShell _shell;
    private readonly string _setupFolder;
    private readonly SetupAction? _start;
    private readonly bool _now;

    private readonly Panel _header = new() { Dock = DockStyle.Top };
    private readonly Panel _body = new() { Dock = DockStyle.Fill, AutoScroll = true, TabIndex = 0 };
    private readonly TableLayoutPanel _footer = new() { Dock = DockStyle.Bottom, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 4, TabIndex = 1 };
    private readonly Label _status = new() { AutoSize = true, Anchor = AnchorStyles.Left, UseMnemonic = false, LiveSetting = AutomationLiveSetting.Polite };
    private readonly Button _back = new() { Text = "< &Back" };
    private readonly Button _next = new() { Text = "&Next >", FlatStyle = FlatStyle.Flat };
    private readonly Button _cancel = new() { Text = "Cancel" };

    private SetupModel? _model;
    private WizardPage _page;
    private PageLayout? _layout;
    private RunView? _run;
    private CancellationTokenSource? _work;
    private bool _installing;
    private bool _asking;
    private readonly int _builtFor;

    /// <param name="now">Upgrades at once when there is nothing to ask: what follows on an update that was confirmed in the tray.</param>
    public WizardForm(ISetupEngine engine, string setupFolder, SetupAction? start = null, WizardShell? shell = null, bool now = false)
    {
        _engine = engine;
        _setupFolder = setupFolder;
        _start = start;
        _now = now && start == SetupAction.Upgrade;
        _shell = shell ?? new WizardShell();

        Text = "wintelefluxana setup";
        Icon = Brand.CreateIcon(32);
        AutoScaleMode = AutoScaleMode.None;      // every measure below is taken for the screen the window is on
        StartPosition = FormStartPosition.CenterScreen;
        Font = new Font("Segoe UI", 9f);
        BackColor = Theme.Page;
        _body.BackColor = Theme.Page;
        _footer.BackColor = Theme.Card;
        _status.ForeColor = Theme.Muted;
        _next.BackColor = Theme.Button;
        _next.ForeColor = Theme.ButtonText;
        _next.FlatAppearance.BorderSize = 0;
        _next.FlatAppearance.MouseOverBackColor = Theme.ButtonHover;

        _header.Paint += (_, e) => Brand.DrawHeader(e.Graphics, _header.ClientRectangle, "wintelefluxana", "Gaming PC telemetry setup");
        _header.Resize += (_, _) => _header.Invalidate();
        _next.GotFocus += (_, _) => _next.FlatAppearance.BorderSize = 2;
        _next.LostFocus += (_, _) => _next.FlatAppearance.BorderSize = 0;
        _next.FlatAppearance.BorderColor = Theme.Ink;

        _footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        for (var i = 0; i < 3; i++) _footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _footer.Controls.AddRange([_status, _back, _next, _cancel]);

        _back.Click += (_, _) => Back();
        _next.Click += async (_, _) => await NextAsync();
        _cancel.Click += (_, _) => Cancel();
        AcceptButton = _next;
        CancelButton = _cancel;

        // The body first, so that the header and the footer dock around it.
        Controls.AddRange([_body, _footer, _header]);
        ApplyMetrics();
        ClientSize = new Size(LogicalToDeviceUnits(760), LogicalToDeviceUnits(640));
        _builtFor = DeviceDpi;
    }

    /// <summary>The result of the last run that changed something, for the program's exit code.</summary>
    public SetupResult? LastResult { get; private set; }

    public SetupModel? Model => _model;
    public ISetupEngine Engine => _engine;
    public WizardPage CurrentPage => _page;
    public PageLayout? CurrentLayout => _layout;
    public bool ShowsResult => _run is { Result: not null };

    private void ApplyMetrics()
    {
        var area = Screen.FromControl(this).WorkingArea;
        FitHeader();
        MinimumSize = new Size(Math.Min(LogicalToDeviceUnits(520), area.Width), Math.Min(LogicalToDeviceUnits(420), area.Height));
        MaximumSize = Size.Empty;
        _footer.Padding = new Padding(LogicalToDeviceUnits(28), LogicalToDeviceUnits(12), LogicalToDeviceUnits(20), LogicalToDeviceUnits(12));
        foreach (var b in (Button[])[_back, _next, _cancel])
        {
            b.AutoSize = true;
            b.MinimumSize = new Size(LogicalToDeviceUnits(96), LogicalToDeviceUnits(34));
            b.Padding = new Padding(LogicalToDeviceUnits(8), 0, LogicalToDeviceUnits(8), 0);
            b.Margin = new Padding(LogicalToDeviceUnits(8), 0, 0, 0);
        }
    }

    /// <summary>A low window (a panel in the case, a tablet, large scaling) gets a smaller header, and the page more of the room.</summary>
    private void FitHeader() => _header.Height = LogicalToDeviceUnits(ClientSize.Height < LogicalToDeviceUnits(540) ? 58 : 84);

    protected override void OnClientSizeChanged(EventArgs e)
    {
        base.OnClientSizeChanged(e);
        FitHeader();
    }

    /// <summary>The window moved to a screen with another scaling: every measure again, then the page.</summary>
    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        base.OnDpiChanged(e);
        ApplyMetrics();
        if (_model is not null && _run is null && _work is null && _layout is not null) ShowPage(_page);
    }

    protected override void OnLoad(EventArgs e)
    {
        if (DeviceDpi != _builtFor)
        {
            ApplyMetrics();
            ClientSize = new Size(LogicalToDeviceUnits(760), LogicalToDeviceUnits(640));
        }
        // Never larger than the screen it opens on.
        var area = Screen.FromControl(this).WorkingArea;
        if (Width > area.Width || Height > area.Height) Bounds = Rectangle.Intersect(area, new Rectangle(area.Location, new Size(Math.Min(Width, area.Width), Math.Min(Height, area.Height))));
        base.OnLoad(e);
    }

    protected override async void OnShown(EventArgs e)
    {
        base.OnShown(e);
        if (_model is null) await LoadAsync();
    }

    /// <summary>Goes on from a made-up PC instead of looking at this one (snapshots, tests).</summary>
    public void UseSample(SetupState state) => _model = new SetupModel(state, _start);

    // ---- the way through the pages
    /// <summary>Looks at this PC and shows the first question.</summary>
    public async Task LoadAsync()
    {
        ShowMessage("Looking at this PC", "Setup reads what is installed and how. This takes a few seconds and changes nothing.", busy: true);
        var r = await RunQuietlyAsync(new SetupRequest("state"), "Looking at this PC...");
        if (r is null) return;
        if (!r.Ok) { ShowMessage("Setup cannot start", r.Message.Length > 0 ? r.Message : "This PC could not be read.", busy: false, ("&Try again", async () => await LoadAsync())); return; }
        _model = new SetupModel(new SetupState(r.Data), _start);
        // Chosen already, before Windows asked for administrator rights: on to the next question.
        var pages = _model.Pages();
        ShowPage(_start is { } s && s != SetupAction.Manage && _model.Action == s && pages.Count > 1 ? pages[1] : WizardPage.Action);
        // Whatever is still a question (which sensors, trust in a development build, a closed HWiNFO) is asked as always.
        if (_now && _page == WizardPage.Summary && !_model.NeedsElevation && _model.Check(WizardPage.Summary) is null) await ApplyAsync(planOnly: false);
    }

    public void ShowPage(WizardPage page, string? focus = null)
    {
        _page = page;
        _run = null;
        var layout = new PageLayout(PageTitle(page), Font, _body.ClientSize.Width, DeviceDpi);
        BuildPage(layout, page);
        Show(layout);
        var pages = _model!.Pages();
        SetStatus($"Step {IndexOf(pages, page) + 1} of {pages.Count}");
        SetButtons(back: page != WizardPage.Action, next: page == WizardPage.Summary ? ApplyLabel : "&Next >", cancel: "Cancel");
        if (focus is not null) layout.FocusField(focus);
        else if (!layout.FocusFirst()) _next.Focus();
    }

    /// <summary>Shows the page again after an answer that changes what is on it; the keyboard stays on that answer.</summary>
    private void Refresh(string answer) => BeginInvoke(() => { if (_run is null && _work is null) ShowPage(_page, answer); });

    private static int IndexOf(IReadOnlyList<WizardPage> pages, WizardPage page)
    {
        for (var i = 0; i < pages.Count; i++) if (pages[i] == page) return i;
        return 0;
    }

    private string ApplyLabel => _model!.Action switch
    {
        SetupAction.Generate => "&Generate the files",
        SetupAction.Upgrade => "&Upgrade",
        SetupAction.Repair => "&Repair",
        _ => "&Install",
    };

    public void Back()
    {
        if (_model is null || _work is not null) return;
        // From a result back to the summary, where the answers can still be changed.
        if (_run is not null) { ShowPage(WizardPage.Summary); return; }
        if (_page == WizardPage.Action) return;
        ShowPage(_model.Pages().Last(p => p < _page));
    }

    public async Task NextAsync()
    {
        if (_work is not null) return;
        if (_run is { } run)
        {
            if (run.PlanOnly && run.Result?.Ok == true) await ApplyAsync(planOnly: false); else Close();
            return;
        }
        if (_model is null) return;
        _layout!.ClearProblem();
        if (_model.Check(_page) is { } problem) { _layout.ShowProblem(problem); return; }
        if (_page == WizardPage.Summary) { await ApplyAsync(planOnly: false); return; }
        if (!await LeaveAsync(_page)) return;
        ShowPage(_model.Pages().First(p => p > _page));
    }

    /// <summary>What has to be settled before the next page: false stays on this one, which then says why.</summary>
    private async Task<bool> LeaveAsync(WizardPage page)
    {
        var m = _model!;
        switch (page)
        {
            case WizardPage.Action when m.Action == SetupAction.Change && !m.NeedsElevation:
                // Its own window: everything at once, instead of page after page.
                if (_shell.Continue(_setupFolder, SetupAction.Change) is not { } why) Close();
                else _layout!.ShowProblem(new($"The settings window could not be started{(why.Length > 0 ? $" ({why.TrimEnd('.')})" : "")}.", nameof(m.Action)));
                return false;

            case WizardPage.Action when m.NeedsElevation:
                // Before any password is typed: the wizard that takes over asks for them itself.
                // What it was started for is not lost when the install can only be read after this.
                var next = m.Action == SetupAction.Manage && _start is { } wanted ? wanted : m.Action;
                if (_shell.RestartElevated(_setupFolder, next) is not { } refused) Close();
                else _layout!.ShowProblem(new($"Windows did not give setup administrator rights, so nothing was started{(refused.Length > 0 ? $" ({refused.TrimEnd('.')})" : "")}. An install needs them. 'Only generate the files' does not.", nameof(m.Action)));
                return false;

            case WizardPage.Influx when m.InfluxMajor == 0:
                var found = await RunQuietlyAsync(m.InfluxTest(), "Looking for the server...");
                if (found is null) return false;
                if (found.Ok && found.Data.TryGetProperty("major", out var major) && major.GetInt32() is > 0 and <= 3 and var v) { m.InfluxMajor = v; return true; }
                m.AskInfluxVersion = true;
                m.InfluxMajor = m.State.Setting("influxVersion") switch { "2" => 2, "3" => 3, _ => 1 };
                ShowPage(page);
                _layout!.ShowProblem(new($"{found.Message.TrimEnd('.')}. Check the address, or choose the version below and go on.", nameof(m.InfluxUrl)));
                return false;

            case WizardPage.Local when m.OpensGrafanaToNetwork:
                if (_shell.ConfirmOpenGrafana(this)) return true;
                m.GrafanaAnonymous = false;
                ShowPage(page);
                return false;

            case WizardPage.Hwinfo when m.HwinfoChoice is HwinfoChoice.Myself or HwinfoChoice.Portable:
                var before = m.State.Hwinfo.State;
                if (!await RefreshHwinfoAsync()) return false;
                if (m.State.Hwinfo.Healthy) return true;
                ShowPage(page);
                // Found, or closed so that setup can change its settings: what to do with it now is the next question, not a complaint.
                if (before != m.State.Hwinfo.State && m.State.Hwinfo.Closed) return false;
                _layout!.ShowProblem(new(m.State.Hwinfo.Missing && m.HwinfoPath.Length > 0 ? "No HWiNFO64.exe was found there." : "HWiNFO does not publish readings yet, and setup would stop without them.", nameof(m.HwinfoPath)));
                return false;

            case WizardPage.Grafana:
                if (!m.SendDashboard) return await LookUpPcAsync();
                var g = await RunQuietlyAsync(m.GrafanaTest(), "Checking Grafana...");
                if (g is null) return false;
                if (!g.Ok) { _layout!.ShowProblem(new($"{g.Message} You can change the answers and try again, or choose to import dashboard.json yourself.", nameof(m.GrafanaUrl))); return false; }
                m.GrafanaChecked = $"{g.Message}. {g.Text("advice")}".Trim();
                return await LookUpPcAsync();

            case WizardPage.Pc when m.AsksReadLogin:
                if (m.ReadUsername.Trim().Length == 0 && m.ReadToken.Length == 0) return true;
                if (!await LookUpPcAsync()) return false;
                if (m.AsksReadLogin) { _layout!.ShowProblem(new("This account cannot read the database either. Try another one, or leave it empty.", m.InfluxMajor >= 2 ? nameof(m.ReadToken) : nameof(m.ReadUsername))); return false; }
                if (m.Pcs?.Question is null) return true;
                ShowPage(page);      // the database could be read, and that is the question now
                return false;

            case WizardPage.Pc when m.PcAnswer == SetupModel.PcNew:
                var name = m.PcName.Trim();
                var there = await RunQuietlyAsync(m.PcRequest(name), LookingForPc);
                if (there is null) return false;
                if (PcLookup.From(there.Data) is not { Action: "stop" }) return true;
                _layout!.ShowProblem(new(Wording.NameTaken(name), nameof(m.PcName)));
                return false;

            default:
                return true;
        }
    }

    private const string LookingForPc = "Looking whether the database knows this PC...";

    /// <summary>Whether the database knows this PC. What cannot be found out is no reason to stop here: the installer looks again. False when the window was closed.</summary>
    private async Task<bool> LookUpPcAsync()
    {
        var m = _model!;
        var r = await RunQuietlyAsync(m.PcRequest(), LookingForPc);
        if (r is null) return false;
        if (!m.UsePcs(r.Data)) m.ForgetPcs();
        return true;
    }

    private async Task<bool> RefreshHwinfoAsync()
    {
        var r = await RunQuietlyAsync(_model!.StateRequest(), "Looking for HWiNFO...");
        if (r is null) return false;
        if (!r.Ok) { _layout!.ShowProblem(new(r.Message, nameof(_model.HwinfoPath))); return false; }
        _model.UpdateHwinfo(r.Data);
        return true;
    }

    // ---- running the engine
    /// <summary>A request that only looks. Null when the window was closed meanwhile.</summary>
    private async Task<SetupResult?> RunQuietlyAsync(SetupRequest request, string status)
    {
        using var work = _work = new CancellationTokenSource();
        SetStatus(status);
        UseWaitCursor = true;
        _next.Enabled = _back.Enabled = false;
        if (_layout is not null) _layout.Enabled = false;
        try
        {
            var r = await _engine.RunAsync(request, _ => { }, work.Token);
            return IsDisposed || work.IsCancellationRequested ? null : r;
        }
        finally
        {
            _work = null;
            if (!IsDisposed)
            {
                UseWaitCursor = false;
                _next.Enabled = _back.Enabled = true;
                if (_layout is not null) _layout.Enabled = true;
                SetStatus("");
            }
        }
    }

    /// <summary>Applies the answers, or shows what that would do, with its progress and how it ended.</summary>
    public async Task ApplyAsync(bool planOnly)
    {
        if (_work is not null) return;
        var m = _model!;
        var request = m.Build(planOnly);
        var run = new RunView(planOnly, m.Action, OwnInstallers(m, planOnly), Font, _body.ClientSize, DeviceDpi);
        _run = run;
        Show(run);
        run.Start();
        SetStatus("");
        SetButtons(back: false, next: null, cancel: "&Stop");
        run.FocusLog();

        _installing = !planOnly && m.Installs;
        if (_installing) _shell.BlockShutdown(Handle, true);
        SetupResult result;
        using (var work = _work = new CancellationTokenSource())
        {
            try { result = await _engine.RunAsync(request, run.Add, work.Token); }
            catch (Exception e) when (e is IOException or InvalidOperationException) { result = SetupResult.Failed(SetupResult.NoResult, e.Message); }
            finally { _work = null; }
        }
        if (_installing && !IsDisposed) _shell.BlockShutdown(Handle, false);
        _installing = false;
        if (!planOnly) LastResult = result;
        if (!planOnly && result.Ok) m.ForgetSecrets();
        if (IsDisposed) return;
        // The installer stopped before it changed anything, because only a person can say which PC this is.
        if (!planOnly && result.ExitCode == 2 && m.UsePcs(result.Data) && m.Pcs!.Question is not null) { ShowPage(WizardPage.Pc); return; }

        // The same answers once more; the passwords are still here. Not when the PC is in a state only a person can sort out.
        run.Finish(_now && !planOnly && !result.Ok ? result with { Message = $"{result.Message}{AfterFailedUpdate(m, result.ExitCode)}" } : result, _shell, !planOnly && !result.Ok && result.ExitCode is not (5 or 6 or 7) ? async () => await ApplyAsync(planOnly: false) : null);
        var again = planOnly || !result.Ok;
        SetButtons(back: again, next: planOnly && result.Ok ? ApplyLabel : "&Close", cancel: planOnly && result.Ok ? "Cancel" : null);
        run.FocusTitle(_next);
    }

    /// <summary>What the PC runs after an update whose last part failed, and how to finish it. Exit codes 5 and 7 have instructions of their own, and 10 is done.</summary>
    internal static string AfterFailedUpdate(SetupModel m, int exitCode)
    {
        if (exitCode is 5 or 7 or 10) return "";
        var runs = exitCode is 2 or 3 or 4 or 6 && m.State.Installed is { } i ? $"This PC still runs version {i.Version}. " : "";
        return $"\n\n{runs}The setup files of version {m.State.Version} stay on this PC. To finish the update later, choose 'Finish the update to {m.State.Version}...' in the tray's menu, or open 'wintelefluxana setup' in the Start menu and choose Upgrade.";
    }

    /// <summary>What the person may have to answer in the window of another program's installer.</summary>
    internal static string OwnInstallers(SetupModel m, bool planOnly)
    {
        if (planOnly) return "";
        var own = new List<string>();
        if (m.OffersPawnIO && m.State.Winget && m.InstallPawnIO) own.Add("PawnIO");
        if (m.NeedsHwinfo && !m.State.Hwinfo.Healthy && m.HwinfoChoice is HwinfoChoice.Install) own.Add("HWiNFO");
        return own.Count == 0 ? "" : $"{string.Join(" and ", own)} will open an installer of its own, with its own license: answer it there. It can open behind this window.";
    }

    // ---- closing
    /// <summary>The Cancel button: closes the window, except that a preview or generating files is only stopped.</summary>
    public void Cancel()
    {
        if (_run is { Result: null } && !_installing) _work?.Cancel(); else Close();
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        base.OnFormClosing(e);
        if (!_installing) { _work?.Cancel(); return; }
        e.Cancel = true;
        // Windows shows the reason on its own screen, and the person decides there. And one question at a time.
        if (e.CloseReason == CloseReason.WindowsShutDown || _asking) return;
        _asking = true;
        var stop = _shell.ConfirmStop(this);
        _asking = false;
        if (stop) _work?.Cancel();      // the page then says that it was stopped
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        _model?.ForgetSecrets();
        base.OnFormClosed(e);
    }

    // ---- the frame
    private void Show(Control content)
    {
        _body.SuspendLayout();
        var old = _body.Controls.Cast<Control>().ToArray();
        _body.Controls.Clear();
        _body.AutoScrollPosition = Point.Empty;
        _body.Controls.Add(content);
        _layout = content as PageLayout;
        foreach (var c in old) c.Dispose();
        _body.ResumeLayout(true);
    }

    private void SetButtons(bool back, string? next, string? cancel)
    {
        _back.Visible = back;
        _next.Visible = next is not null;
        _next.Text = next ?? "";
        _cancel.Visible = cancel is not null;
        _cancel.Text = cancel ?? "";
    }

    private void SetStatus(string text)
    {
        _status.Text = text;
        if (text.Length > 0 && IsHandleCreated) _status.AccessibilityObject.RaiseLiveRegionChanged();
    }

    private void ShowMessage(string title, string text, bool busy, (string Label, Action Click)? action = null)
    {
        var layout = new PageLayout(title, Font, _body.ClientSize.Width, DeviceDpi);
        layout.Say(text);
        if (busy) layout.Controls.Add(new ProgressBar { Style = ProgressBarStyle.Marquee, Anchor = AnchorStyles.Left | AnchorStyles.Right, Height = LogicalToDeviceUnits(8), AccessibleName = title });
        if (action is { } a) layout.Button(a.Label, a.Click);
        Show(layout);
        SetButtons(back: false, next: null, cancel: busy ? "Cancel" : "&Close");
    }
}
