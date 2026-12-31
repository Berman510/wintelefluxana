using System.Drawing;
using System.Windows.Forms;
using Xunit;

namespace Wtf.Tray.Tests;

/// <summary>The update window as Windows makes it, off the screen.</summary>
public class UpdateWindowTests
{
    const string Version = "2.2.0";

    static IEnumerable<Control> All(Control c) => c.Controls.Cast<Control>().SelectMany(x => All(x).Prepend(x));

    static Button Named(UpdateWindow w, string text) => All(w).OfType<Button>().Single(b => b.Text == text);

    static UpdateWindow New() => new() { StartPosition = FormStartPosition.Manual, Location = new Point(-32000, -32000), ShowInTaskbar = false };

    [Theory]
    [InlineData]
    [InlineData("--version")]
    [InlineData("--version", "2.2")]
    [InlineData("--version", "2.2.0\n")]
    [InlineData("--version", "2.2.0", "--root", @"C:\x")]
    [InlineData("--url", "https://example.com")]
    public void Other_arguments_are_refused(params string[] args) => Assert.Equal(2, UpdateEntry.Run(args));

    [Fact]
    public void What_the_tray_starts_is_understood() => Assert.Equal("2.2.0", UpdateEntry.Parse(LaunchCommand.Update(@"C:\x", "2.2.0").Arguments.Split(' ')[1..]));

    [Fact]
    public void Has_what_the_view_has() => WindowTests.OnUiThread(() =>
    {
        using var w = New();
        var (chosen, links) = (0, 0);
        w.Chosen += () => chosen++;
        w.LinkChosen += () => links++;
        w.Show(UpdateView.Available("2.1.0", Version));
        w.Show();
        var link = All(w).OfType<LinkLabel>().Single();
        Assert.Equal((true, "What is new in version 2.2.0 (release page)"), (link.Visible, link.Text));
        Assert.Equal(("Update", "Cancel"), (((Button)w.AcceptButton!).Text, ((Button)w.CancelButton!).Text));
        Assert.Same(w.AcceptButton, w.ActiveControl);
        Assert.False(All(w).OfType<ProgressBar>().Single().Visible);
        Named(w, "Update").PerformClick();
        Assert.Equal((1, 0), (chosen, links));

        w.Show(UpdateView.Asking("2.1.0", Version));
        Assert.False(Named(w, "Update").Enabled);
        Named(w, "Update").PerformClick();
        Assert.Equal(1, chosen);

        w.Show(UpdateView.Of(Version, new UpdateProgress(UpdatePhase.Downloading, 42)));
        var bar = All(w).OfType<ProgressBar>().Single();
        Assert.Equal((true, 42, false), (bar.Visible, bar.Value, link.Visible));
        Assert.DoesNotContain(All(w).OfType<Button>(), b => b.Visible && b.Text != "Cancel");

        w.Show(UpdateView.Of(Version, new UpdateResult(UpdateEnd.Failed, "2.1.0", false, "why")));
        Assert.Contains(All(w).OfType<Label>(), l => l.Visible && l.Text == "why");
        Assert.Equal("Try again", ((Button)w.AcceptButton!).Text);
        Named(w, "Close").PerformClick();
        Assert.False(w.Visible);
    });

    [Fact]
    public void Windows_Installer_is_not_stopped_halfway() => WindowTests.OnUiThread(() =>
    {
        using var w = New();
        w.Show(UpdateView.Of(Version, new UpdateProgress(UpdatePhase.Installing)));
        w.Show();
        Assert.False(Named(w, "Close").Enabled);
        w.Close();
        Assert.True(w.Visible);
        w.Dismiss();
        Assert.False(w.Visible);
    });

    /// <summary>Runs an update in its window until that closes.</summary>
    static UpdateResult? Run(Func<UpdateWindow, IProgress<UpdateProgress>, CancellationToken, Task<UpdateResult>> update, Action<UpdateWindow> onView)
    {
        UpdateResult? result = null;
        WindowTests.OnUiThread(() =>
        {
            using var w = New();
            using var session = new UpdateSession(w, Version, (version, progress, cancel) =>
            {
                Assert.Equal(Version, version);
                return update(w, progress, cancel);
            });
            var (until, last) = (DateTime.UtcNow.AddSeconds(30), (UpdateView?)null);
            using var look = new System.Windows.Forms.Timer { Interval = 10 };
            look.Tick += (_, _) =>
            {
                if (DateTime.UtcNow > until)
                {
                    w.Dismiss();
                    throw new TimeoutException($"The window stayed at '{w.View.Heading}'.");
                }

                if (w.View != last)
                {
                    last = w.View;
                    onView(w);
                }
            };
            look.Start();
            Application.Run(w);
            result = session.Result;
        });
        return result;
    }

