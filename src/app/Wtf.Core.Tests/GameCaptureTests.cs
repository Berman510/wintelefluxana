using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using Xunit;

namespace Wtf.Core.Tests;

/// <summary>The frame capture's life: whatever it does, a gather of the sensors goes on.</summary>
public sealed class GameCaptureTests
{
    static readonly TimeSpan Soon = TimeSpan.FromMilliseconds(20), Never = TimeSpan.FromHours(1), Patience = TimeSpan.FromSeconds(20);

    /// <summary>A capture whose output a test writes.</summary>
    sealed class Fake : ICaptureProcess
    {
        readonly Feed output = new(), messages = new();
        readonly ManualResetEventSlim ended = new();
        int code;

        public int Stops;
        public bool Disposed;

        /// <summary>It does not end when it is told to.</summary>
        public bool Hangs { get; init; }

        public Stream Output => output;

        public Stream Messages => messages;

        public Fake Write(params string[] lines)
        {
            output.Add(Encoding.UTF8.GetBytes(string.Concat(lines.Select(l => l + "\r\n"))));
            return this;
        }

        public Fake Say(string text)
        {
            messages.Add(Encoding.UTF8.GetBytes(text));
            return this;
        }

        public Fake End(int exitCode)
        {
            code = exitCode;
            ended.Set();
            output.End();
            messages.End();
            return this;
        }

        public void Stop()
        {
            Interlocked.Increment(ref Stops);
            if (!Hangs)
            {
                End(0);
            }
        }

        public int? WaitForExit(TimeSpan wait) => ended.Wait(Hangs ? TimeSpan.Zero : wait) ? code : null;

        public void Dispose()
        {
            Disposed = true;
            End(1);
        }
    }

    sealed class Feed : Stream
    {
        readonly BlockingCollection<byte[]> parts = [];
        byte[] rest = [];

        public void Add(byte[] part)
        {
            if (!parts.IsAddingCompleted)
            {
                parts.Add(part);
            }
        }

        public void End() => parts.CompleteAdding();

        public override int Read(Span<byte> buffer)
        {
            if (rest.Length == 0 && !parts.TryTake(out rest!, Timeout.Infinite))
            {
                rest = [];
                return 0;
            }

            var n = Math.Min(buffer.Length, rest.Length);
            rest.AsSpan(0, n).CopyTo(buffer);
            rest = rest[n..];
            return n;
        }

        public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    static string[] Frames(int count, string program = "game.exe") => Enumerable.Repeat(PresentMonCsvTests.Line(program), count).ToArray();

    /// <summary>Polls until a poll is as wanted, and gives that poll.</summary>
    static (IReadOnlyList<CanonicalReading> Readings, string? Problem) Until(GameCapture games, Func<(IReadOnlyList<CanonicalReading> Readings, string? Problem), bool> wanted)
    {
        var watch = Stopwatch.StartNew();
        while (true)
        {
            var poll = games.Poll();
            if (wanted(poll))
            {
                return poll;
            }

            Assert.True(watch.Elapsed < Patience, $"not within {Patience.TotalSeconds} s; last: {poll.Readings.Count} readings, {poll.Problem ?? "no problem"}");
            Thread.Sleep(5);
        }
    }

