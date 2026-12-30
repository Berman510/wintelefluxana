using System.Diagnostics;
using System.Globalization;

namespace Wtf.Core;

/// <summary>Settings of a collector run.</summary>
/// <param name="Primary">The PC's source; should another source report the same quantity, this one's is written.</param>
/// <param name="ProfilePath">Where the PC's 2.0 profile is written when its readings change; null: not written.</param>
/// <param name="Primary">The PC's source.</param>
/// <param name="ProfilePath">Where to keep the 2.0 profile (<c>--profile-out</c>); null: not written.</param>
/// <param name="RequireProtectedProfileFolder">Write the profile only into an administrators-only folder
/// (<see cref="ProfileFile"/>): set when the collector runs privileged.</param>
/// <param name="Choices">What is not collected (<c>--choices</c>); null: everything is.</param>
public sealed record CollectorOptions(
    SensorSource Primary,
    string? ProfilePath = null,
    bool RequireProtectedProfileFolder = false,
    CollectorChoices? Choices = null);

/// <summary>The collector as a Telegraf <c>execd</c> input with <c>signal = "STDIN"</c> (docs/data-model.md):
/// each line Telegraf writes to standard input asks for one gather. A gather polls every source, applies
/// the one-source rule (<see cref="SourceSelection"/>), and writes one <c>wtf_sensor</c> line per reading
/// that is collected (<see cref="CollectorChoices"/>),
/// stamped with when the source observed it (<see cref="SourcePoll.ObservedAt"/>, else the gather time),
/// plus one <c>wtf_collector_health</c> line per source stamped with the gather time. An observation
/// already written (a source that has not updated since), older than the last one written, or ahead of
/// the clock writes no sensor lines (<see cref="ObservationState"/>). Errors go to standard error, which
/// Telegraf logs, rate-limited (<see cref="ErrorReporter"/>); standard output carries line protocol
/// only. A source that fails is reported and skipped, never the end of the run. The run ends when
/// standard input closes (Telegraf stopping).</summary>
public sealed class CollectorLoop(IReadOnlyList<IReadingSource> sources, CollectorOptions options, Func<DateTimeOffset>? clock = null)
{
    /// <summary>How far ahead of the clock an observation may be (clock granularity, a source's rounding).</summary>
    public static readonly TimeSpan MaxFutureSkew = TimeSpan.FromSeconds(2);

    readonly Func<DateTimeOffset> clock = clock ?? (() => DateTimeOffset.UtcNow);
    readonly ErrorReporter errors = new();
    readonly Dictionary<SensorSource, DateTimeOffset> lastWritten = [];
    string? profileSignature;

    /// <summary>Gathers once per input line until the input ends. Returns the number of gathers.</summary>
    public int Run(TextReader input, TextWriter output, TextWriter error)
    {
        ArgumentNullException.ThrowIfNull(input);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        var gathers = 0;
        while (input.ReadLine() is not null)
        {
            Gather(output, error);
            output.Flush();
            gathers++;
        }

        return gathers;
    }

