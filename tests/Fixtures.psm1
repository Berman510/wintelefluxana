# Synthetic telemetry for tests: line protocol shaped exactly like Telegraf's, generated from a
# hardware profile (every reading gets a plausible value). Clearly fake values, no real host names.
Set-StrictMode -Version 2
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Influx.psm1')

function Get-FixtureValue([string]$Field, [string]$Reading, [int]$Step) {
    $wave = [math]::Sin($Step / 6.0)
    switch ($Field) {
        'temp'    { return [math]::Round(55 + 10 * $wave, 1) }
        'power'   { return [math]::Round(250 + 80 * $wave, 1) }
        'clock'   { return [math]::Round(2400 + 200 * $wave) }
        'usage'   { return [math]::Round(60 + 30 * $wave, 1) }
        'volt'    { if ($Reading -match '12V') { return [math]::Round(12.05 + 0.05 * $wave, 3) } else { return [math]::Round(1.0 + 0.05 * $wave, 3) } }
        'fan'     { return [math]::Round(1200 + 200 * $wave) }
        'current' { return [math]::Round(6 + 2 * $wave, 2) }
        default {
            if ($Reading -match 'Framerate') { return [math]::Round(120 + 20 * $wave, 1) }
            if ($Reading -match 'Frame Time|Busy|Wait') { return [math]::Round(8 + 1 * $wave, 2) }
            if ($Reading -match 'Load$|Usage') { return [math]::Round(40 + 10 * $wave, 1) }
            if ($Reading -match 'Recovery Count') { return [double]$Step }
            if ($Reading -match 'Link Speed') { return 32.0 }
            return 0.0
        }
    }
}

function New-FixtureTelemetry {
    <#
    .SYNOPSIS
    Line protocol for -Minutes of data ending now, one point per -StepSeconds, for a host:
    every reading of the profile (hwinfo), plus nvidia_smi, win_system, cpu, internal_* and
    a few win_eventlog events (one GPU driver fault, one WHEA warning).
    #>
    param([Parameter(Mandatory)]$HardwareProfile, [string]$HostName = 'TEST-PC', [int]$Minutes = 10, [int]$StepSeconds = 10, [datetime]$End = (Get-Date))
    $lines = New-Object Collections.Generic.List[string]
    $steps = [int]($Minutes * 60 / $StepSeconds)
    $readings = @($HardwareProfile.Readings | Where-Object { $_.Field -and $_.Field -ne 'none' })
    for ($i = 0; $i -lt $steps; $i++) {
        $ts = $End.AddSeconds(-($steps - $i) * $StepSeconds)
        foreach ($r in $readings) {
            $v = Get-FixtureValue $r.Field $r.Reading $i
            $lines.Add((ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $HostName; sensorName = $r.Sensor; readingName = $r.Reading; unit = "$($r.Unit)" }) `
                -Fields @{ $r.Field = [double]$v } -Timestamp $ts))
        }
        $lines.Add((ConvertTo-LineProtocol -Measurement 'nvidia_smi' -Tags ([ordered]@{ host = $HostName; index = '0'; name = 'Test GPU' }) -Fields ([ordered]@{
            temperature_gpu = 60.0; power_draw = 300.0; power_limit = 575.0; temperature_slow_threshold = 90.0; memory_total = 32607.0
            pcie_link_gen_current = 5.0; pcie_link_width_current = 16.0 }) -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'win_system' -Tags @{ host = $HostName } -Fields @{ System_Up_Time = [double](3600 + $i * $StepSeconds) } -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'win_cpu' -Tags @{ host = $HostName; instance = '_Total' } -Fields @{ Percent_Processor_Time = 25.0 } -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'cpu' -Tags @{ host = $HostName; cpu = 'cpu-total' } -Fields @{ usage_user = 20.0; usage_system = 5.0 } -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'internal_agent' -Tags @{ host = $HostName } -Fields @{ metrics_gathered = [long](1000 * $i); metrics_written = [long](1000 * $i); metrics_dropped = [long]0; gather_errors = [long]0 } -Timestamp $ts))
        # Per-input health: the HWiNFO plugin keeps delivering, no input reports errors.
        $lines.Add((ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $HostName; input = 'execd'; alias = 'hwinfo' }) -Fields @{ metrics_gathered = [long](400 * $i); errors = [long]0 } -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $HostName; input = 'win_perf_counters' }) -Fields @{ metrics_gathered = [long](50 * $i); errors = [long]0 } -Timestamp $ts))
        $lines.Add((ConvertTo-LineProtocol -Measurement 'internal_write' -Tags @{ host = $HostName; output = 'influxdb' } -Fields @{ buffer_size = [long]100; buffer_limit = [long]140000; metrics_dropped = [long]0; write_errors = [long]0 } -Timestamp $ts))
    }
    $mid = $End.AddSeconds(-$Minutes * 30)
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'nvlddmkm'; EventID = '153'; Level = '2'; LevelText = 'Error'; Channel = 'System' }) `
        -Fields ([ordered]@{ Message = 'The description for Event ID 153 from source nvlddmkm (synthetic test event)'; Data_1 = '\Device\Video3' }) -Timestamp $mid))
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'Microsoft-Windows-WHEA-Logger'; EventID = '19'; Level = '3'; LevelText = 'Warning'; Channel = 'System' }) `
        -Fields ([ordered]@{ Message = 'A corrected hardware error has occurred (synthetic test event). Reported by component: Processor Core' }) -Timestamp $mid.AddSeconds(5)))
    # An ordinary application error whose message holds personal-looking data (synthetic: a fake
    # user, the host name, a documentation-range IP), to test that -Redact removes it everywhere.
    $lines.Add((ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $HostName; Source = 'SampleUpdater'; EventID = '1000'; Level = '2'; LevelText = 'Error'; Channel = 'Application' }) `
        -Fields ([ordered]@{ Message = "Update check from $HostName failed: C:\Users\fixtureuser\AppData\Local\SampleUpdater\log.txt, server 192.0.2.10 (synthetic test event)" }) -Timestamp $mid.AddSeconds(10)))
    $lines.ToArray()
}

function Get-FreeTcpPort {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
}

Export-ModuleMember -Function New-FixtureTelemetry, Get-FreeTcpPort