    [Fact]
    public void Gives_the_readings_of_the_game_and_leaves_out_programs_that_are_none()
    {
        using var games = new GameCapture(() => new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50, "firefox.exe")).Write(Frames(50, "<unknown>")).Write(Frames(50)), firstRetry: Never);
        var (readings, problem) = Until(games, p => p.Readings.Count > 0);
        Assert.Null(problem);
        Assert.Equal(23, readings.Count);
        Assert.All(readings, r => Assert.Equal(("game.exe", "other[presentmon_game_exe]", SensorSource.Lhm), (r.Tags["process"], r.Sensor, r.Source)));
        Assert.Equal(100, readings.Single(r => r.Reading == "framerate_presented_avg").Value!.Value, 6);
    }

    [Fact]
    public void Nothing_starts_before_the_first_poll()
    {
        var starts = 0;
        using (new GameCapture(() => { Interlocked.Increment(ref starts); return new Fake(); }))
        {
            Thread.Sleep(50);
        }

        Assert.Equal(0, starts);
    }

    [Fact]
    public void No_game_is_no_problem()
    {
        using var games = new GameCapture(() => new Fake());
        for (var i = 0; i < 5; i++)
        {
            var (readings, problem) = games.Poll();
            Assert.Empty(readings);
            Assert.Null(problem);
            Thread.Sleep(10);
        }
    }

    [Fact]
    public void One_that_cannot_start_is_said_and_tried_again()
    {
        var starts = 0;
        using var games = new GameCapture(() => ++starts < 3 ? throw new IOException(@"C:\x\PresentMon.exe is missing") : new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), firstRetry: Soon);
        Assert.Contains("PresentMon.exe is missing", Until(games, p => p.Problem is not null).Problem);
        Assert.Null(Until(games, p => p.Readings.Count > 0).Problem);
        Assert.Equal(3, starts);
    }

    [Fact]
    public void One_that_ends_is_said_with_its_reason_and_replaced()
    {
        var made = new ConcurrentQueue<Fake>();
        using var games = new GameCapture(() =>
        {
            var fake = new Fake();
            made.Enqueue(fake);
            return made.Count == 1 ? fake.Say("error: failed to start trace session\r\n(access denied)").End(6) : fake.Write(PresentMonCsvTests.Header).Write(Frames(50));
        }, firstRetry: TimeSpan.FromMilliseconds(200));
        Assert.Contains("PresentMon ended (exit code 6): error: failed to start trace session (access denied) (trying again in ", Until(games, p => p.Problem is not null).Problem);
        Until(games, p => p.Readings.Count > 0);
        Assert.True(made.TryDequeue(out var first) && first.Disposed);
    }

    [Fact]
    public void Tries_less_and_less_often()
    {
        var at = new ConcurrentQueue<TimeSpan>();
        var watch = Stopwatch.StartNew();
        using var games = new GameCapture(() => { at.Enqueue(watch.Elapsed); throw new IOException("no"); }, firstRetry: TimeSpan.FromMilliseconds(50));
        Until(games, _ => at.Count >= 5);
        var waits = at.Zip(at.Skip(1), (a, b) => (b - a).TotalMilliseconds).ToList();
        // 50, 100, 200, 400: at least that long each, however slow this PC is.
        Assert.All(waits.Take(4).Select((wait, i) => (wait, least: 50 * Math.Pow(2, i))), w => Assert.True(w.wait >= w.least * 0.9, $"{w.wait} ms, expected {w.least}"));
    }

    [Theory]
    [InlineData("PresentMon 1.10: unknown option")]
    [InlineData("")]
    public void Output_that_is_no_table_ends_the_capture(string line)
    {
        var fake = new Fake();
        using var games = new GameCapture(() => fake.Write(line.Length > 0 ? line : new string('x', GameCapture.MaxLineLength * 3)), firstRetry: Never);
        Assert.Contains("not a PresentMon 2.x table", Until(games, p => p.Problem is not null).Problem);
        Assert.True(fake.Stops > 0);
    }

    [Fact]
    public void Lines_that_are_no_frames_are_skipped_but_not_without_end()
    {
        var fake = new Fake().Write(PresentMonCsvTests.Header).Write([.. Enumerable.Repeat("junk", GameCapture.MaxBadLines - 1), new string('y', GameCapture.MaxLineLength * 3), .. Frames(50)]);
        using var games = new GameCapture(() => fake, firstRetry: Never);
        Assert.Null(Until(games, p => p.Readings.Count > 0).Problem);
        fake.Write([.. Enumerable.Repeat("junk", GameCapture.MaxBadLines)]);
        Assert.Contains("lines that are no frames: junk", Until(games, p => p.Problem is not null).Problem);
    }

    [Fact]
    public void A_flood_is_read_slowly_and_said()
    {
        var fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(GameCapture.MaxLinesPerSecond + 100));
        using var games = new GameCapture(() => fake, now: () => TimeSpan.Zero, firstRetry: Never);      // all of them in the same second
        Assert.Contains("more than 20000 frames a second", Until(games, p => p.Problem is not null).Problem);
    }

    [Fact]
    public void Messages_without_end_neither_block_it_nor_are_kept()
    {
        var fake = new Fake();
        for (var i = 0; i < 2000; i++)
        {
            fake.Say(new string('z', 1000));
        }

        using var games = new GameCapture(() => fake.Write(PresentMonCsvTests.Header).Write(Frames(50)), firstRetry: Never);
        Until(games, p => p.Readings.Count > 0);
        fake.Say(" the end").End(3);
        var problem = Until(games, p => p.Problem is not null).Problem!;
        Assert.Contains("the end", problem);
        Assert.InRange(problem.Length, 100, 700);
    }

    [Fact]
    public void Ends_the_capture_when_the_collector_ends()
    {
        var fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50));
        var games = new GameCapture(() => fake, firstRetry: Never);
        Until(games, p => p.Readings.Count > 0);
        games.Dispose();
        Assert.True(fake.Stops > 0);
        Assert.True(fake.Disposed);
        games.Dispose();
        Assert.Empty(games.Poll().Readings);
    }

    [Fact]
    public void The_collector_ends_in_time_with_a_capture_that_does_not()
    {
        var fake = new Fake { Hangs = true };
        var started = new ManualResetEventSlim();
        var games = new GameCapture(() => { started.Set(); return fake; }, firstRetry: Never);
        games.Poll();
        Assert.True(started.Wait(Patience));
        var watch = Stopwatch.StartNew();
        games.Dispose();
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(10), $"{watch.Elapsed}");
    }

    /// <summary>Starting can take long (a virus scanner): the sensors do not wait for it.</summary>
    [Fact]
    public void A_gather_does_not_wait_for_a_start_that_hangs()
    {
        using var go = new ManualResetEventSlim();
        using var games = new GameCapture(() => { go.Wait(Patience); return new Fake(); }, firstRetry: Never);
        var watch = Stopwatch.StartNew();
        Assert.Empty(games.Poll().Readings);
        Assert.Empty(games.Poll().Readings);
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5), $"{watch.Elapsed}");
        go.Set();
    }

    // ---- with the sensors

    sealed class Sensors(SourcePoll poll) : IReadingSource
    {
        public SensorSource Source => SensorSource.Lhm;

        public SourcePoll Poll() => poll;
    }

    static readonly CanonicalReading Cpu = new(ComponentKind.Cpu, "cpu", "cpu_package_temperature", CanonicalUnit.Celsius, SensorSource.Lhm, 50.5, "CPU", "Package", new Dictionary<string, string?>());

    static (string Lines, string Errors) Gather(IReadingSource source, string? choices = null)
    {
        using var output = new StringWriter();
        using var error = new StringWriter();
        new CollectorLoop([source], new CollectorOptions(SensorSource.Lhm, Choices: choices is null ? null : CollectorChoices.Parse(choices))).Gather(output, error);
        return (output.ToString(), error.ToString());
    }

    [Fact]
    public void Writes_the_games_lines_next_to_the_sensors_as_choices_say()
    {
        using var games = new GameCapture(() => new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), firstRetry: Never);
        Until(games, p => p.Readings.Count > 0);      // these frames stay in the shortest window for a second
        var (lines, errors) = Gather(new SourceWithGames(new Sensors(new SourcePoll([Cpu], [])), games),
            """{ "schemaVersion": 1, "notCollected": ["presentmon|animation_error_avg|ms"], "hiddenSensors": [], "hiddenPanels": [] }""");
        Assert.Equal("", errors);
        Assert.Contains("wtf_sensor,component=cpu", lines);
        Assert.Contains("process=game.exe,reading=framerate_presented_1_low,sensor=other[presentmon_game_exe],source=lhm,unit=fps value=100", lines);
        Assert.DoesNotContain("animation_error_avg", lines);
        Assert.Contains("readings=24i,written=23i,errors=0i", lines);
    }

    [Fact]
    public void Sensors_are_written_while_the_capture_fails()
    {
        using var games = new GameCapture(() => throw new IOException("PresentMon.exe is missing"), firstRetry: Never);
        Until(games, p => p.Problem is not null);
        var (lines, errors) = Gather(new SourceWithGames(new Sensors(new SourcePoll([Cpu], [])), games));
        Assert.Contains("wtf_sensor,component=cpu", lines);
        Assert.Contains("written=1i,errors=1i", lines);
        Assert.Contains("state=\"ok\"", lines);
        Assert.Contains("lhm: game readings: PresentMon could not be used: PresentMon.exe is missing", errors);
    }

    /// <summary>The tray and the installer read the health line: sensors that are gone must not be hidden by a game.</summary>
    [Fact]
    public void Sensors_that_fail_stay_failed_with_a_game_running()
    {
        using var games = new GameCapture(() => new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), firstRetry: Never);
        Until(games, p => p.Readings.Count > 0);
        var (lines, _) = Gather(new SourceWithGames(new Sensors(new SourcePoll([], ["no driver"])), games));
        Assert.Contains("state=\"failed\"", lines);
        Assert.DoesNotContain("wtf_sensor", lines);
    }

    [Fact]
    public void Frames_are_not_captured_when_no_game_reading_is_collected()
    {
        string Choices(IEnumerable<string> off) => $$"""{ "schemaVersion": 1, "notCollected": [{{string.Join(',', off.Select(i => $"\"{i}\""))}}], "hiddenSensors": [], "hiddenPanels": [] }""";
        var ids = GameStatistics.Kinds().Select(CollectorChoices.Id).ToList();
        Assert.True(CollectorChoices.Everything.CollectsGames);
        Assert.True(CollectorChoices.Parse(Choices(ids.Skip(1))).CollectsGames);
        Assert.False(CollectorChoices.Parse(Choices(ids)).CollectsGames);
    }
}
