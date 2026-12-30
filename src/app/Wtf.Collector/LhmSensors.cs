using LibreHardwareMonitor.Hardware;
using Wtf.Core;

/// <summary>Reading every sensor of the LHM library: shared by the dump and the collector's run.</summary>
static class LhmSensors
{
    /// <param name="everyInterface">Also Windows' virtual network interfaces (<see cref="NetworkAdapters"/>): the dump shows all LHM has.</param>
    public static void UpdateSensors(Computer computer, List<SensorReading> readings, HashSet<string> errors, bool everyInterface = false)
    {
        readings.Clear();
        var adapters = everyInterface ? null : NetworkAdapters.Read();      // at every poll: adapters come and go
        foreach (var hardware in EnumerateWithSubHardware(computer.Hardware))
        {
            if (adapters is not null && hardware.HardwareType == HardwareType.Network && !NetworkAdapters.IsWanted(hardware.Identifier.ToString(), adapters))
            {
                continue;
            }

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

/// <summary>LHM's hardware session, opened at the first poll and reopened after a failure
/// (<see cref="Reopener{T}"/>), so a driver or device that is not ready when the service starts is
/// reported in the health line and retried, not a crash loop.</summary>
sealed class LhmHardware : IDisposable
{
    readonly Reopener<Computer> session = new(Open, c => c.Close());

    static Computer Open()
    {
        var computer = new Computer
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
        try
        {
            computer.Open();
            return computer;
        }
        catch
        {
            computer.Close();
            throw;
        }
    }

    public (IReadOnlyList<SensorReading> Readings, IReadOnlyList<string> Errors) Read()
    {
        var (computer, error) = session.Get();
        if (computer is null)
        {
            return ([], ["LHM " + error]);
        }

        var readings = new List<SensorReading>();
        var errors = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            LhmSensors.UpdateSensors(computer, readings, errors);   // one hardware item failing is caught there
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            session.Fail();
            return ([], [$"LHM failed ({ex.GetType().Name}: {ex.Message}); it is reopened at the next poll."]);
        }

        if (readings.Count == 0 && errors.Count > 0)
        {
            // Every hardware item failed (a driver lost across sleep, for one): the session as a whole
            // is no longer usable, so it is reopened rather than failing the same way at every poll.
            session.Fail();
            errors.Add("LHM read nothing; it is reopened at the next poll.");
        }

        return (readings, errors.ToList());
    }

    public void Dispose() => session.Dispose();
}
