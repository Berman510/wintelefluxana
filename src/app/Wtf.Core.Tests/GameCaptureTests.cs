using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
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

        /// <summary>Waits until the capture has read every line.</summary>
        public void WaitUntilRead() => Assert.True(SpinWait.SpinUntil(() => output.Used, Patience));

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
                Interlocked.Increment(ref given);
                parts.Add(part);
            }
        }

        public void End() => parts.CompleteAdding();

        int given, taken, used;

        /// <summary>Everything was read, and what was read was used: its reader is back for more.</summary>
        public bool Used => Volatile.Read(ref used) == Volatile.Read(ref given);

        public override int Read(Span<byte> buffer)
        {
            if (rest.Length == 0)
            {
                Volatile.Write(ref used, taken);
                if (!parts.TryTake(out rest!, Timeout.Infinite))
                {
                    rest = [];
                    return 0;
                }

                taken++;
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

    // The performance counter, and what a test let pass.
    long skipped;

    TimeSpan Now() => Stopwatch.GetElapsedTime(0) + TimeSpan.FromTicks(Interlocked.Read(ref skipped));

    void Skip(TimeSpan time) => Interlocked.Add(ref skipped, time.Ticks);

    /// <summary>Lines of frames drawn at this time (without: now), one right after the other.</summary>
    string[] Frames(int count, string program = "game.exe", TimeSpan? at = null)
    {
        var first = (long)((at ?? Now()).TotalSeconds * Stopwatch.Frequency);
        return Enumerable.Range(0, count).Select(i => PresentMonCsvTests.Line(program, time: (first + (at is null ? 0 : i)).ToString(CultureInfo.InvariantCulture))).ToArray();
    }

    /// <summary>Polls until a poll is as wanted, and gives that poll. A frame's gather comes after the time its line may take
    /// (<see cref="GameFrameWindow.Delivery"/>): a test does not wait for it.</summary>
    (IReadOnlyList<CanonicalReading> Readings, string? Problem) Until(GameCapture games, Func<(IReadOnlyList<CanonicalReading> Readings, string? Problem), bool> wanted)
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

    /// <summary>The first poll that has readings, once every line was read.</summary>
    (IReadOnlyList<CanonicalReading> Readings, string? Problem) Readings(GameCapture games, Func<Fake?> capture)
    {
        games.Poll();
        Assert.True(SpinWait.SpinUntil(() => capture() is not null, Patience));
        capture()!.WaitUntilRead();
        Skip(GameFrameWindow.Delivery);
        return Until(games, p => p.Readings.Count > 0);
    }

    [Fact]
    public void Gives_the_readings_of_the_game_and_leaves_out_programs_that_are_none()
    {
        Fake? fake = null;
        using var games = new GameCapture(() => fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50, "firefox.exe")).Write(Frames(50, "<unknown>")).Write(Frames(50)), Now, Never);
        var (readings, problem) = Readings(games, () => fake);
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
        Fake? fake = null;
        using var games = new GameCapture(() => ++starts < 3 ? throw new IOException(@"C:\x\PresentMon.exe is missing") : fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), Now, Soon);
        Assert.Contains("PresentMon.exe is missing", Until(games, p => p.Problem is not null).Problem);
        Readings(games, () => fake);
        Assert.Null(games.Poll().Problem);
        Assert.Equal(3, starts);
    }

    [Fact]
    public void One_that_ends_is_said_with_its_reason_and_replaced()
    {
        var made = new ConcurrentQueue<Fake>();
        using var games = new GameCapture(() =>
        {
            var fake = new Fake();
            fake = made.IsEmpty ? fake.Say("error: failed to start trace session\r\n(access denied)").End(6) : fake.Write(PresentMonCsvTests.Header).Write(Frames(50));
            made.Enqueue(fake);
            return fake;
        }, Now, TimeSpan.FromMilliseconds(200));
        Assert.Contains("PresentMon ended (exit code 6): error: failed to start trace session (access denied) (trying again in ", Until(games, p => p.Problem is not null).Problem);
        Readings(games, () => made.ElementAtOrDefault(1));
        Assert.True(made.TryDequeue(out var first) && first.Disposed);
    }

    [Fact]
    public void Tries_less_and_less_often()
    {
        var pauses = new ConcurrentQueue<double>();
        var ended = new ManualResetEventSlim();
        using var games = new GameCapture(() => throw new IOException("no"), now: () => TimeSpan.Zero, pause: wait =>
        {
            pauses.Enqueue(wait.TotalSeconds);
            if (pauses.Count < 7)
            {
                return false;
            }

            ended.Set();
            return true;
        });
        games.Poll();
        Assert.True(ended.Wait(Patience));
        Assert.Equal([30, 60, 120, 240, 480, 600, 600], pauses);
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
        var fake = new Fake();
        using var games = new GameCapture(() => fake, Now, Never);
        games.Poll();
        fake.Write(PresentMonCsvTests.Header).Write([.. Enumerable.Repeat("junk", GameCapture.MaxBadLines - 1), new string('y', GameCapture.MaxLineLength * 3), .. Frames(50)]);
        Assert.Null(Readings(games, () => fake).Problem);
        fake.Write([.. Enumerable.Repeat("junk", GameCapture.MaxBadLines)]);
        Assert.Contains("lines that are no frames: junk", Until(games, p => p.Problem is not null).Problem);
    }

    [Fact]
    public void A_flood_is_read_slowly_and_said()
    {
        var fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(GameCapture.MaxLinesPerSecond + 100));
        using var games = new GameCapture(() => fake, now: () => TimeSpan.Zero, firstRetry: Never);      // all of them in the same second
        Until(games, p => p.Problem?.Contains("more than 20000 frames a second", StringComparison.Ordinal) == true);
    }

    [Fact]
    public void Messages_without_end_neither_block_it_nor_are_kept()
    {
        var fake = new Fake();
        for (var i = 0; i < 2000; i++)
        {
            fake.Say(new string('z', 1000));
        }

        using var games = new GameCapture(() => fake, Now, Never);
        games.Poll();
        fake.Write(PresentMonCsvTests.Header).Write(Frames(50));
        Readings(games, () => fake);
        fake.Say(" the end").End(3);
        var problem = Until(games, p => p.Problem is not null).Problem!;
        Assert.Contains("the end", problem);
        Assert.InRange(problem.Length, 100, 700);
    }

    [Fact]
    public void Ends_the_capture_when_the_collector_ends()
    {
        Fake? fake = null;
        var games = new GameCapture(() => fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), Now, Never);
        Readings(games, () => fake);
        games.Dispose();
        Assert.True(fake!.Stops > 0);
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

    // ---- frames that are in no reading, or no longer

    /// <summary>What it gave until then counts, in the gather for that time; then nothing, whatever the last values were.</summary>
    [Fact]
    public void Readings_stop_with_the_capture()
    {
        Fake? fake = null;
        using var games = new GameCapture(() => fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), Now, Never);
        Readings(games, () => fake);
        fake!.Write(Frames(80)).WaitUntilRead();
        fake.End(1);
        Until(games, p => p.Problem is not null);
        Skip(GameFrameWindow.Delivery);
        var (readings, problem) = games.Poll();
        Assert.Equal(23, readings.Count);
        Assert.Contains("PresentMon ended (exit code 1)", problem);
        for (var i = 0; i < 5; i++)
        {
            Skip(TimeSpan.FromSeconds(1));
            (readings, problem) = games.Poll();
            Assert.Empty(readings);
            Assert.Contains("PresentMon ended (exit code 1)", problem);
        }
    }

    [Fact]
    public void Frames_that_come_too_late_are_said()
    {
        var fake = new Fake();
        using var games = new GameCapture(() => fake, Now, Never);
        games.Poll();
        var drawn = Now();
        Skip(TimeSpan.FromSeconds(10));
        Assert.Null(games.Poll().Problem);
        fake.Write(PresentMonCsvTests.Header).Write(Frames(70, at: drawn)).Write(Frames(50)).WaitUntilRead();
        Assert.Contains("game readings: frames not counted: 70 (they came more than 2 s late", games.Poll().Problem);
        Skip(GameFrameWindow.Delivery);
        var (readings, problem) = games.Poll();
        Assert.Equal(23, readings.Count);
        Assert.Null(problem);
    }

    [Fact]
    public void Frames_there_was_no_room_for_are_said()
    {
        // 200 programs' frames of a moment: fewer lines than a second may have, over several seconds of the test's clock.
        var fake = new Fake().Write(PresentMonCsvTests.Header);
        using var games = new GameCapture(() => fake, Now, Never);
        games.Poll();
        for (var written = 0; written < GameFrameWindow.MaxFrames + 100; written += 16_409)
        {
            Skip(TimeSpan.FromSeconds(2));
            fake.Write(Frames(16_409)).WaitUntilRead();
        }

        Assert.Contains($"frames not counted: 100 (more than {GameFrameWindow.MaxFrames} between two gathers)", games.Poll().Problem);
    }

    /// <summary>A gather a minute: a capture that ended and runs again in between leaves a gap in the frames, which must not pass in silence.</summary>
    [Fact]
    public void A_capture_that_ended_between_two_polls_is_said_and_its_frames_count()
    {
        var made = new ConcurrentQueue<Fake>();
        using var games = new GameCapture(() =>
        {
            var fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50));
            made.Enqueue(fake);
            return fake;
        }, Now, Soon);
        games.Poll();
        Assert.True(SpinWait.SpinUntil(() => made.Count == 1, Patience));
        made.First().WaitUntilRead();
        made.First().End(9);
        Assert.True(SpinWait.SpinUntil(() => made.Count == 2, Patience));
        made.Last().WaitUntilRead();
        Skip(GameFrameWindow.Delivery);
        var (readings, problem) = games.Poll();
        Assert.Equal(23, readings.Count);
        Assert.Contains("PresentMon ended (exit code 9)", problem);
        Assert.Contains("it runs again", problem);
        Assert.Null(games.Poll().Problem);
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
        Fake? fake = null;
        using var games = new GameCapture(() => fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), Now, Never);
        Readings(games, () => fake);      // these frames stay in the shortest window for a second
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
        Fake? fake = null;
        using var games = new GameCapture(() => fake = new Fake().Write(PresentMonCsvTests.Header).Write(Frames(50)), Now, Never);
        Readings(games, () => fake);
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