    /// <summary>One gather: every source polled, one source kept per reading, lines written.</summary>
    public void Gather(TextWriter output, TextWriter error)
    {
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        var time = clock();
        errors.Now = time;
        var all = new List<CanonicalReading>();
        var polled = new List<(SensorSource Source, int Readings, int Errors, double PollMs, ObservationState State, DateTimeOffset At)>();
        foreach (var source in sources)
        {
            var watch = Stopwatch.StartNew();
            var poll = PollSafely(source);
            watch.Stop();
            var tag = LineProtocol.SourceTag(source.Source);
            foreach (var message in poll.Errors)
            {
                errors.Report(error, $"{tag}: {message}");
            }

            var observed = poll.ObservedAt ?? time;
            // A source that reads live hardware observes at gather time: always current. A source with
            // its own observation time (HWiNFO's table) goes through the freshness gate.
            var state = poll.Readings.Count == 0 ? (poll.Errors.Count > 0 ? ObservationState.Failed : ObservationState.Empty)
                : poll.ObservedAt is null ? ObservationState.Written
                : Admit(source.Source, observed, time, error, tag);
            if (state == ObservationState.Written)
            {
                all.AddRange(poll.Readings);
            }

            polled.Add((source.Source, poll.Readings.Count, poll.Errors.Count, Math.Round(watch.Elapsed.TotalMilliseconds, 1), state, observed));
        }

        var selection = SourceSelection.Pick(all, options.Primary);
        // Errors beyond the poll's own: readings a collision left out and readings line protocol
        // refused count against their source, so the health line does not say errors=0 while
        // readings are being dropped.
        var dropped = new Dictionary<SensorSource, int>();
        foreach (var collision in selection.Collisions)
        {
            dropped[collision.Source] = dropped.GetValueOrDefault(collision.Source) + collision.Readings - 1;
            errors.Report(error, CollisionMessage(collision));
        }

        var kept = selection.Kept;
        var written = new Dictionary<SensorSource, int>();
        var refused = new HashSet<CanonicalReading>(ReferenceEqualityComparer.Instance);
        var at = new Dictionary<SensorSource, DateTimeOffset>();
        foreach (var p in polled.Where(p => p.State == ObservationState.Written))
        {
            at[p.Source] = p.At;
        }

        foreach (var reading in kept)
        {
            if (!TryFormat(reading, at.TryGetValue(reading.Source, out var t) ? t : time, out var line, out var refusal))
            {
                errors.Report(error, refusal!);   // this reading is not written; the others are
                refused.Add(reading);
                dropped[reading.Source] = dropped.GetValueOrDefault(reading.Source) + 1;
            }
            else if (line is not null && (options.Choices?.Collects(reading) ?? true))
            {
                WriteLine(output, line);
                written[reading.Source] = written.GetValueOrDefault(reading.Source) + 1;
            }
        }

        foreach (var p in polled)
        {
            // readings: what the source reported; written: the lines it got after selection and
            // validation; state: whether this gather's observation was written (docs/data-model.md).
            WriteLine(output, string.Create(CultureInfo.InvariantCulture,
                $"wtf_collector_health,source={LineProtocol.SourceTag(p.Source)} readings={p.Readings}i,written={written.GetValueOrDefault(p.Source)}i,errors={p.Errors + dropped.GetValueOrDefault(p.Source)}i,poll_ms={p.PollMs},state=\"{StateName(p.State)}\" {Nanoseconds(time)}"));
        }

        // The profile lists the series the PC has (a reading without a value right now included, so
        // the profile does not change each time one comes and goes), not the ones line protocol
        // refused. A reading that is not collected is listed too, so that it can be turned on again.
        // A gather that kept nothing (a failed or repeated poll) leaves the last profile.
        if (kept.Count > 0)
        {
            WriteProfileIfChanged(refused.Count == 0 ? kept : kept.Where(r => !refused.Contains(r)).ToList(), time, error);
        }
    }

    // The rules below are shared with the one-shot scan (ProfileScan), so it lists what this loop writes.

    /// <summary>One poll of a source; a poll that throws is a poll with that error and no readings.</summary>
    internal static SourcePoll PollSafely(IReadingSource source)
    {
        try
        {
            return source.Poll();
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            return new SourcePoll([], [ex.GetType().Name + ": " + ex.Message]);
        }
    }

    /// <summary>One source listing one identity more than once: it cannot tell those sensors apart and
    /// only one of them is written.</summary>
    internal static string CollisionMessage(SourceSelection.Collision collision) =>
        $"{LineProtocol.SourceTag(collision.Source)}: {collision.Readings} readings share the identity '{collision.MetricKey}'; one is kept and the rest are not written ({(collision.ValuesDiffer ? "their values differ" : "their values agree")}) - the source must tell its sensors apart.";

    /// <summary>The reading's line (null when it has nothing to store now), or false with the reason when
    /// line protocol refuses it (<see cref="LineProtocol.Format"/>): then it is not written, nor listed
    /// in a profile.</summary>
    internal static bool TryFormat(CanonicalReading reading, DateTimeOffset? at, out string? line, out string? refusal)
    {
        try
        {
            line = LineProtocol.Format(reading, at);
            refusal = null;
            return true;
        }
        catch (Exception ex) when (ex is InvalidOperationException or ArgumentOutOfRangeException)
        {
            line = null;
            refusal = ex.Message;
            return false;
        }
    }

    /// <summary>Whether a source's observation at <paramref name="at"/> is written. Only a written
    /// observation advances the source's last-written time, so a failed or rejected poll never moves it.</summary>
    ObservationState Admit(SensorSource source, DateTimeOffset at, DateTimeOffset now, TextWriter error, string tag)
    {
        if (at > now + MaxFutureSkew)
        {
            errors.Report(error, $"{tag}: observation time {at:O} is ahead of the clock ({now:O}); not written.");
            return ObservationState.Future;
        }

        if (lastWritten.TryGetValue(source, out var last))
        {
            if (at == last)
            {
                return ObservationState.Repeated;   // nothing new since the last gather: expected, not an error
            }

            if (at < last)
            {
                if (last <= now + MaxFutureSkew)
                {
                    errors.Report(error, $"{tag}: observation time {at:O} is older than the last one written ({last:O}); not written.");
                    return ObservationState.OutOfOrder;
                }

                // The last written time is now ahead of the clock: the clock was set back. Continue from
                // the new time rather than reject every observation until the clock catches up.
                errors.Report(error, $"{tag}: the clock moved back (last observation written {last:O}, now {now:O}); continuing from {at:O}.");
            }
        }

        lastWritten[source] = at;
        return ObservationState.Written;
    }

