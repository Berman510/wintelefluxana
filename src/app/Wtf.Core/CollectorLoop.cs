using System.Diagnostics;
using System.Globalization;

namespace Wtf.Core;

/// <summary>Settings of a collector run.</summary>
/// <param name="Primary">The PC's source; should another source report the same quantity, this one's is written.</param>
/// <param name="ProfilePath">Where the PC's 2.0 profile is written when its readings change; null: not written.</param>
public sealed record CollectorOptions(
    SensorSource Primary,
    string? ProfilePath = null);

/// <summary>The collector as a Telegraf <c>execd</c> input with <c>signal = "STDIN"</c> (docs/data-model.md):
/// each line Telegraf writes to standard input asks for one gather. A gather polls every source, applies
/// the one-source rule (<see cref="SourceSelection"/>), and writes one <c>wtf_sensor</c> line per reading
/// plus one <c>wtf_collector_health</c> line per source to standard output, all stamped with the gather
/// time. Errors go to standard error, which Telegraf logs; a source that fails is reported and skipped,
/// never the end of the run. The run ends when standard input closes (Telegraf stopping).</summary>
public sealed class CollectorLoop(IReadOnlyList<IReadingSource> sources, CollectorOptions options, Func<DateTimeOffset>? clock = null)
{
    readonly Func<DateTimeOffset> clock = clock ?? (() => DateTimeOffset.UtcNow);
    readonly HashSet<string> reportedErrors = new(StringComparer.Ordinal);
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
        var all = new List<CanonicalReading>();
        var health = new List<string>();
        foreach (var source in sources)
        {
            var watch = Stopwatch.StartNew();
            SourcePoll poll;
            try
            {
                poll = source.Poll();
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                poll = new SourcePoll([], [ex.GetType().Name + ": " + ex.Message]);
            }

            watch.Stop();
            foreach (var message in poll.Errors)
            {
                // The same error every gather would flood Telegraf's log: each is reported once per run.
                if (reportedErrors.Add(LineProtocol.SourceTag(source.Source) + ": " + message))
                {
                    error.WriteLine($"{LineProtocol.SourceTag(source.Source)}: {message}");
                }
            }

            all.AddRange(poll.Readings);
            health.Add(string.Create(CultureInfo.InvariantCulture,
                $"wtf_collector_health,source={LineProtocol.SourceTag(source.Source)} readings={poll.Readings.Count}i,errors={poll.Errors.Count}i,poll_ms={Math.Round(watch.Elapsed.TotalMilliseconds, 1)} {Nanoseconds(time)}"));
        }

        var selection = SourceSelection.Pick(all, options.Primary);
        foreach (var collision in selection.Collisions)
        {
            // One source listing one identity more than once: it cannot tell those sensors apart and
            // only one of them is written. Reported once per run, like the other errors.
            var message = $"{LineProtocol.SourceTag(collision.Source)}: {collision.Readings} readings share the identity '{collision.MetricKey}'; one is kept and the rest are not written ({(collision.ValuesDiffer ? "their values differ" : "their values agree")}) - the source must tell its sensors apart.";
            if (reportedErrors.Add(message))
            {
                error.WriteLine(message);
            }
        }

        var kept = selection.Kept;
        foreach (var reading in kept)
        {
            try
            {
                if (LineProtocol.Format(reading, time) is { } line)
                {
                    WriteLine(output, line);
                }
            }
            catch (InvalidOperationException ex)
            {
                if (reportedErrors.Add(ex.Message))
                {
                    error.WriteLine(ex.Message);
                }
            }
        }

        foreach (var line in health)
        {
            WriteLine(output, line);
        }

        WriteProfileIfChanged(kept, time, error);
    }

    void WriteProfileIfChanged(IReadOnlyList<CanonicalReading> kept, DateTimeOffset time, TextWriter error)
    {
        if (options.ProfilePath is null)
        {
            return;
        }

        var profile = CollectorProfile.From(kept);
        var signature = string.Join("\n", profile.Select(p => p.MetricKey + "|" + p.Source));
        if (signature == profileSignature)
        {
            return;
        }

        try
        {
            CollectorProfile.WriteAtomically(options.ProfilePath, CollectorProfile.ToJson(profile, time));
            profileSignature = signature;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            if (reportedErrors.Add("profile: " + ex.Message))
            {
                error.WriteLine($"profile: {ex.Message}");
            }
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
