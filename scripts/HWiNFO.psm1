# Reads the HWiNFO64 shared-memory sensor table (Global\HWiNFO_SENS_SM2).
# Shared memory has to be enabled in HWiNFO: Settings > "Shared Memory Support".
# The names returned are the ones the hwinfo-telegraf-plugin writes to InfluxDB:
# sensorName and readingName are the user-visible (renamed) labels.

$ErrorActionPreference = 'Stop'

if (-not ('WTF.HwinfoShm' -as [type])) {
    Add-Type -ReferencedAssemblies System.Core -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO.MemoryMappedFiles;
using System.Text;

namespace WTF {
  public class HwinfoReading {
    public string SensorName; public string SensorNameOrig; public string ReadingName; public string ReadingNameOrig;
    public string Type; public string Unit; public double Value;
  }
  public static class HwinfoShm {
    static readonly string[] Types = { "none", "temp", "volt", "fan", "current", "power", "clock", "usage", "other" };
    static string Str(MemoryMappedViewAccessor v, long off, int len) {
      byte[] b = new byte[len]; v.ReadArray(off, b, 0, len);
      int n = Array.IndexOf(b, (byte)0); if (n < 0) n = len;
      return Encoding.Default.GetString(b, 0, n);
    }
    public static List<HwinfoReading> Read() {
      var list = new List<HwinfoReading>();
      using (var mmf = MemoryMappedFile.OpenExisting("Global\\HWiNFO_SENS_SM2", MemoryMappedFileRights.Read))
      using (var v = mmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read)) {
        uint sig = v.ReadUInt32(0);
        if (sig == 0x44414544) throw new InvalidOperationException("HWiNFO shared memory is marked DEAD (HWiNFO closed or the free-version 12h limit was reached).");
        if (sig != 0x53695748) throw new InvalidOperationException("Unexpected HWiNFO shared memory signature 0x" + sig.ToString("X8"));
        uint sOff = v.ReadUInt32(20), sSize = v.ReadUInt32(24), sNum = v.ReadUInt32(28);
        uint rOff = v.ReadUInt32(32), rSize = v.ReadUInt32(36), rNum = v.ReadUInt32(40);
        var sensors = new List<string[]>();
        for (uint i = 0; i < sNum; i++) {
          long b = sOff + (long)i * sSize;
          sensors.Add(new[] { Str(v, b + 136, 128), Str(v, b + 8, 128) });
        }
        for (uint i = 0; i < rNum; i++) {
          long b = rOff + (long)i * rSize;
          int t = v.ReadInt32(b); uint si = v.ReadUInt32(b + 4);
          if (si >= sensors.Count) continue;
          list.Add(new HwinfoReading {
            SensorName = sensors[(int)si][0], SensorNameOrig = sensors[(int)si][1],
            ReadingName = Str(v, b + 140, 128), ReadingNameOrig = Str(v, b + 12, 128),
            Unit = Str(v, b + 268, 16), Value = v.ReadDouble(b + 284),
            Type = (t >= 0 && t < Types.Length) ? Types[t] : "none" });
        }
      }
      return list;
    }
  }
}
'@
}

function Get-HwinfoReadings {
    <#
    .SYNOPSIS
    Returns every sensor reading HWiNFO64 currently publishes to shared memory.
    Each item has SensorName, ReadingName, Type (= the InfluxDB field name the plugin uses), Unit, Value.
    #>
    try { [WTF.HwinfoShm]::Read() }
    catch [System.IO.FileNotFoundException] {
        throw "HWiNFO64 shared memory not found. Start HWiNFO64 (sensors window) and enable Settings > 'Shared Memory Support'."
    }
}

Export-ModuleMember -Function Get-HwinfoReadings
