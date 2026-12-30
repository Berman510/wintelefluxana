using Xunit;

namespace Wtf.Core.Tests;

public sealed class GameStatisticsTests
{
    static PresentedFrame Frame(double ms, double? displayed = null, string program = "game.exe", int id = 1, string chain = "0x1") =>
        new(program, id, chain, ms, displayed ?? ms, ms, ms * 0.6, ms * 0.4, ms * 0.7, ms * 0.3, -0.5, default);

    static Dictionary<string, double?> Values(IEnumerable<PresentedFrame> frames) =>
        GameStatistics.Readings("game.exe", frames.ToList()).ToDictionary(r => r.Reading, r => r.Value);

    /// <summary>The dashboards, benchmarks and choices of the two sources only work alike when every name is the same.</summary>
    [Fact]
    public void A_game_has_the_readings_HWiNFOs_PresentMon_sensor_has()
    {
        var hwinfo = ReferenceData.Hwinfo.Where(r => r.SensorName.StartsWith("PresentMon [", StringComparison.Ordinal)).Select(HwinfoMapper.ToCanonical).ToList();
        Assert.Equal(23, hwinfo.Count);
        var ours = GameStatistics.Kinds(hwinfo[0].Tags["process"]!);
        Assert.Equal(hwinfo.Select(r => r.MetricKey).Order(StringComparer.Ordinal), ours.Select(r => r.MetricKey).Order(StringComparer.Ordinal));
        Assert.All(ours, r => Assert.Equal(SensorSource.Lhm, r.Source));
        Assert.Equal(hwinfo.Select(CollectorChoices.Id).Order(StringComparer.Ordinal), ours.Select(CollectorChoices.Id).Order(StringComparer.Ordinal));
    }

    /// <summary>100 frames of 1 to 100 ms, in a mixed order: every value can be checked by hand.</summary>
    [Fact]
    public void Works_out_the_values_as_documented()
    {
        var v = Values(Enumerable.Range(0, 100).Select(i => Frame((i * 37 % 100) + 1, 200)));

        Assert.Equal(1000 / 50.5, v["framerate_presented_avg"]!.Value, 9);          // frames by time, not the mean of the framerates
        Assert.Equal(1000 / 1.99, v["framerate_presented_99"]!.Value, 9);           // the 1st percentile of the times
        Assert.Equal(1000 / 99.01, v["framerate_presented_1"]!.Value, 9);           // the 99th
        Assert.Equal(1000 / 99.901, v["framerate_presented_0_1"]!.Value, 9);
        Assert.Equal(1000 / 100d, v["framerate_presented_1_low"]!.Value, 9);        // the longest 1%: one frame
        Assert.Equal(1000 / 100d, v["framerate_presented_0_1_low"]!.Value, 9);
        Assert.Equal(5, v["framerate_displayed_avg"]!.Value, 9);
        Assert.Equal(50.5, v["frame_time_presented_avg"]!.Value, 9);
        Assert.Equal(99.01, v["frame_time_presented_99"]!.Value, 9);
        Assert.Equal(1.99, v["frame_time_presented_1"]!.Value, 9);
        Assert.Equal(1.099, v["frame_time_presented_0_1"]!.Value, 9);
        Assert.Equal(100, v["frame_time_displayed_1_high"]!.Value, 9);
        Assert.Equal(50.5 * 0.6, v["cpu_busy_avg"]!.Value, 9);
        Assert.Equal(50.5 * 0.4, v["cpu_wait_avg"]!.Value, 9);
        Assert.Equal(50.5 * 0.7, v["gpu_busy_avg"]!.Value, 9);
        Assert.Equal(50.5 * 0.3, v["gpu_wait_avg"]!.Value, 9);
        Assert.Equal(0.5, v["animation_error_avg"]!.Value, 9);                      // how far off, in either direction
    }

    [Theory]
    [InlineData(300, 3)]       // exactly 3: 0.01 * 300 is a little more in binary
    [InlineData(301, 4)]
    [InlineData(1, 1)]
    public void The_lows_are_the_mean_of_the_longest_frames(int frames, int longest)
    {
        var times = Enumerable.Range(1, frames).Select(i => (double)i).ToArray();
        Assert.Equal(times[^longest..].Average(), GameStatistics.MeanOfLongest(times, 0.01), 9);
    }

