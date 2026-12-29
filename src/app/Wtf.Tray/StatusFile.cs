using System.Text;
using System.Text.Json;

namespace Wtf.Tray;

/// <summary>One record of Telegraf's JSON status stream.</summary>
internal sealed record StatusRecord(string Name, long Timestamp, IReadOnlyDictionary<string, string> Tags, IReadOnlyDictionary<string, double> Numbers, IReadOnlyDictionary<string, string> Texts)
{
    public double? Number(string field) => Numbers.TryGetValue(field, out var v) ? v : null;

    public string Text(string field) => Texts.GetValueOrDefault(field, "");

    public string Tag(string name) => Tags.GetValueOrDefault(name, "");
}

/// <summary>The newest records of the status file: a bounded piece from its end, and what is left of that from the newest
/// rotated file while the current one is shorter, read without blocking Telegraf's writes or rotation. A partial or malformed line is
/// skipped, and so is a record dated in the future.</summary>
internal sealed record StatusFile(IReadOnlyList<StatusRecord> Records, int Skipped, bool Exists)
{
    /// <summary>What the health rules look back over, ten intervals or 45 seconds, with room to spare: one interval is about
    /// 3.5 KB (a record for each of Telegraf's inputs).</summary>
    public const int DefaultMaxBytes = 65536;

    public static readonly StatusFile Missing = new([], 0, false);

    public static StatusFile Read(string path, DateTimeOffset now, int maxBytes = DefaultMaxBytes)
    {
        var limit = Math.Max(1024, maxBytes);
        var folder = Path.GetDirectoryName(path)!;
        var current = new FileInfo(path);
        var exists = current.Exists;
        var rotated = Directory.Exists(folder)
            ? new DirectoryInfo(folder).EnumerateFiles($"{Path.GetFileNameWithoutExtension(path)}.*{Path.GetExtension(path)}").MaxBy(f => f.LastWriteTimeUtc) : null;
        if (!exists && rotated is null)
        {
            return Missing;
        }

        var skipped = 0;
        var lines = exists ? Tail(path, limit, ref skipped) : [];
        var rest = limit - (exists ? current.Length : 0);
        if (rotated is not null && rest > 0)
        {
            lines = [.. Tail(rotated.FullName, (int)rest, ref skipped), .. lines];
        }

        var latest = now.ToUnixTimeSeconds() + 60;
        var records = new List<StatusRecord>();
        foreach (var line in lines.Where(l => !string.IsNullOrWhiteSpace(l)))
        {
            if (Parse(line) is { } r && r.Timestamp > 0 && r.Timestamp <= latest)
            {
                records.Add(r);
            }
            else
            {
                skipped++;
            }
        }

        return new StatusFile(records, skipped, true);
    }

    static string[] Tail(string path, int maxBytes, ref int skipped)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var start = Math.Max(0, stream.Length - maxBytes);
            stream.Position = start;
            var buffer = new byte[stream.Length - start];
            var read = stream.ReadAtLeast(buffer, buffer.Length, throwOnEndOfStream: false);
            var lines = Encoding.UTF8.GetString(buffer, 0, read).Split('\n');
            return start > 0 ? lines[1..] : lines;      // the first one is cut
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            skipped++;
            return [];
        }
    }

    static StatusRecord? Parse(string line)
    {
        try
        {
            using var json = JsonDocument.Parse(line);
            var o = json.RootElement;
            var name = JsonText.Text(o, "name");
            if (name.Length == 0 || JsonText.Get(o, "fields") is not { ValueKind: JsonValueKind.Object } fields
                || JsonText.Get(o, "timestamp") is not { ValueKind: JsonValueKind.Number } time || !time.TryGetInt64(out var timestamp))
            {
                return null;
            }

            var tags = new Dictionary<string, string>(StringComparer.Ordinal);
            if (JsonText.Get(o, "tags") is { ValueKind: JsonValueKind.Object } t)
            {
                foreach (var p in t.EnumerateObject())
                {
                    tags[p.Name] = JsonText.Text(p.Value);
                }
            }

            var numbers = new Dictionary<string, double>(StringComparer.Ordinal);
            var texts = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var p in fields.EnumerateObject())
            {
                if (p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetDouble(out var d))
                {
                    numbers[p.Name] = d;
                }
                else if (p.Value.ValueKind == JsonValueKind.String)
                {
                    texts[p.Name] = p.Value.GetString()!;
                }
            }

            return new StatusRecord(name, timestamp, tags, numbers, texts);
        }
        catch (JsonException)
        {
            return null;
        }
    }
}
