using Xunit;

namespace Wtf.Core.Tests;

public sealed class GameStatisticsTests
{
    static PresentedFrame Frame(double ms, double? displayed = null, string program = "game.exe", int id = 1, string chain = "0x1") =>
        new(program, id, chain, ms, displayed ?? ms, ms, ms * 0.6, ms * 0.4, ms * 0.7, ms * 0.3, -0.5);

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
            window.Add(frame, Second * (from + ((to - from) * i / count)));
        }
    }

    [Fact]
    public void A_gather_has_the_frames_since_the_one_before()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 100, 0, 10);
        Assert.Equal(100, Assert.Single(window.Take(Second * 10)).Frames.Count);
        Fill(window, Frame(20), 50, 10, 20);
        Assert.Equal(50, Assert.Single(window.Take(Second * 20)).Frames.Count);
        Assert.Empty(window.Take(Second * 30));
    }

    [Fact]
    public void A_window_is_never_shorter_than_a_second_or_longer_than_a_minute()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 1000, 0, 10);
        window.Take(Second * 10);
        Assert.InRange(Assert.Single(window.Take(Second * 10.1)).Frames.Count, 85, 95);

        window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 10_000, 0, 100);
        Assert.InRange(Assert.Single(window.Take(Second * 100)).Frames.Count, 5995, 6005);
    }

    [Fact]
    public void A_program_that_hardly_draws_is_not_a_game()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(400), 25, 0, 10);
        Fill(window, Frame(300, program: "slow.exe"), 31, 0, 10);
        Assert.Equal("slow.exe", Assert.Single(window.Take(Second * 10)).Program);
    }

    [Fact]
    public void The_busiest_swap_chain_of_a_program_counts_and_only_that()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(10), 100, 0, 10);
        Fill(window, Frame(20, chain: "0x2"), 200, 0, 10);
        Fill(window, Frame(30, program: "GAME.exe", id: 2), 50, 0, 10);
        var game = Assert.Single(window.Take(Second * 10));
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

        Assert.Equal(["p10.exe", "p9.exe", "p8.exe", "p7.exe"], window.Take(Second * 10).Select(g => g.Program));
    }

    [Fact]
    public void Too_many_frames_cost_the_oldest_not_more_memory()
    {
        var window = new GameFrameWindow(TimeSpan.Zero);
        Fill(window, Frame(99), GameFrameWindow.MaxFrames, 0, 5);
        Fill(window, Frame(1), GameFrameWindow.MaxFrames, 5, 10);
        var game = Assert.Single(window.Take(Second * 10));
        Assert.Equal(GameFrameWindow.MaxFrames, game.Frames.Count);
        Assert.All(game.Frames, f => Assert.Equal(1, f.BetweenPresents));
    }
}
