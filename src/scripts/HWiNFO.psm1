# Reads the HWiNFO64 shared-memory sensor table (Global\HWiNFO_SENS_SM2).
# Shared memory has to be enabled in HWiNFO: Settings > "Shared Memory Support".
# The names returned are the ones the hwinfo-telegraf-plugin writes to InfluxDB:
# sensorName and readingName are the user-visible (renamed) labels.
#
# Layout (HWiNFO SDK, "SM2"): header { DWORD signature 'HWiS', DWORD version, DWORD revision,
# INT64 poll_time (unix seconds), DWORD sensor_offset, sensor_size, sensor_count,
# reading_offset, reading_size, reading_count }. The reader copies the whole block once
# (consistent snapshot) and checks every offset/count against the block size before use, so
# an unexpected or truncated layout fails with a clear error instead of reading garbage.

$ErrorActionPreference = 'Stop'

if (-not ('WTF.HwinfoShm2' -as [type])) {
    # Windows PowerShell needs System.Core named; in PowerShell 7 naming any assembly would replace the default references.
    $refs = @{}; if ($PSVersionTable.PSEdition -ne 'Core') { $refs.ReferencedAssemblies = 'System.Core' }
    Add-Type @refs -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO.MemoryMappedFiles;
using System.Text;

namespace WTF {
  public class HwinfoReading {
    public string SensorName; public string SensorNameOrig; public string ReadingName; public string ReadingNameOrig;
    public string Type; public string Unit; public double Value;
  }
  public class HwinfoSnapshot {
    public uint Version; public uint Revision; public long PollTime; public List<HwinfoReading> Readings = new List<HwinfoReading>();
  }
  public static class HwinfoShm2 {
    static readonly string[] Types = { "none", "temp", "volt", "fan", "current", "power", "clock", "usage", "other" };
    const int SensorMin = 264, ReadingMin = 316, MaxSensors = 4096, MaxReadings = 65536;
    static string Str(byte[] b, long off, int len) {
      int n = 0; while (n < len && b[off + n] != 0) n++;
      return Encoding.Default.GetString(b, (int)off, n);
    }
    public static HwinfoSnapshot Parse(byte[] b) {
      if (b.Length < 44) throw new InvalidOperationException("HWiNFO shared memory is truncated (" + b.Length + " bytes).");
      uint sig = BitConverter.ToUInt32(b, 0);
      if (sig == 0x44414544) throw new InvalidOperationException("HWiNFO shared memory is marked DEAD (HWiNFO closed, or the free version's 12-hour shared-memory limit was reached).");
      if (sig != 0x53695748) throw new InvalidOperationException("Unexpected HWiNFO shared memory signature 0x" + sig.ToString("X8") + ".");
      var s = new HwinfoSnapshot { Version = BitConverter.ToUInt32(b, 4), Revision = BitConverter.ToUInt32(b, 8), PollTime = BitConverter.ToInt64(b, 12) };
      uint sOff = BitConverter.ToUInt32(b, 20), sSize = BitConverter.ToUInt32(b, 24), sNum = BitConverter.ToUInt32(b, 28);
      uint rOff = BitConverter.ToUInt32(b, 32), rSize = BitConverter.ToUInt32(b, 36), rNum = BitConverter.ToUInt32(b, 40);
      if (sSize < SensorMin || rSize < ReadingMin) throw new InvalidOperationException("Unsupported HWiNFO shared memory layout (sensor size " + sSize + ", reading size " + rSize + ", version " + s.Version + "." + s.Revision + ").");
      if (sNum > MaxSensors || rNum > MaxReadings) throw new InvalidOperationException("Implausible HWiNFO sensor/reading counts (" + sNum + "/" + rNum + ").");
      if ((long)sOff + (long)sSize * sNum > b.Length || (long)rOff + (long)rSize * rNum > b.Length) throw new InvalidOperationException("HWiNFO shared memory offsets point past the end of the block (truncated or unexpected layout).");
      var sensors = new List<string[]>();
      for (uint i = 0; i < sNum; i++) { long o = sOff + (long)i * sSize; sensors.Add(new[] { Str(b, o + 136, 128), Str(b, o + 8, 128) }); }
      for (uint i = 0; i < rNum; i++) {
        long o = rOff + (long)i * rSize;
        int t = BitConverter.ToInt32(b, (int)o); uint si = BitConverter.ToUInt32(b, (int)o + 4);
        if (si >= sensors.Count) continue;
        s.Readings.Add(new HwinfoReading {
          SensorName = sensors[(int)si][0], SensorNameOrig = sensors[(int)si][1],
          ReadingName = Str(b, o + 140, 128), ReadingNameOrig = Str(b, o + 12, 128),
          Unit = Str(b, o + 268, 16), Value = BitConverter.ToDouble(b, (int)o + 284),
          Type = (t >= 0 && t < Types.Length) ? Types[t] : "none" });
      }
      return s;
    }
    public static HwinfoSnapshot Read() {
      using (var mmf = MemoryMappedFile.OpenExisting("Global\\HWiNFO_SENS_SM2", MemoryMappedFileRights.Read))
      using (var v = mmf.CreateViewStream(0, 0, MemoryMappedFileAccess.Read)) {
        var b = new byte[v.Length]; int got = 0;
        while (got < b.Length) { int n = v.Read(b, got, b.Length - got); if (n <= 0) break; got += n; }
        if (got < b.Length) Array.Resize(ref b, got);
        return Parse(b);
      }
    }
  }
}
'@
}

function Get-HwinfoSnapshot {
    <# Header (version, last update time) and every reading HWiNFO64 currently publishes. #>
    try { [WTF.HwinfoShm2]::Read() }
    catch [System.IO.FileNotFoundException] {
        throw "HWiNFO64 shared memory not found. Start HWiNFO64 (sensors window) and enable Settings > 'Shared Memory Support'."
    }
}

function Get-HwinfoReadings {
    <#
    .SYNOPSIS
    Returns every sensor reading HWiNFO64 currently publishes to shared memory.
    Each item has SensorName, ReadingName, Type (= the InfluxDB field name the plugin uses), Unit, Value.
    #>
    (Get-HwinfoSnapshot).Readings
}

Export-ModuleMember -Function Get-HwinfoSnapshot, Get-HwinfoReadings