    [Fact]
    public void One_frame_is_enough() => Assert.All(Values([Frame(20)]).Values, v => Assert.True(double.IsFinite(v!.Value)));

    [Fact]
    public void A_frame_never_shown_counts_only_as_presented()
    {
        var v = Values([Frame(10, 20), Frame(30, double.NaN), Frame(10, 20)]);
        Assert.Equal(1000 / (50 / 3d), v["framerate_presented_avg"]!.Value, 9);
        Assert.Equal(50, v["framerate_displayed_avg"]!.Value, 9);
        Assert.Equal(10, v["frame_time_displayed_1_high"]!.Value, 9);
    }

    /// <summary>A profile lists the reading all the same, and nothing is written for it.</summary>
    [Fact]
    public void A_reading_with_nothing_to_go_by_has_no_value()
    {
        var v = Values([Frame(10) with { GpuBusy = double.NaN, BetweenDisplayChanges = double.NaN }]);
        Assert.Equal(23, v.Count);
        Assert.Null(v["gpu_busy_avg"]);
        Assert.Null(v["framerate_displayed_1_low"]);
        Assert.NotNull(v["framerate_presented_avg"]);
    }

    // ---- the window

    static readonly TimeSpan Second = TimeSpan.FromSeconds(1);

    static void Fill(GameFrameWindow window, PresentedFrame frame, int count, double from, double to)
    {
        for (var i = 0; i < count; i++)
        {
            var at = Second * (from + ((to - from) * (i + 0.5) / count));
            window.Add(frame with { At = at }, at);
        }
    }

    /// <summary>The gather that has the frames until <paramref name="end"/>.</summary>
    static IReadOnlyList<(string Program, IReadOnlyList<PresentedFrame> Frames)> Take(GameFrameWindow window, double end) => window.Take((Second * end) + GameFrameWindow.Delivery);

