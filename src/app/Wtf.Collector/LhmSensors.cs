using LibreHardwareMonitor.Hardware;
using Wtf.Core;

/// <summary>Reading every sensor of the LHM library: shared by the dump and the collector's run.</summary>
static class LhmSensors
{
    public static void UpdateSensors(Computer computer, List<SensorReading> readings, HashSet<string> errors)
    {
        readings.Clear();
        foreach (var hardware in EnumerateWithSubHardware(computer.Hardware))
        {
            try
            {
                hardware.Update();
                foreach (var sensor in hardware.Sensors)
                {
                    // LHM measures in single precision: widened as is, 55.875008f becomes 55.87500762939453.
                    // Its shortest round-trip text keeps what LHM measured and nothing more.
                    double? value = sensor.Value is float f && float.IsFinite(f)
                        ? double.Parse(f.ToString("R", System.Globalization.CultureInfo.InvariantCulture), System.Globalization.CultureInfo.InvariantCulture)
                        : null; // NaN/Infinity: the sensor has no valid reading right now

                    readings.Add(new SensorReading(
                        hardware.Name,
                        hardware.HardwareType.ToString(),
                        sensor.Identifier.ToString(),
                        sensor.SensorType.ToString(),
                        sensor.Name,
                        value));
                }
            }
            catch (Exception ex)
            {
                errors.Add($"{hardware.Name}: {ex.Message}");
            }
        }
    }

    public static IEnumerable<IHardware> EnumerateWithSubHardware(IList<IHardware> hardware)
    {
        foreach (var item in hardware)
        {
            yield return item;
            foreach (var sub in EnumerateWithSubHardware(item.SubHardware))
            {
                yield return sub;
            }
        }
    }
}

/// <summary>The LHM library on this PC, opened once for the collector's run. A PC whose hardware cannot
/// be opened (no sensor drivers, a driver that fails to load) is reported on every gather like any other
/// source error: the collector keeps running so Telegraf keeps its health signal and the service does
/// not restart-loop.</summary>
sealed class LhmHardware : IDisposable
{
    readonly Computer computer = new()
    {
        IsCpuEnabled = true,
        IsGpuEnabled = true,
        IsMemoryEnabled = true,
        IsMotherboardEnabled = true,
        IsControllerEnabled = true,
        IsStorageEnabled = true,
        IsNetworkEnabled = true,
        IsBatteryEnabled = true,
        IsPsuEnabled = true,
        IsPowerMonitorEnabled = true,
    };

    readonly string? openError;
    readonly bool opened;

    public LhmHardware()
    {
        try
        {
            computer.Open();
            opened = true;
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            openError = "LibreHardwareMonitor: " + ex.Message;
        }
    }

    public (IReadOnlyList<SensorReading> Readings, IReadOnlyList<string> Errors) Read()
    {
        if (openError is not null)
        {
            return ([], [openError]);
        }

        var readings = new List<SensorReading>();
        var errors = new HashSet<string>(StringComparer.Ordinal);
        LhmSensors.UpdateSensors(computer, readings, errors);
        return (readings, errors.ToList());
    }

    public void Dispose()
    {
        if (!opened)
        {
            return;
        }

        try
        {
            computer.Close();
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            // Closing a library that only half opened can fail; the process is ending anyway.
        }
    }
}