    static string StateName(ObservationState state) => state switch
    {
        ObservationState.Written => "ok",
        ObservationState.Repeated => "repeated",
        ObservationState.OutOfOrder => "out_of_order",
        ObservationState.Future => "future",
        ObservationState.Empty => "empty",
        _ => "failed",
    };

    void WriteProfileIfChanged(IReadOnlyList<CanonicalReading> kept, DateTimeOffset time, TextWriter error)
    {
        if (options.ProfilePath is null)
        {
            return;
        }

        try
        {
            // Inside the try: a reading the profile cannot list is reported, never the end of the run.
            var profile = CollectorProfile.From(kept);
            var signature = string.Join("\n", profile.Select(p => p.MetricKey + "|" + p.Source));
            if (signature == profileSignature)
            {
                return;
            }

            ProfileFile.Write(options.ProfilePath, CollectorProfile.ToJson(profile, time), options.RequireProtectedProfileFolder);
            profileSignature = signature;   // only once written: a failed write is tried again next gather
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or InvalidOperationException)
        {
            errors.Report(error, $"profile: not written: {ex.Message} Any profile written before is kept.");
        }
    }

    // Line protocol ends lines with LF; WriteLine would end them with CRLF on Windows, and the CR
    // would become part of the timestamp Telegraf parses.
    static void WriteLine(TextWriter output, string line)
    {
        output.Write(line);
        output.Write('\n');
    }

    static string Nanoseconds(DateTimeOffset t) =>
        ((t.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) * 100).ToString(CultureInfo.InvariantCulture);
}

/// <summary>What became of one source's poll in a gather (the health line's <c>state</c>).</summary>
public enum ObservationState
{
    /// <summary>New data, written.</summary>
    Written,

    /// <summary>The same observation as the last one written: nothing new (expected when polled faster than the source updates).</summary>
    Repeated,

    /// <summary>Older than the last observation written: not written.</summary>
    OutOfOrder,

    /// <summary>Ahead of the clock by more than <see cref="CollectorLoop.MaxFutureSkew"/>: not written.</summary>
    Future,

    /// <summary>The poll failed: no readings, errors reported.</summary>
    Failed,

    /// <summary>The poll gave no readings and no errors.</summary>
    Empty,
}

/// <summary>Writes collector errors to standard error without flooding Telegraf's log or growing without
/// bound: a message is written once, then again at most every <see cref="Repeat"/> while it persists.
/// Messages are compared with their numbers masked, so "updated 61 s ago" and "updated 62 s ago" are one
/// message. At most <see cref="Capacity"/> distinct messages are remembered; the oldest is forgotten first.</summary>
public sealed class ErrorReporter
{
    public static readonly TimeSpan Repeat = TimeSpan.FromHours(1);
    public const int Capacity = 256;

    readonly Dictionary<string, DateTimeOffset> lastReported = new(StringComparer.Ordinal);

    /// <summary>The time the reporter uses for its repeat window (the gather time).</summary>
    public DateTimeOffset Now { get; set; } = DateTimeOffset.UtcNow;

    /// <summary>How many distinct messages are remembered.</summary>
    public int Count => lastReported.Count;

    /// <summary>Writes <paramref name="message"/> unless it was written within <see cref="Repeat"/>. Returns whether it was written.</summary>
    public bool Report(TextWriter error, string message)
    {
        ArgumentNullException.ThrowIfNull(error);
        ArgumentNullException.ThrowIfNull(message);
        var key = Mask(message);
        if (lastReported.TryGetValue(key, out var last) && Now - last < Repeat && Now >= last)
        {
            return false;
        }

        if (!lastReported.ContainsKey(key) && lastReported.Count >= Capacity)
        {
            lastReported.Remove(lastReported.MinBy(kv => kv.Value).Key);
        }

        lastReported[key] = Now;
        error.WriteLine(message);
        return true;
    }

    static string Mask(string message)
    {
        var sb = new System.Text.StringBuilder(message.Length);
        var inNumber = false;
        foreach (var c in message)
        {
            if (char.IsAsciiDigit(c))
            {
                if (!inNumber)
                {
                    sb.Append('#');
                }

                inNumber = true;
            }
            else
            {
                inNumber = false;
                sb.Append(c);
            }
        }

        return sb.ToString();
    }
}
