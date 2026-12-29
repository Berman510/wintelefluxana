using System.Buffers;
using System.Text.Json;

namespace Wtf.Wizard;

/// <summary>
/// One request to <c>Invoke-Setup.ps1</c> (docs/app-design.md, Setup). Parameters are install.ps1 parameter names;
/// secrets are kept apart, so that nothing that describes a request (the summary, an error) can show one.
/// </summary>
internal sealed class SetupRequest(string operation)
{
    public string Operation { get; } = operation;

    /// <summary>Text, whole numbers, switches (true or false) and lists of texts, by install.ps1's parameter name.</summary>
    public SortedDictionary<string, object> Parameters { get; } = new(StringComparer.Ordinal);

    public Dictionary<string, string> Secrets { get; } = new(StringComparer.Ordinal);

    /// <summary>The request as the script reads it from standard input. The caller clears the bytes after sending them.</summary>
    public byte[] ToUtf8Json()
    {
        var buffer = new ArrayBufferWriter<byte>(1024);
        using (var json = new Utf8JsonWriter(buffer))
        {
            json.WriteStartObject();
            json.WriteNumber("schema", 1);
            json.WriteString("operation", Operation);
            json.WriteStartObject("parameters");
            foreach (var (name, value) in Parameters)
            {
                switch (value)
                {
                    case bool b: json.WriteBoolean(name, b); break;
                    case int i: json.WriteNumber(name, i); break;
                    case string s: json.WriteString(name, s); break;
                    case string[] list:      // an empty one is said as well: it means none
                        json.WriteStartArray(name);
                        foreach (var one in list) json.WriteStringValue(one);
                        json.WriteEndArray();
                        break;
                    default: throw new InvalidOperationException($"{name} has a type a request cannot carry.");
                }
            }
            json.WriteEndObject();
            json.WriteStartObject("secrets");
            foreach (var (name, value) in Secrets) json.WriteString(name, value);
            json.WriteEndObject();
            json.WriteEndObject();
        }
        var bytes = buffer.WrittenSpan.ToArray();
        buffer.Clear();
        return bytes;
    }

    public override string ToString() => $"{Operation} ({string.Join(", ", Parameters.Keys)})";
}

internal enum LogLevel { Info, Ok, Warn, Error }

/// <summary>A line the script wrote while it worked.</summary>
internal sealed record LogLine(LogLevel Level, string Text)
{
    /// <summary>The name of the step this line starts ("==> Staging"), or null.</summary>
    public string? Step => Text.StartsWith("==> ", StringComparison.Ordinal) ? Text[4..].Trim() : null;

    /// <summary>The line as the log shows it: a warning says so in words, not only by its colour in a console.</summary>
    public string Display => Level == LogLevel.Warn ? "WARNING: " + Text.TrimStart() : Text;
}

/// <summary>How an operation ended. <see cref="Data"/> is the script's own object, by operation.</summary>
internal sealed record SetupResult(bool Ok, int ExitCode, string Message, JsonElement Data)
{
    public const int StoppedByUser = -1;
    public const int NoResult = -2;

    public static SetupResult Failed(int exitCode, string message) => new(false, exitCode, message, default);

    public string? Text(string name) =>
        Data.ValueKind == JsonValueKind.Object && Data.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
}

/// <summary>The lines the script writes: log lines, then one result.</summary>
internal static class SetupProtocol
{
    /// <summary>
    /// Reads one line: a log line, or the result. A line that is not one of ours (something wrote past the script) is
    /// shown as it is rather than lost; it can never count as a result.
    /// </summary>
    public static (LogLine? Log, SetupResult? Result) Parse(string line)
    {
        if (string.IsNullOrWhiteSpace(line)) return (null, null);
        try
        {
            using var doc = JsonDocument.Parse(line);
            var o = doc.RootElement;
            if (o.ValueKind == JsonValueKind.Object && o.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String)
            {
                if (type.ValueEquals("log")) return (new LogLine(Level(o), Str(o, "text")), null);
                if (type.ValueEquals("result") && o.TryGetProperty("ok", out var ok) && ok.ValueKind is JsonValueKind.True or JsonValueKind.False &&
                    o.TryGetProperty("exitCode", out var code) && code.TryGetInt32(out var exitCode))
                {
                    var data = o.TryGetProperty("data", out var d) ? d.Clone() : default;
                    return (null, new SetupResult(ok.GetBoolean(), exitCode, Str(o, "message"), data));
                }
            }
        }
        catch (JsonException) { }
        return (new LogLine(LogLevel.Info, line), null);
    }

    private static string Str(JsonElement o, string name) =>
        o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";

    private static LogLevel Level(JsonElement o) => Str(o, "level") switch
    {
        "ok" => LogLevel.Ok,
        "warn" => LogLevel.Warn,
        "error" => LogLevel.Error,
        _ => LogLevel.Info,
    };
}
