using System.Globalization;

namespace Wtf.Core;

/// <summary>The one-shot sensor scan, <c>Wtf.Collector profile</c> (docs/data-model.md): the PC's
/// readings before the collector has ever run, for the installer. The source is polled over a few
/// seconds and every reading seen in any poll is listed, each with <c>hasValue</c>. What is left out is
/// what the collector leaves out, by the same code: the source's own exclusions, one reading per
/// identity (<see cref="SourceSelection"/>) and readings line protocol refuses. The file is written
/// with <see cref="ProfileFile"/>, and only when something was read.</summary>
public static class ProfileScan
{
    public const string Usage = "usage: Wtf.Collector profile --source lhm|hwinfo --out <absolute file> [--seconds <1-120>]";
    public const int DefaultSeconds = 5, MinSeconds = 1, MaxSeconds = 120;

    public const int Success = 0, Failure = 1, BadArguments = 2;

    /// <summary>The time between polls: HWiNFO's default polling period, and what LHM needs to have
    /// values for the readings it works out from two reads (rates).</summary>
    static readonly TimeSpan Interval = TimeSpan.FromSeconds(1);

    /// <summary>A scan's arguments.</summary>
    public sealed record Request(SensorSource Source, string OutPath, int Seconds);

    /// <summary>The arguments after <c>profile</c>, or null when one is missing, unknown or out of range.</summary>
    public static Request? Parse(IReadOnlyList<string> args)
    {
        ArgumentNullException.ThrowIfNull(args);
        SensorSource? source = null;
        string? outPath = null;
        var seconds = DefaultSeconds;
        for (var i = 0; i < args.Count; i += 2)
        {
            if (i + 1 >= args.Count)
            {
                return null;
            }

            var value = args[i + 1];
            if (args[i] == "--source" && value is "lhm" or "hwinfo")
            {
                source = value == "lhm" ? SensorSource.Lhm : SensorSource.Hwinfo;
            }
            else if (args[i] == "--out" && Path.IsPathFullyQualified(value))
            {
                outPath = value;
            }
            else if (args[i] == "--seconds" && int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var n)
                && n is >= MinSeconds and <= MaxSeconds)
            {
                seconds = n;
            }
            else
            {
                return null;
            }
        }

        return source is { } s && outPath is not null ? new Request(s, outPath, seconds) : null;
    }

    /// <summary>Polls, then writes the scan. Returns <see cref="Success"/> when at least one reading was
    /// read and the file written; otherwise <see cref="Failure"/> with one line on
    /// <paramref name="error"/>, and no file is created or replaced.</summary>
    /// <param name="source">The source, kept for the whole scan (LHM's GPU numbering lives in it).</param>
    /// <param name="request">Where to write, and for how long to poll.</param>
    /// <param name="requireProtectedFolder">As <see cref="ProfileFile.Write"/>: set when privileged.</param>
    /// <param name="output">The one-line result.</param>
    /// <param name="error">Warnings of a successful scan, or the reason it failed.</param>
    /// <param name="elapsed">A monotonic clock (a stopwatch).</param>
    /// <param name="delay">Waits between polls.</param>
    /// <param name="clock">The time the file is stamped with.</param>
    public static int Run(
        IReadingSource source,
        Request request,
        bool requireProtectedFolder,
        TextWriter output,
        TextWriter error,
        Func<TimeSpan> elapsed,
        Action<TimeSpan> delay,
        Func<DateTimeOffset>? clock = null)
    {
        ArgumentNullException.ThrowIfNull(source);
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        ArgumentNullException.ThrowIfNull(elapsed);
        ArgumentNullException.ThrowIfNull(delay);
        var tag = LineProtocol.SourceTag(source.Source);
        var read = new Dictionary<string, CanonicalReading>(StringComparer.Ordinal);
        var withValue = new HashSet<string>(StringComparer.Ordinal);
        var messages = new ErrorReporter();   // each warning once, whichever polls gave it
        using var warnings = new StringWriter();
        string? firstError = null;
        void Warn(string message)
        {
            message = OneLine(message);
            firstError ??= message;
            messages.Report(warnings, "warning: " + message);
        }

        var period = TimeSpan.FromSeconds(request.Seconds);
        var start = elapsed();
        for (var polls = 1; ; polls++)
        {
            var poll = CollectorLoop.PollSafely(source);
            foreach (var message in poll.Errors)
            {
                Warn($"{tag}: {message}");
            }

            // Selection is per poll, as the collector's is per gather: over all polls together, every
            // reading would look listed twice.
            var selection = SourceSelection.Pick(poll.Readings, source.Source);
            foreach (var collision in selection.Collisions)
            {
                Warn(CollectorLoop.CollisionMessage(collision));
            }

            foreach (var reading in selection.Kept)
            {
                if (!CollectorLoop.TryFormat(reading, null, out _, out var refusal))
                {
                    Warn(refusal!);
                    continue;
                }

                var key = reading.MetricKey;
                if (reading.Value is double value && double.IsFinite(value))
                {
                    withValue.Add(key);
                }

                // The identity is the same in every poll; should the source's own names differ, the
                // first by name is listed, so the file does not depend on the order of the polls.
                if (!read.TryGetValue(key, out var listed) || CompareNames(reading, listed) < 0)
                {
                    read[key] = reading;
                }
            }

            // At least two polls, also when one takes longer than the period.
            if (polls >= 2 && elapsed() - start >= period)
            {
                break;
            }

            delay(Interval);
        }

        if (read.Count == 0)
        {
            error.WriteLine($"no readings from {tag}; nothing was written{(firstError is null ? "" : ": " + firstError)}");
            return Failure;
        }

        var readings = CollectorProfile.From(read.Values)
            .Select(r => r with { HasValue = withValue.Contains(r.MetricKey) })
            .ToList();
        var document = new
        {
            schemaVersion = CollectorProfile.SchemaVersion,
            kind = "scan",
            generatedUtc = (clock?.Invoke() ?? DateTimeOffset.UtcNow).ToUniversalTime().ToString("O"),
            // The readings every game gets when the collector captures frames (run --presentmon): known without a game running,
            // and one entry for all games. HWiNFO's are among its readings, for the program it follows at the time.
            processReadings = (source.Source == SensorSource.Lhm ? GameStatistics.Kinds() : []).Select(r => new
            {
                component = LineProtocol.ComponentTag(r.Component),
                sensor = "other[presentmon]",
                reading = r.Reading,
                unit = LineProtocol.UnitTag(r.Unit),
            }),
            readings,
        };
        try
        {
            ProfileFile.Write(request.OutPath, CollectorProfile.Serialize(document), requireProtectedFolder);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            error.WriteLine("profile not written: " + OneLine(ex.Message));
            return Failure;
        }

        error.Write(warnings.ToString());
        output.WriteLine($"{readings.Count} readings ({withValue.Count} with a value) from {tag} written to {request.OutPath}");
        return Success;
    }

    static int CompareNames(CanonicalReading a, CanonicalReading b)
    {
        var bySensor = string.CompareOrdinal(a.SourceSensorName, b.SourceSensorName);
        return bySensor != 0 ? bySensor : string.CompareOrdinal(a.SourceReadingName, b.SourceReadingName);
    }

    static string OneLine(string message) =>
        string.Join(' ', message.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries));
}
