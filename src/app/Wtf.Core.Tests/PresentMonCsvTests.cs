using System.Diagnostics;
using System.Globalization;
using Xunit;

namespace Wtf.Core.Tests;

public sealed class PresentMonCsvTests
{
    /// <summary>The header PresentMon 2.6.1 writes with the collector's options.</summary>
    internal const string Header = "Application,ProcessID,SwapChainAddress,PresentRuntime,SyncInterval,PresentFlags,AllowsTearing,PresentMode,TimeInQPC,"
        + "MsBetweenSimulationStart,MsBetweenPresents,MsBetweenDisplayChange,MsInPresentAPI,MsRenderPresentLatency,MsUntilDisplayed,CPUStartQPC,"
        + "MsBetweenAppStart,MsCPUBusy,MsCPUWait,MsGPULatency,MsGPUTime,MsGPUBusy,MsGPUWait,MsAnimationError,AnimationTime,MsFlipDelay";

    /// <summary>A line of that output.</summary>
    internal static string Line(string program = "game.exe", int id = 42, string chain = "0x1F0", string presents = "10.00000000000000", string displays = "10.5",
        string frame = "9.9", string cpuBusy = "7", string cpuWait = "2.9", string gpuBusy = "8", string gpuWait = "1.5", string error = "-0.25", string time = "1234567890") =>
        $"{program},{id},{chain},DXGI,0,0,1,Hardware: Independent Flip,{time},NA,{presents},{displays},0.05,1.2,12.5,1234560000,{frame},{cpuBusy},{cpuWait},0.4,8.1,{gpuBusy},{gpuWait},{error},500.1,NA";