    [Fact]
    public void A_gather_has_the_frames_since_the_one_before()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 100, 0, 10);
        Assert.Equal(100, Assert.Single(Take(window, 10)).Frames.Count);
        Fill(window, Frame(20), 50, 10, 20);
        Assert.Equal(50, Assert.Single(Take(window, 20)).Frames.Count);
        Assert.Empty(Take(window, 30));
    }

    [Fact]
    public void A_window_is_never_shorter_than_a_second_or_longer_than_a_minute()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 1000, 0, 10);
        Take(window, 10);
        Assert.InRange(Assert.Single(Take(window, 10.1)).Frames.Count, 85, 95);

        window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 10_000, 0, 100);
        Assert.InRange(Assert.Single(Take(window, 100)).Frames.Count, 5995, 6005);
    }

    [Fact]
    public void A_program_that_hardly_draws_is_not_a_game()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(400), 25, 0, 10);
        Fill(window, Frame(300, program: "slow.exe"), 31, 0, 10);
        Assert.Equal("slow.exe", Assert.Single(Take(window, 10)).Program);
    }

    [Fact]
    public void The_busiest_swap_chain_of_a_program_counts_and_only_that()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 100, 0, 10);
        Fill(window, Frame(20, chain: "0x2"), 200, 0, 10);
        Fill(window, Frame(30, program: "GAME.exe", id: 2), 50, 0, 10);
        var game = Assert.Single(Take(window, 10));
        Assert.Equal("game.exe", game.Program);
        Assert.Equal(200, game.Frames.Count);
        Assert.All(game.Frames, f => Assert.Equal(20, f.BetweenPresents));
    }

    [Fact]
    public void The_programs_that_draw_most_are_reported()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        for (var i = 1; i <= 10; i++)
        {
            Fill(window, Frame(10, program: $"p{i}.exe", id: i), 100 * i, 0, 10);
        }

        Assert.Equal(["p10.exe", "p9.exe", "p8.exe", "p7.exe"], Take(window, 10).Select(g => g.Program));
    }

    [Fact]
    public void Too_many_frames_cost_the_oldest_not_more_memory_and_are_counted()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(99), GameFrameWindow.MaxFrames, 0, 5);
        Assert.Equal((0, 0), window.TakeUncounted());
        Fill(window, Frame(1), GameFrameWindow.MaxFrames, 5, 10);
        var game = Assert.Single(Take(window, 10));
        Assert.Equal(GameFrameWindow.MaxFrames, game.Frames.Count);
        Assert.All(game.Frames, f => Assert.Equal(1, f.BetweenPresents));
        Assert.Equal((0, GameFrameWindow.MaxFrames), window.TakeUncounted());
        Assert.Equal((0, 0), window.TakeUncounted());
    }

    /// <summary>What a gather has had, or no gather can have, is no loss when it goes.</summary>
    [Fact]
    public void Old_frames_make_room_without_being_counted_as_lost()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(1), 40_000, 0, 10);
        Assert.Equal(40_000, Assert.Single(Take(window, 10)).Frames.Count);
        Fill(window, Frame(1), 40_000, 10, 20);
        Assert.Equal(40_000, Assert.Single(Take(window, 20)).Frames.Count);

        Fill(window, Frame(1), 200_000, 20, 420);      // no gather for 400 seconds: only the last minute counts
        Assert.InRange(Assert.Single(Take(window, 420)).Frames.Count, 29_995, 30_005);
        Assert.Equal((0, 0), window.TakeUncounted());
    }

    // ---- when a frame's line comes is not when it was drawn

    /// <summary>A game that draws at 60, 120 and 240 frames a second in turn, a second each. Windows hands PresentMon its events in
    /// bursts: by the time a line was read, a gather mixed the seconds (off by half on average, by more than double at worst) or had none.</summary>
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(1.6)]
    public void Each_second_has_its_own_frames_however_they_are_delivered(double burst)
    {
        double[] rates = [60, 120, 240];
        var window = new GameFrameWindow(TimeSpan.Zero);
        var frames = Enumerable.Range(0, 30).SelectMany(s => Enumerable.Range(0, (int)rates[s % 3]).Select(i => (At: s + ((i + 0.5) / rates[s % 3]), Ms: 1000 / rates[s % 3])))
            .Select(f => (f.At, f.Ms, Read: burst == 0 ? f.At : (Math.Ceiling((f.At + 0.37) / burst) * burst) - 0.37 + 0.1)).ToList();
        var next = 0;
        for (var now = 3; now <= 30; now++)
        {
            for (; next < frames.Count && frames[next].Read <= now; next++)
            {
                window.Add(Frame(frames[next].Ms) with { At = Second * frames[next].At }, Second * frames[next].Read);
            }

            var rate = rates[(now - 3) % 3];
            var game = Assert.Single(window.Take(Second * now));
            Assert.Equal(rate, game.Frames.Count);
            Assert.Equal(rate, GameStatistics.Readings(game.Program, game.Frames).Single(r => r.Reading == "framerate_presented_avg").Value!.Value, 6);
        }

        Assert.Equal((0, 0), window.TakeUncounted());
    }

    [Fact]
    public void Frames_whose_time_was_gathered_are_late_and_not_later_ones()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 1000, 0, 10);
        Assert.Equal(1000, Assert.Single(Take(window, 10)).Frames.Count);
        for (var i = 1; i <= 50; i++)
        {
            window.Add(Frame(500) with { At = Second * (9 + (i / 50d)) }, Second * 12.5);
        }

        window.Add(Frame(20) with { At = Second * 10.1 }, Second * 12.5);      // in time: its gather is still to come
        Fill(window, Frame(20), 499, 10.2, 20);
        var game = Assert.Single(Take(window, 20));
        Assert.Equal(500, game.Frames.Count);
        Assert.All(game.Frames, f => Assert.Equal(20, f.BetweenPresents));
        Assert.Equal((50, 0), window.TakeUncounted());
        Assert.Equal((0, 0), window.TakeUncounted());
    }

    /// <summary>PresentMon gives a frame when the next one is shown: a program that hardly draws, a pause and a covered window are no
    /// fault to report at every gather. The frames are not counted as later ones all the same.</summary>
    [Fact]
    public void Frames_PresentMon_held_are_no_fault()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        for (var i = 1; i <= 20; i++)      // redraws every 5 seconds: each frame comes with the next one
        {
            window.Add(Frame(5000) with { At = Second * 5 * i }, Second * 5 * (i + 1));
            Assert.Empty(window.Take(Second * ((5 * (i + 1)) + 1)));
            Assert.Equal((0, 0), window.TakeUncounted());
        }

        for (var now = 120; now <= 170; now += 10)
        {
            Assert.Empty(window.Take(Second * now));
        }

        for (var i = 0; i < 6000; i++)      // was covered since 110, and is shown again
        {
            window.Add(Frame(10, double.NaN) with { At = Second * (110 + ((i + 0.5) / 100d)) }, Second * 171);
        }

        Assert.Equal(200, Assert.Single(window.Take(Second * 172)).Frames.Count);      // since 168, not the minute
        Assert.Equal((0, 0), window.TakeUncounted());
    }

    /// <summary>PresentMon holds a frame that was never shown until the next one that was, and writes it after that one.</summary>
    [Fact]
    public void Frames_may_come_out_of_order()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        for (var i = 0; i < 100; i += 2)
        {
            window.Add(Frame(10) with { At = Second * (9 + ((i + 1) / 50d)) }, Second * 12);
            window.Add(Frame(10, double.NaN) with { At = Second * (9 + (i / 50d)) }, Second * 12);
        }

        Assert.Equal(51, Assert.Single(Take(window, 10)).Frames.Count);      // to 10.0, which is in it
        Assert.Equal(49, Assert.Single(Take(window, 11)).Frames.Count);
        Assert.Equal((0, 0), window.TakeUncounted());
    }

    [Fact]
    public void A_frame_from_a_clock_that_is_ahead_is_not_counted()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        for (var i = 0; i < 100; i++)
        {
            window.Add(Frame(10) with { At = Second * (6 + (i / 100d)) }, Second * 5);
        }

        Assert.Empty(Take(window, 7));
        Assert.Equal((100, 0), window.TakeUncounted());
    }

    /// <summary>The performance counter goes on while the PC sleeps: the frames before are not the minute after, whenever they come.</summary>
    [Fact]
    public void Frames_from_before_the_PC_slept_are_not_those_after()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 500, 0, 5);
        for (var i = 0; i < 100; i++)      // drawn before it slept, delivered after it woke up
        {
            window.Add(Frame(10) with { At = Second * (5 + (i / 100d)) }, Second * 3600);
        }

        Fill(window, Frame(20), 200, 3600, 3604);
        var game = Assert.Single(Take(window, 3604));
        Assert.Equal(200, game.Frames.Count);
        Assert.All(game.Frames, f => Assert.Equal(20, f.BetweenPresents));
    }

    [Fact]
    public void Programs_and_swap_chains_are_measured_over_the_same_time_however_late_each_is()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        for (var i = 0; i < 1000; i++)      // one is delivered at once, the other a second later
        {
            window.Add(Frame(10) with { At = Second * (i / 100d) }, Second * (i / 100d));
            window.Add(Frame(10, program: "other.exe", id: 2) with { At = Second * (i / 100d) }, Second * ((i / 100d) + 1));
        }

        Assert.All(Take(window, 5), g => Assert.Equal(500, g.Frames.Count));
        Assert.All(Take(window, 10), g => Assert.Equal(499, g.Frames.Count));
    }

    [Fact]
    public async Task No_frame_is_lost_or_counted_twice_when_a_gather_comes_between()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        const int count = 60_000;
        var read = 0;
        var writer = Task.Run(() =>
        {
            for (var i = 1; i <= count; i++)
            {
                var at = TimeSpan.FromMilliseconds(i);
                window.Add(Frame(1) with { At = at }, at);
                Volatile.Write(ref read, i);
            }
        });
        var got = new List<TimeSpan>();
        for (var end = 1000; end <= count; end += 1000)
        {
            SpinWait.SpinUntil(() => Volatile.Read(ref read) >= Math.Min(count, end + 2000), TimeSpan.FromSeconds(20));
            got.AddRange(Assert.Single(Take(window, end / 1000d)).Frames.Select(f => f.At));
        }

        await writer;
        Assert.Equal(Enumerable.Range(1, count).Select(i => TimeSpan.FromMilliseconds(i)), got);
        Assert.Equal((0, 0), window.TakeUncounted());
    }
}
