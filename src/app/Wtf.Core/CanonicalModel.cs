namespace Wtf.Core;

// The 2.0 source-neutral data model (docs/roadmap.md, 2.0 plan phase 2). Today the hardware profile,
// the Telegraf measurement `hwinfo` and every dashboard query use HWiNFO's sensor and reading names.
// 2.0 writes one schema of its own, mapped from LHM and from HWiNFO, so dashboards, alerts,
// benchmarks and the case display do not care which source runs. These types are that schema; the
// mappers (HwinfoMapper, LhmMapper) turn each source's readings into a CanonicalReading.

/// <summary>Which hardware source produced a reading. Recorded on every reading and on benchmark
/// results, so history can say where a value came from and a comparison across sources says so.</summary>
public enum SensorSource
{
    Lhm,
    Hwinfo,
}

/// <summary>The kind of component a reading belongs to. Source-neutral: every component LHM and
/// HWiNFO report maps onto one of these (CPU, each GPU by index, the board's Super I/O, memory,
/// each DIMM by slot, each drive by id, the system sensor, each network adapter, add-on devices).</summary>
public enum ComponentKind
{
    Cpu,
    Gpu,
    Board,
    Memory,
    Dimm,
    Drive,
    System,
    Network,
    Addon,
    Psu,
    Battery,
    Other,
}

/// <summary>The canonical unit of a reading. Where sources disagree about a unit for the same
/// quantity, the mapper converts the value into the canonical one (memory reported in GB by one
/// source and MB by another is normalised to <see cref="Bytes"/>), so values stay comparable.</summary>
public enum CanonicalUnit
{
    None,
    Celsius,
    Volt,
    Ampere,
    Watt,
    Rpm,
    Mhz,
    Percent,
    Bytes,
    BytesPerSecond,
    Milliseconds,
    Seconds,
    FramesPerSecond,
    Count,
    Text,
}

/// <summary>One reading as HWiNFO publishes it through shared memory: the shape the 1.x reader
/// (src/scripts/HWiNFO.psm1) returns and the hwinfo Telegraf plugin writes to the `hwinfo`
/// measurement. <see cref="Type"/> is the reading family (none, temp, volt, fan, current, power,
/// clock, usage, other) and is also the InfluxDB field name 1.x stores; <see cref="Unit"/> is the
/// display unit ("°C", "V", "RPM", "MHz", "W", "%", "A", "MB", ...).</summary>
public sealed record HwinfoReading(
    string SensorName,
    string ReadingName,
    string Type,
    string Unit,
    double? Value)
{
    /// <summary>HWiNFO's own id of the reading in its shared memory (stable for the same hardware);
    /// null where the reading did not come from there (a 1.x profile row). It tells apart readings a
    /// sensor lists twice under the same name.</summary>
    public uint? ReadingId { get; init; }
}

/// <summary>One sensor reading in the 2.0 source-neutral schema: a component, a sensor identity, a
/// reading (the quantity), a unit, plus tags for the GPU index and the drive (and the other
/// differentiators: core index, DIMM slot, adapter name). Both LHM and HWiNFO readings map onto
/// this, so downstream consumers do not care which source runs. The original source names are kept
/// for provenance and for the published 1.x-&gt;2.0 mapping.</summary>
public sealed record CanonicalReading(
    ComponentKind Component,
    string Sensor,
    string Reading,
    CanonicalUnit Unit,
    SensorSource Source,
    double? Value,
    string SourceSensorName,
    string SourceReadingName,
    IReadOnlyDictionary<string, string?> Tags)
{
    /// <summary>The GPU's index tag (HWiNFO "dGPU [#0]", LHM GPU-N); null when not a GPU reading.</summary>
    public int? GpuIndex => TagInt("gpuIndex");

    /// <summary>Normalised 0-based core index, or null when the reading is not per-core. HWiNFO
    /// counts cores 0-based and LHM 1-based; the mappers normalise both to 0-based.</summary>
    public int? CoreIndex => TagInt("coreIndex");

    /// <summary>The drive's id tag (mount point or model); null when not a drive reading.</summary>
    public string? DriveId => TagString("driveId");

    /// <summary>A stable identity for the measured quantity, shared by every source that reports it:
    /// the component, the sensor, the reading, the unit and the differentiating tags. Two readings
    /// from different sources that describe the same physical quantity produce the same key, which is
    /// what lets a transition-period dashboard read 1.x data and 2.0 data as one series. Readings
    /// that differ in component or unit are different quantities and never share a key. The parts are
    /// joined with "|", a tag part is <c>key=value</c>, and "\\", "|" and "=" are escaped in every name,
    /// tag key and tag value, so no name or tag can forge a part or tag boundary: distinct identities
    /// always give distinct keys. An empty tag value counts as absent, as it does in the stored line.</summary>
    public string MetricKey
    {
        get
        {
            var parts = new List<string> { Component.ToString(), Sensor, Reading, Unit.ToString() };
            foreach (var key in Tags.Keys.OrderBy(k => k, StringComparer.Ordinal))
            {
                var value = Tags[key];
                if (!string.IsNullOrEmpty(value))
                {
                    parts.Add(EscapeKeyPart(key) + "=" + EscapeKeyPart(value));
                }
            }

            return string.Join("|", parts.Take(4).Select(EscapeKeyPart).Concat(parts.Skip(4)));
        }
    }

    int? TagInt(string key) => Tags.TryGetValue(key, out var v) && int.TryParse(v, out var i) ? i : null;

    string? TagString(string key) => Tags.TryGetValue(key, out var v) ? v : null;

    /// <summary>Escapes the delimiters so a name, tag key or tag value containing them cannot forge a
    /// boundary: the backslash first, then the pipe and the equals sign.</summary>
    static string EscapeKeyPart(string part) =>
        part.Replace("\\", "\\\\", StringComparison.Ordinal).Replace("|", "\\|", StringComparison.Ordinal).Replace("=", "\\=", StringComparison.Ordinal);
}