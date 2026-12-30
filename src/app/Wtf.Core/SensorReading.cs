namespace Wtf.Core;

/// <summary>One sensor reading, mapped from whatever hardware source produced it.</summary>
public sealed record SensorReading(
    string Hardware,
    string HardwareType,
    string SensorId,
    string SensorType,
    string Name,
    double? Value);