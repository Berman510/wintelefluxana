using Wtf.Core;
using Xunit;

namespace Wtf.Tray.Tests;

public class FrameTests
{
    static readonly FrameFact Misnamed = new("powershell", 22232, "SWZeroCompany", 95, 0);

    static FrameState Check(params FrameFact?[] facts) => facts.Aggregate(FrameState.None, (s, f) => s.Next(f));

    [Fact]
    public void Said_after_three_checks_in_a_row_and_degrades_HWiNFO_though_readings_arrive()
    {
        Assert.Equal("", Check(Misnamed, Misnamed).Problem);
        var s = Check(Misnamed, Misnamed, Misnamed);
        Assert.Equal("restart HWiNFO: it records SWZeroCompany's frames as powershell", s.Problem);
        StatusRecord[] records = [.. Records.Interval(Records.T0), .. Records.Interval(Records.T0 + 10, hw: 500, written: 100)];
        var h = TrayHealth.Evaluate(new HealthInput(records, "Running", Records.At(Records.T0 + 12)) { FrameProblem = s.Problem });
        Assert.Equal(new HealthLine(HealthState.Degraded, s.Problem), h.Sensors);
    }

    [Fact]
    public void Stays_while_the_game_runs_and_ends_when_HWiNFO_names_it_or_it_ends()
    {
        var s = Check(Misnamed, Misnamed, Misnamed);
        Assert.Same(s, s.Next(new FrameFact("firefox", 7, "firefox", null, 0)));
        Assert.Same(s, s.Next(null));
        Assert.Equal(FrameState.None, s.Next(Misnamed with { Label = "SWZeroCompany", Gpu = null }));
        Assert.Equal(FrameState.None, s.Next(null, gameRuns: false));
    }

    public static TheoryData<string> NoAlarm => new("named", "video", "editor", "dwm", "desktop app");

    [Theory]
    [MemberData(nameof(NoAlarm))]
    public void No_alarm(string why)
    {
        var f = why switch
        {
            "named" => Misnamed with { Label = "swzerocompany", Gpu = null },
            "video" => Misnamed with { Label = "firefox", LabelGpu = 12 },
            "editor" => Misnamed with { Label = "firefox", Name = "notepad", Gpu = 2 },
            "dwm" => Misnamed with { Label = "dwm" },
            _ => Misnamed with { Label = "Discord", Name = "firefox", Gpu = null },
        };
        Assert.Equal("", Check(f, f, f, f).Problem);
    }

    [Fact]
    public void Counts_only_checks_in_a_row_of_the_same_game_and_the_same_name()
    {
        Assert.Equal("", Check(Misnamed, Misnamed, null, Misnamed).Problem);
        Assert.Equal("", Check(Misnamed, Misnamed, Misnamed with { ProcessId = 5 }).Problem);
        Assert.Equal("", Check(Misnamed, Misnamed with { Label = "pwsh" }, Misnamed).Problem);
    }

    [Fact]
    public void Reads_the_name_HWiNFO_gives_and_the_GPU_only_when_a_game_may_be_in_front()
    {
        static HwinfoReading Reading(string sensor) => new(sensor, "x", "Other", "", 1);
        Assert.Equal("powershell", FrameFact.LabelOf([Reading("CPU"), Reading("PresentMon [powershell.exe]")]));
        Assert.Null(FrameFact.LabelOf([Reading("PresentMon")]));
        var measured = 0;
        FrameFact Fact(string front) => FrameFact.From("powershell", 22232, front, () =>
        {
            measured++;
            return new Dictionary<int, double> { [22232] = 91.5, [50] = 0.4, [51] = 0.2 };
        }, _ => [50, 51]);
        var f = Fact("SWZeroCompany");
        Assert.Equal(91.5, f.Gpu);
        Assert.Equal(0.6, f.LabelGpu, 3);
        Assert.Null(Fact("powershell").Gpu);
        Assert.Null(Fact("firefox").Gpu);
        Assert.Equal(1, measured);
    }

    [Fact]
    public void Leaves_out_the_same_programs_as_the_dashboards() =>
        Assert.Equal(Repository.TrayModule("@(& (Get-Module Tray) { $script:NotGames })").EnumerateArray().Select(e => e.GetString()), GamePrograms.NotGames);
}