    [Fact]
    public void An_update_that_is_handed_over_closes_its_window()
    {
        var done = new UpdateResult(UpdateEnd.HandedOver, "2.1.0", true);
        Assert.Equal(done, Run((_, progress, _) =>
        {
            progress.Report(new(UpdatePhase.Installing));
            return Task.FromResult(done);
        }, _ => { }));
    }

    [Fact]
    public void A_failure_stays_open_and_can_be_tried_again()
    {
        var tries = 0;
        var seen = new List<string>();
        var end = Run((_, _, _) => Task.FromResult(++tries == 1 ? new UpdateResult(UpdateEnd.Failed, "2.1.0", false, "no network") : new UpdateResult(UpdateEnd.HandedOver, "2.1.0", true)), w =>
        {
            seen.Add($"{w.View.Heading}: {w.View.Problem} {w.View.Text}");
            if (w.View.Action is not null)
            {
                Named(w, "Try again").PerformClick();
            }
        });
        Assert.Equal((2, UpdateEnd.HandedOver), (tries, end!.End));
        Assert.Contains("The update was not installed: no network Nothing was installed: collection still runs version 2.1.0.", seen);
    }

    [Fact]
    public void Cancel_stops_the_download_and_closes_the_window_when_that_is_done()
    {
        var cleaned = false;
        var end = Run(async (_, progress, cancel) =>
        {
            progress.Report(new(UpdatePhase.Downloading, 10));
            await Task.Delay(Timeout.Infinite, cancel).ContinueWith(_ => { }, TaskScheduler.Default);
            progress.Report(new(UpdatePhase.Downloading, 11));
            cleaned = true;
            return new(UpdateEnd.Cancelled, "2.1.0", false);
        }, w =>
        {
            if (w.View.Percent == 10)
            {
                w.Close();
                Assert.True(w.Visible);
                Assert.Equal("Stopping, and removing what was downloaded.", w.View.Text);
            }
        });
        Assert.Equal((true, UpdateEnd.Cancelled), (cleaned, end!.End));
    }

    [Fact]
    public void Every_state_can_be_drawn() => WindowTests.OnUiThread(() =>
    {
        using var d = new TemporaryFolder();
        TraySnapshot.Save(d.Path);
        Assert.All(TraySnapshot.Updates.Keys.Concat(TraySnapshot.Menus.Keys), name => Assert.True(new FileInfo(d[$"{name}.png"]).Length > 1000, name));
    });

    [Fact]
    public void Says_what_state_the_PC_is_in_and_how_to_go_on()
    {
        var restart = UpdateView.Of(Version, new UpdateResult(UpdateEnd.RestartWanted, "2.1.0", true));
        Assert.Equal((null, "Close"), (restart.Action, restart.Close));
        Assert.Contains("collection still runs version 2.1.0", restart.Text);
        Assert.Contains("Restart this PC, then choose 'Finish the update to 2.2.0...' in the tray's menu", restart.Text);
        var half = UpdateView.Of(Version, new UpdateResult(UpdateEnd.Failed, "2.1.0", true, "why"));
        Assert.Equal(("The update is not finished", "why", "Try again"), (half.Heading, half.Problem, half.Action));
        Assert.Contains("'wintelefluxana setup' in the Start menu", half.Text);
        Assert.Contains("the installed version was not changed", UpdateView.Of(Version, new UpdateResult(UpdateEnd.Failed, null, false, "why")).Text);
        Assert.Contains("The newest release is 2.1.0.", UpdateView.Current("2.2.0", "2.1.0").Text);
        Assert.DoesNotContain(new[] { restart, half }, v => v.ReleaseVersion is not null);      // no browser as administrator
    }
}