    [Fact]
    public void Reads_a_frame()
    {
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(), out var f));
        Assert.Equal(new PresentedFrame("game.exe", 42, "0x1F0", 10, 10.5, 9.9, 7, 2.9, 8, 1.5, -0.25, Stopwatch.GetElapsedTime(0, 1234567890)), f);
    }

    /// <summary>TimeInQPC is the performance counter, as Stopwatch has it: only so can a frame's time be compared with a gather's.</summary>
    [Fact]
    public void A_frames_time_is_on_the_clock_of_the_gathers()
    {
        var before = Stopwatch.GetTimestamp();
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(time: before.ToString(CultureInfo.InvariantCulture)), out var f));
        Assert.InRange(Stopwatch.GetElapsedTime(0) - f.At, TimeSpan.Zero, TimeSpan.FromSeconds(30));
    }

    /// <summary>It could not be said when it was drawn.</summary>
    [Theory]
    [InlineData("NA")]
    [InlineData("")]
    [InlineData("-5")]
    [InlineData("12.5")]
    public void A_line_without_a_time_is_no_frame(string time) => Assert.False(PresentMonCsv.FromHeader(Header).TryRead(Line(time: time), out _));

    [Theory]
    [InlineData("\uFEFF", "")]      // PresentMon's files begin with a byte order mark
    [InlineData("", "\r")]
    public void Reads_the_line_ends_and_byte_order_mark_PresentMon_writes(string before, string after)
    {
        Assert.True(PresentMonCsv.FromHeader(before + Header + after).TryRead(Line() + after, out var f));
        Assert.Equal(-0.25, f.AnimationError);
        Assert.Equal(10, f.BetweenPresents);
    }

    [Fact]
    public void Knows_the_names_of_the_v2_metrics()
    {
        var csv = PresentMonCsv.FromHeader("Application,ProcessID,SwapChainAddress,CPUStartQPC,FrameTime,CPUBusy,CPUWait,GPULatency,GPUTime,GPUBusy,GPUWait,DisplayLatency,DisplayedTime,AnimationError");
        Assert.True(csv.TryRead("game.exe,42,0x1F0,1,10,7,3,1,8,6,4,20,11,0.5", out var f));
        Assert.Equal(new PresentedFrame("game.exe", 42, "0x1F0", 10, 11, 10, 7, 3, 6, 4, 0.5, Stopwatch.GetElapsedTime(0, 1)), f);
    }

    [Fact]
    public void Finds_columns_by_name_and_does_without_those_that_are_not_needed()
    {
        var csv = PresentMonCsv.FromHeader("Application,New,MsBetweenPresents,ProcessID,TimeInQPC,SwapChainAddress");
        Assert.True(csv.TryRead("game.exe,x,16.6,42,5,0x1F0", out var f));
        Assert.Equal(("game.exe", 42, 16.6), (f.Program, f.ProcessId, f.BetweenPresents));
        Assert.True(double.IsNaN(f.GpuBusy));
    }

    [Theory]
    [InlineData("")]
    [InlineData("error: something else")]
    [InlineData("Application,ProcessID,SwapChainAddress")]           // no frame times
    [InlineData("Application,ProcessID,SwapChainAddress,TimeInQPC")]
    [InlineData("Application,ProcessID,SwapChainAddress,MsBetweenPresents")]                    // nothing that says when
    [InlineData("Application,ProcessID,SwapChainAddress,TimeInSeconds,MsBetweenPresents")]      // since a start only PresentMon knows
    [InlineData("ProcessID,Application,SwapChainAddress,MsBetweenPresents,TimeInQPC")]
    public void Refuses_a_header_that_is_not_one(string header) => Assert.Throws<InvalidDataException>(() => PresentMonCsv.FromHeader(header));

    [Theory]
    [InlineData("NA")]
    [InlineData("")]
    [InlineData("0.00000000000000")]      // occurs, and would be an endless framerate
    [InlineData("-3")]
    [InlineData("10000.1")]               // a pause
    [InlineData("nan")]
    [InlineData("Infinity")]
    [InlineData("1e999")]
    [InlineData("12;5")]
    public void A_time_no_frame_can_have_is_left_out(string time)
    {
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(presents: time), out var f));
        Assert.True(double.IsNaN(f.BetweenPresents));
        Assert.Equal(10.5, f.BetweenDisplayChanges);
    }

    [Fact]
    public void Busy_and_wait_can_be_nothing_but_not_less()
    {
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(cpuWait: "0", gpuWait: "-1"), out var f));
        Assert.Equal(0, f.CpuWait);
        Assert.True(double.IsNaN(f.GpuWait));
    }

    [Theory]
    [InlineData("")]
    [InlineData("game.exe,42")]
    [InlineData("warning: PresentMon says something, with commas")]
    public void A_line_that_is_no_frame_is_not_read(string line) => Assert.False(PresentMonCsv.FromHeader(Header).TryRead(line, out _));

    [Fact]
    public void A_line_without_a_process_id_or_a_name_is_not_read()
    {
        var csv = PresentMonCsv.FromHeader(Header);
        Assert.False(csv.TryRead(Line(program: ""), out _));
        Assert.False(csv.TryRead(Line().Replace(",42,", ",x,", StringComparison.Ordinal), out _));
    }

    /// <summary>The name is the only text a user chooses, and PresentMon does not quote it: it must not move the numbers.</summary>
    [Theory]
    [InlineData("a,b.exe")]
    [InlineData("x,7,0x0,DXGI.exe")]
    [InlineData("Spiel \u00fcber \u6e38\u620f.exe")]
    public void A_name_may_have_commas_and_any_letters(string name)
    {
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(program: name), out var f));
        Assert.Equal((name, 42, 10d, -0.25), (f.Program, f.ProcessId, f.BetweenPresents, f.AnimationError));
    }

    [Fact]
    public void A_program_PresentMon_does_not_know_has_no_name()
    {
        Assert.True(PresentMonCsv.FromHeader(Header).TryRead(Line(program: "<unknown>"), out var f));
        Assert.Equal("", f.Program);
    }
}
