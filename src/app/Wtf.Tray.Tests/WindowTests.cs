using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows.Forms;
using Xunit;

namespace Wtf.Tray.Tests;

/// <summary>The menu, icons and dialogs as Windows makes them. Nothing is put in the notification area.</summary>
public class WindowTests
{
    [DllImport("user32.dll")]
    static extern uint GetGuiResources(IntPtr process, uint kind);

    /// <summary>Windows Forms needs a thread of its own kind.</summary>
    internal static void OnUiThread(Action action)
    {
        Exception? failed = null;
        var thread = new Thread(() =>
        {
            try
            {
                action();
            }
            catch (Exception ex)
            {
                failed = ex;
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failed is not null)
        {
            throw new InvalidOperationException(failed.Message, failed);
        }
    }

    static IEnumerable<ToolStripMenuItem> All(ToolStripItemCollection items) => items.OfType<ToolStripMenuItem>().SelectMany(i => All(i.DropDownItems).Prepend(i));

    [Fact]
    public void Has_every_menu_item_the_website_names() => OnUiThread(() =>
    {
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        menu.Show(TrayView.Of(TraySnapshot.Menus["menu-healthy"], DateTimeOffset.UtcNow));
        var have = All(menu.Strip.Items).Select(i => i.Text).ToList();
        using var content = JsonDocument.Parse(Repository.Read(@"website\content.json"));
        foreach (var item in content.RootElement.GetProperty("trayMenu").EnumerateArray())
        {
            Assert.Contains(item.GetProperty("label").GetString(), have);
            if (item.TryGetProperty("items", out var items))
            {
                Assert.All(items.EnumerateArray(), i => Assert.Contains(i.GetString(), have));
            }
        }
    });

    [Fact]
    public void Has_the_same_items_in_the_same_order_as_the_1_x_menu() => OnUiThread(() =>
    {
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        var added = System.Text.RegularExpressions.Regex.Matches(Repository.Read(@"src\scripts\Start-Tray.ps1"), "Add-Item '([^']+)'").Select(m => m.Groups[1].Value).ToList();
        Assert.True(added.Count > 15);
        // The title is made without Add-Item there; the other one is for a crash menu without crashes.
        string[] others = ["wintelefluxana", "No crash events in the last 24 hours"];
        // Only this tray asks which recorded program was the game.
        const string own = "Change the game of the last benchmark...";
        Assert.DoesNotContain(own, added);
        var have = All(menu.Strip.Items).Select(i => i.Text!).Except(others).ToList();
        Assert.Equal(have.IndexOf("Cancel benchmark (kept, marked aborted)...") + 1, have.IndexOf(own));
        Assert.Equal(added.Except(others), have.Where(t => t != own));
    });

    [Fact]
    public void Every_item_does_something_and_the_lines_cannot_be_chosen() => OnUiThread(() =>
    {
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        var chosen = new List<TrayCommand>();
        menu.Chosen += chosen.Add;
        foreach (var i in All(menu.Strip.Items).Where(i => i.Enabled && i.DropDownItems.Count == 0))
        {
            i.PerformClick();
        }

        // Not offered at first.
        menu.Show(TrayView.Of(TraySnapshot.Menus["menu-lhm-without-pawnio"], DateTimeOffset.UtcNow) with { Finish = new("f"), CancelBenchmark = new("c"), ChangeGame = new("g") });
        foreach (var i in All(menu.Strip.Items).Where(i => i.Enabled && i.DropDownItems.Count == 0))
        {
            i.PerformClick();
        }

        Assert.Equal(Enum.GetValues<TrayCommand>(), chosen.Distinct().Order());
        Assert.Equal(4, menu.Strip.Items.OfType<ToolStripMenuItem>().Count(i => !i.Enabled));
    });

    [Fact]
    public void The_crash_menu_exports_the_chosen_event() => OnUiThread(() =>
    {
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        var parent = All(menu.Strip.Items).Single(i => i.Text == "Around a crash");
        menu.ShowCrashes([]);
        Assert.Equal(("No crash events in the last 24 hours", false), (parent.DropDownItems[0].Text, parent.DropDownItems[0].Enabled));
        var crash = CrashEvent.From(new LoggedEvent("Application Error", 1000, 2, new DateTime(2026, 12, 10, 8, 0, 0), "Game.exe"));
        CrashEvent? chosen = null;
        menu.CrashChosen += e => chosen = e;
        menu.ShowCrashes([crash]);
        Assert.EndsWith("Application crashed (Game.exe)...", Assert.Single(parent.DropDownItems.Cast<ToolStripItem>()).Text);
        parent.DropDownItems[0].PerformClick();
        Assert.Equal(crash, chosen);
    });

    [Fact]
    public void The_dots_have_the_colour_of_the_state() => OnUiThread(() =>
    {
        using var icons = new TrayIcons(16);
        using var menu = new TrayMenu(icons);
        menu.Show(TrayView.Of(TraySnapshot.Menus["menu-hwinfo-closed"], DateTimeOffset.UtcNow));
        menu.Strip.CreateControl();
        menu.Strip.Size = menu.Strip.GetPreferredSize(Size.Empty);
        using var picture = new Bitmap(menu.Strip.Width, menu.Strip.Height);
        menu.Strip.DrawToBitmap(picture, new Rectangle(Point.Empty, menu.Strip.Size));
        Color Dot(int item)
        {
            var i = menu.Strip.Items[item];
            // The image column is left of the text.
            return Enumerable.Range(2, 40).Select(x => picture.GetPixel(x, i.Bounds.Y + (i.Bounds.Height / 2))).MaxBy(c => Math.Max(c.R, Math.Max(c.G, c.B)) - Math.Min(c.R, Math.Min(c.G, c.B)));
        }

        var (collector, sensors) = (Dot(1), Dot(2));
        Assert.True(collector.G > collector.R + 40, $"green, not {collector}");
        Assert.True(sensors.R > sensors.B + 100, $"amber, not {sensors}");
    });

    [Fact]
    public void Every_state_has_its_own_icon_except_the_two_red_and_the_two_not_known()
    {
        static string Pixels(HealthState s)
        {
            using var b = TrayIcons.Draw(s, 16);
            return string.Concat(from y in Enumerable.Range(0, 16) from x in Enumerable.Range(0, 16) select b.GetPixel(x, y).Name);
        }

        Assert.Equal(5, Enum.GetValues<HealthState>().Select(Pixels).Distinct().Count());
        Assert.Equal(Pixels(HealthState.Stale), Pixels(HealthState.Unavailable));
    }

    [Fact]
    public void Tooltips_fit_and_name_what_is_wrong()
    {
        foreach (var m in TraySnapshot.Menus.Values)
        {
            Assert.InRange(TrayView.Of(m, DateTimeOffset.UtcNow).Tooltip.Length, 1, TrayView.MaxTooltip);
        }

        Assert.Contains("HWiNFO: degraded - no new readings", TrayView.Of(TraySnapshot.Menus["menu-hwinfo-closed"], DateTimeOffset.UtcNow).Tooltip);
        Assert.StartsWith("wintelefluxana\npaused since ", TrayView.Of(TraySnapshot.Menus["menu-paused"], DateTimeOffset.UtcNow).Tooltip);
    }

    [Fact]
    public void The_benchmark_dialog_returns_the_running_program_or_asks_first() => OnUiThread(() =>
    {
        var warned = new List<string>();
        var asked = new List<string>();
        var answer = false;
        // What is typed: null leaves what the dialog starts with, from the last game (lastGame).
        BenchmarkDialog New(string name, string? game = null, string lastGame = "", bool captures = false)
        {
            var d = new BenchmarkDialog(new BenchmarkDefaults(name, lastGame, 60, 10) { CapturesFrames = captures }, ["Editor", "SomeGame"])
            {
                Warn = warned.Add,
                Running = () => [new RunningProgram("SomeGame", "Some Game: The Return")],
                StartAnyway = text =>
                {
                    asked.Add(text);
                    return answer;
                },
            };
            d.Shown += (_, _) => GameBox(d).Text = game ?? GameBox(d).Text;      // as somebody would: in the open dialog
            return d;
        }

        static ComboBox GameBox(Form d) => d.Controls[0].Controls.OfType<ComboBox>().Single();
        static BenchmarkRequest? Ok(BenchmarkDialog d)
        {
            using (d)
            {
                d.CreateControl();
                // OK first; the next tick only comes to a dialog that stayed open.
                using var clicks = new System.Windows.Forms.Timer { Interval = 10 };
                var clicked = false;
                clicks.Tick += (_, _) =>
                {
                    (clicked ? d.CancelButton : d.AcceptButton)!.PerformClick();
                    clicked = true;
                };
                d.Shown += (_, _) => clicks.Start();
                d.StartPosition = FormStartPosition.Manual;
                d.Location = new Point(-32000, -32000);
                return d.ShowDialog() == DialogResult.OK ? d.Request : null;
            }
        }

        Assert.Equal("SomeGame", Ok(New("a", "some game - the return"))!.Game);
        Assert.Null(Ok(New("", "")));
        Assert.Equal("Give the benchmark a name.", Assert.Single(warned));
        Assert.Null(Ok(New("a", "other")));
        Assert.StartsWith("No program named 'other' is running.", Assert.Single(asked));
        answer = true;
        Assert.Equal("other", Ok(New("a", "other"))!.Game);

        // Detected unless one is chosen, or the last one is running.
        asked.Clear();
        Assert.Equal("", Ok(New("a"))!.Game);
        Assert.Equal("", Ok(New("a", ""))!.Game);
        Assert.Equal("", Ok(New("a", "detect AUTOMATICALLY "))!.Game);
        Assert.Equal("SomeGame", Ok(New("a", lastGame: "somegame"))!.Game);
        Assert.Equal("", Ok(New("a", lastGame: "Launcher"))!.Game);
        using (var d = New("a", lastGame: "Launcher"))
        {
            Assert.Equal(["Detect automatically", "Editor", "SomeGame", "Launcher"], GameBox(d).Items.Cast<string>());
        }

        // Every program is captured: one that opens later is no reason to ask.
        answer = false;
        Assert.Equal("LaterGame", Ok(New("a", "LaterGame", captures: true))!.Game);
        Assert.Empty(asked);
    });

    [Fact]
    public void The_question_which_program_was_the_game_starts_with_the_measured_one() => OnUiThread(() =>
    {
        using var d = new ChooseGameDialog(new BenchmarkChoice("20261210-080000-a", "Run & more", "Test", [new("Launcher & co", 100, 10, 10), new("Test", 9000, 100, 90)]));
        var buttons = d.Controls[0].Controls.OfType<RadioButton>().ToList();
        Assert.Equal(["Launcher & co", "Test"], buttons.Select(b => b.Text));
        Assert.Equal(("Test", "Keep this result"), (d.App, ((Button)d.AcceptButton!).Text));
        buttons[0].Checked = true;
        Assert.Equal(("Launcher & co", "Use the other one (administrator)"), (d.App, ((Button)d.AcceptButton!).Text));
    });

    [Fact]
    public void One_tray_at_a_time_and_an_abandoned_lock_is_taken()
    {
        var name = $@"Local\wtf-test-{Guid.NewGuid():N}";
        using (var first = SingleInstance.Take(name, TimeSpan.Zero))
        {
            Assert.NotNull(first);
            SingleInstance? second = null;
            OnUiThread(() => second = SingleInstance.Take(name, TimeSpan.Zero));
            Assert.Null(second);
        }

        using var keep = new Mutex(false, name);
        OnUiThread(() => keep.WaitOne());      // ends without releasing it
        // Windows gives the lock up when the thread is really gone, which can be a moment after Join says so.
        using var next = SingleInstance.Take(name, TimeSpan.FromSeconds(10));
        Assert.NotNull(next);
        Assert.Contains(@"'Local\wintelefluxana-tray'", Repository.Read(@"src\scripts\Start-Tray.ps1"));
    }

    [Fact]
    public void Looks_at_health_on_another_thread_and_shows_it_through_the_message_loop() => OnUiThread(() =>
    {
        using var d = new TemporaryFolder();
        var pc = new Pc { Threads = true };
        var t = pc.Now.ToUnixTimeSeconds() - 1;
        var status = d.Write(@"data\status\collector.json", Records.Lines([.. Records.Interval2(t - 10), .. Records.Interval2(t)]));
        d.Write(@"tray\tray.json", JsonSerializer.Serialize(new { version = "2.0.0", statusFile = status, sensorSource = "hwinfo" }));
        using var app = new TrayApp(TrayPaths.Under(d.Path), pc, visible: false);
        var (until, shown) = (DateTime.UtcNow.AddSeconds(20), "");
        using var look = new System.Windows.Forms.Timer { Interval = 20 };
        look.Tick += (_, _) =>
        {
            shown = app.Tooltip;
            if (shown.Contains("healthy", StringComparison.Ordinal) || DateTime.UtcNow > until)
            {
                ((ITrayUi)app).Exit();
            }
        };
        look.Start();
        app.Start();
        Application.Run(app);
        Assert.Equal("wintelefluxana\nCollector: healthy\nHWiNFO: healthy\nInfluxDB: healthy", shown);
        Assert.NotEmpty(pc.LookedOn);
        Assert.DoesNotContain(Environment.CurrentManagedThreadId, pc.LookedOn);
    });

    [Fact]
    public void Gives_everything_back_when_it_ends() => OnUiThread(() =>
    {
        using var d = new TemporaryFolder();
        using var me = Process.GetCurrentProcess();
        uint Gdi() => GetGuiResources(me.Handle, 0);
        void Once()
        {
            var app = new TrayApp(TrayPaths.Under(d.Path), new Pc(), visible: false);
            app.Start();
            app.Dispose();
            app.Dispose();
        }

        Once();
        var before = Gdi();
        for (var i = 0; i < 20; i++)
        {
            Once();
        }

        // Other tests draw at the same time; 20 leaked sets of icons would be hundreds.
        Assert.InRange((int)Gdi() - (int)before, -500, 60);
    });
}

public class WindowsPlatformTests
{
    /// <summary>Answers instead of GitHub, after blocking the thread that asks (as looking for a proxy does).</summary>
    sealed class Web : HttpMessageHandler
    {
        public HttpRequestMessage? Asked { get; private set; }

        public ManualResetEventSlim Go { get; } = new();

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Asked = request;
            Go.Wait(TimeSpan.FromSeconds(20), CancellationToken.None);
            return Task.FromResult(new HttpResponseMessage { Content = new StringContent("""{ "tag_name": "v1.15.0", "html_url": "https://example.invalid/" }""") });
        }
    }

    [Fact]
    public async Task Asks_GitHub_for_the_newest_release_without_holding_up_the_caller()
    {
        using var web = new Web();
        using var platform = new WindowsPlatform(web);
        var asked = platform.LatestReleaseAsync(CancellationToken.None);
        Assert.False(asked.IsCompleted);      // back at once, though the request is stuck
        using (var given = new CancellationTokenSource(TimeSpan.FromMilliseconds(50)))
        {
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => platform.LatestReleaseAsync(given.Token));
        }

        web.Go.Set();
        Assert.Equal("v1.15.0", await asked);
        Assert.Equal("https://api.github.com/repos/Berman510/wintelefluxana/releases/latest", web.Asked!.RequestUri!.AbsoluteUri);
        Assert.Equal("wintelefluxana-tray", web.Asked.Headers.UserAgent.ToString());
    }

    [Fact]
    public void Reads_services_the_start_time_and_the_account_from_Windows()
    {
        Assert.Equal(TrayHealth.ServiceRunning, NativeMethods.ServiceState("EventLog"));
        Assert.Equal(TrayHealth.ServiceMissing, NativeMethods.ServiceState("wtf-no-such-service"));
        using var platform = new WindowsPlatform();
        Assert.Matches("^S-1-", platform.Sid);
        var scripts = Repository.TrayModule("((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()).ToString('o')").GetString();
        var boot = DateTimeOffset.Parse(scripts!, System.Globalization.CultureInfo.InvariantCulture);
        Assert.InRange((platform.BootTime!.Value - boot).TotalSeconds, -5, 5);
    }
}
