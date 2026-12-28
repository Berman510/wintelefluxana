# Tests for tools/Compare-SensorSources.ps1 and tools/SensorComparison.psm1: offline runs against small
# synthetic LHM dumps and HWiNFO snapshots (public model names only), no HWiNFO and no collector needed.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Tool = Join-Path $script:Repo 'tools\Compare-SensorSources.ps1'
    Import-Module (Join-Path $script:Repo 'tools\SensorComparison.psm1') -Force

    function New-Lhm([object[]]$Readings) {
        [pscustomobject]@{ generatedUtc = '2026-01-01T00:00:00Z'; lhmVersion = '0.9.4'; elevated = $true; hardwareCount = 1
                           sensorCount = @($Readings).Count; elapsedMs = 1; processCpuMs = 1; workingSetMb = 1; readings = @($Readings) }
    }
    function New-LhmReading($Hardware, $HardwareType, $SensorId, $SensorType, $Name, $Value) {
        [pscustomobject]@{ Hardware = $Hardware; HardwareType = $HardwareType; SensorId = $SensorId; SensorType = $SensorType; Name = $Name; Value = $Value }
    }
    function New-HwReading($SensorName, $ReadingName, $Type, $Unit, $Value) {
        [pscustomobject]@{ SensorName = $SensorName; ReadingName = $ReadingName; Type = $Type; Unit = $Unit; Value = $Value }
    }
    function New-Snapshot([object[]]$Readings) {
        [pscustomobject]@{ PollTime = 1767225600; Version = 8; Revision = 5400; Readings = @($Readings) }
    }
    # Runs the script offline and returns the report without the generation timestamp line.
    function Invoke-Compare([string]$Dir, $Lhm, $Snapshot, [string]$Name = 'run') {
        $lhmPath = Join-Path $Dir "$Name-lhm.json"; $hwPath = Join-Path $Dir "$Name-hw.json"; $out = Join-Path $Dir "$Name.md"
        $Lhm | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $lhmPath -Encoding utf8
        $Snapshot | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $hwPath -Encoding utf8
        & $script:Tool -LhmDump $lhmPath -HwinfoSnapshot $hwPath -ReportOut $out *> $null
        @(Get-Content -LiteralPath $out | Where-Object { $_ -notmatch '^Generated ' })
    }
    function Get-Section([string[]]$Report, [string]$Title) {
        $start = [array]::IndexOf($Report, "## $Title")
        if ($start -lt 0) { return @() }
        $end = $start + 1
        while ($end -lt $Report.Count -and $Report[$end] -notmatch '^## ') { $end++ }
        @($Report[$start..($end - 1)])
    }
}

Describe 'component classification' {
    It 'classifies a non-ASUS board as Board on both sides' {
        $hw = New-HwReading 'Gigabyte Z790 AORUS ELITE (ITE IT8689E)' 'System Temperature' 'temp' 'C' 33
        Get-HwinfoComponent $hw | Should -Be 'Board'
        $lhm = New-LhmReading 'ITE IT8689E' 'SuperIO' '/lpc/it8689e/0/temperature/0' 'Temperature' 'Temperature #1' 33
        Get-LhmComponent $lhm | Should -Be 'Board'
        Get-LhmComponent (New-LhmReading 'MSI MAG B650' 'Motherboard' '/mainboard' 'Temperature' 'x' 1) | Should -Be 'Board'
        Get-LhmComponent (New-LhmReading 'Embedded Controller' 'EmbeddedController' '/ec/0' 'Temperature' 'x' 1) | Should -Be 'Board'
    }
    It 'puts a non-ASUS HWiNFO system sensor under System Memory by its System: prefix' {
        Get-HwinfoComponent (New-HwReading 'System: MSI MAG B650 TOMAHAWK' 'Physical Memory Used' 'other' 'MB' 100) | Should -Be 'System Memory'
    }
    It 'classifies LHM readings by HardwareType, not by name' {
        Get-LhmComponent (New-LhmReading 'Some Model' 'Cpu' '/cpu/0' 'Load' 'CPU Total' 1) | Should -Be 'CPU'
        Get-LhmComponent (New-LhmReading 'Total Memory' 'Memory' '/ram' 'Data' 'Memory Used' 1) | Should -Be 'System Memory'
        Get-LhmComponent (New-LhmReading 'Virtual Memory' 'Memory' '/vram' 'Data' 'Memory Used' 1) | Should -Be 'System Memory'
        Get-LhmComponent (New-LhmReading 'Example DIMM' 'Memory' '/memory/dimm/0' 'Temperature' 'Temperature' 1) | Should -Be 'Memory'
        Get-LhmComponent (New-LhmReading 'Some Model' 'Storage' '/nvme/0' 'Temperature' 'Temperature' 1) | Should -Be 'Storage'
        Get-LhmComponent (New-LhmReading 'Some Model' 'Network' '/nic/0' 'Throughput' 'Download Speed' 1) | Should -Be 'Network'
        Get-LhmComponent (New-LhmReading 'Some Model' 'Cooler' '/cooler/0' 'Fan' 'Fan 1' 1) | Should -Be 'Cooler'
        Get-LhmComponent (New-LhmReading 'Some Model' 'Psu' '/psu/0' 'Power' 'Power' 1) | Should -Be 'Power Supply'
        Get-LhmComponent (New-LhmReading 'Some Model' 'Battery' '/battery/0' 'Level' 'Charge Level' 1) | Should -Be 'Battery'
    }
    It 'treats Intel Arc <Model> as <Kind>' -TestCases @(
        @{ Model = 'Intel(R) Arc(TM) B580 Graphics'; Kind = 'GPU (discrete)' }
        @{ Model = 'Intel(R) Arc(TM) A770 Graphics'; Kind = 'GPU (discrete)' }
        @{ Model = 'Intel(R) Arc(TM) Pro A60'; Kind = 'GPU (discrete)' }
        @{ Model = 'Intel(R) Arc(TM) Graphics'; Kind = 'GPU (integrated)' }
        @{ Model = 'Intel(R) UHD Graphics 770'; Kind = 'GPU (integrated)' }
    ) {
        param($Model, $Kind)
        Get-LhmComponent (New-LhmReading $Model 'GpuIntel' '/gpu-intel/0' 'Temperature' 'GPU Core' 40) | Should -Be $Kind
        Get-HwinfoComponent (New-HwReading "GPU [#0]: $Model" 'GPU Temperature' 'temp' 'C' 40) | Should -Be $Kind
    }
    It 'keeps NVIDIA discrete and AMD integrated graphics apart' {
        Get-LhmComponent (New-LhmReading 'NVIDIA GeForce RTX 4070' 'GpuNvidia' '/gpu-nvidia/0' 'Load' 'GPU Core' 1) | Should -Be 'GPU (discrete)'
        Get-LhmComponent (New-LhmReading 'AMD Radeon(TM) Graphics' 'GpuAmd' '/gpu-amd/0' 'Load' 'GPU Core' 1) | Should -Be 'GPU (integrated)'
        Get-LhmComponent (New-LhmReading 'AMD Radeon RX 7800 XT' 'GpuAmd' '/gpu-amd/1' 'Load' 'GPU Core' 1) | Should -Be 'GPU (discrete)'
    }
}

Describe 'unit conversion' {
    It 'calls MB and GB values that agree after conversion close' {
        $d = Join-Path $TestDrive 'units'; New-Item -ItemType Directory -Path $d | Out-Null
        $lhm = New-Lhm @(New-LhmReading 'Total Memory' 'Memory' '/ram' 'Data' 'Memory Used' 8.0)
        $hw = New-Snapshot @(New-HwReading 'System: Example Board' 'Memory Used' 'other' 'MB' 8192)
        $r = Invoke-Compare $d $lhm $hw
        ($r -join "`n") | Should -Match '\| Memory Used \(other, MB\) \|.*\| close \|'
        ($r -join "`n") | Should -Not -Match 'DIFFERS'
    }
    It 'converts <Unit> to the unit LHM uses' -TestCases @(
        @{ Unit = 'mV'; Value = 1200; SensorType = 'Voltage'; LhmValue = 1.2 }
        @{ Unit = 'mW'; Value = 45000; SensorType = 'Power'; LhmValue = 45.0 }
        @{ Unit = 'kW'; Value = 0.045; SensorType = 'Power'; LhmValue = 45.0 }
        @{ Unit = 'KB/s'; Value = 2048; SensorType = 'Throughput'; LhmValue = 2097152 }
        @{ Unit = 'MB/s'; Value = 2; SensorType = 'Throughput'; LhmValue = 2097152 }
        @{ Unit = 'GB/s'; Value = 0.5; SensorType = 'Throughput'; LhmValue = 536870912 }
        @{ Unit = 'GB'; Value = 4; SensorType = 'SmallData'; LhmValue = 4096 }
        @{ Unit = 'KB'; Value = 1024; SensorType = 'SmallData'; LhmValue = 1 }
    ) {
        param($Unit, $Value, $SensorType, $LhmValue)
        $family = if ($SensorType -in 'SmallData', 'Throughput') { 'Data-like' } else { $SensorType }
        $hu = Resolve-HwinfoUnit -Family $family -Unit $Unit
        $lu = Resolve-LhmUnit -SensorType $SensorType
        $hwType = if ($SensorType -eq 'Voltage') { 'volt' } elseif ($SensorType -eq 'Power') { 'power' } else { 'other' }
        Compare-SensorValues -HwValue $Value -HwUnit $hu -LhmValue $LhmValue -LhmUnit $lu -Family $family | Should -Be 'close' -Because $hwType
    }
    It 'reports a pair with irreconcilable units as units differ, not as a difference' {
        $d = Join-Path $TestDrive 'differ'; New-Item -ItemType Directory -Path $d | Out-Null
        $lhm = New-Lhm @(New-LhmReading 'Total Memory' 'Memory' '/ram' 'Data' 'Memory Used' 8.0)
        $hw = New-Snapshot @(New-HwReading 'System: Example Board' 'Memory Used' 'other' 'GT/s' 8)
        $r = Invoke-Compare $d $lhm $hw
        ($r -join "`n") | Should -Match '\| Memory Used \(other, GT/s\) \|.*\| units differ \|'
        ($r -join "`n") | Should -Not -Match '\| DIFFERS \|'
    }
    It 'still reports a real difference after conversion as DIFFERS' {
        $d = Join-Path $TestDrive 'real'; New-Item -ItemType Directory -Path $d | Out-Null
        $lhm = New-Lhm @(New-LhmReading 'Total Memory' 'Memory' '/ram' 'Data' 'Memory Used' 16.0)
        $hw = New-Snapshot @(New-HwReading 'System: Example Board' 'Memory Used' 'other' 'MB' 8192)
        ((Invoke-Compare $d $lhm $hw) -join "`n") | Should -Match '\| Memory Used \(other, MB\) \|.*\| DIFFERS \|'
    }
}

Describe 'tolerance' {
    It 'scales with the larger of the two values, not only the HWiNFO value' {
        $w = Resolve-LhmUnit -SensorType Power
        # 1000 W vs 1015 W: 1.5% of the larger value is inside the 2% floor either way round.
        Compare-SensorValues -HwValue 1015 -HwUnit $w -LhmValue 1000 -LhmUnit $w -Family Power | Should -Be 'close'
        Compare-SensorValues -HwValue 1000 -HwUnit $w -LhmValue 1015 -LhmUnit $w -Family Power | Should -Be 'close'
        Compare-SensorValues -HwValue 1000 -HwUnit $w -LhmValue 1100 -LhmUnit $w -Family Power | Should -Be 'DIFFERS'
        Compare-SensorValues -HwValue 1100 -HwUnit $w -LhmValue 1000 -LhmUnit $w -Family Power | Should -Be 'DIFFERS'
    }
    It 'is symmetric when one side is near zero' {
        $w = Resolve-LhmUnit -SensorType Power
        Compare-SensorValues -HwValue 0.01 -HwUnit $w -LhmValue 0.4 -LhmUnit $w -Family Power |
            Should -Be (Compare-SensorValues -HwValue 0.4 -HwUnit $w -LhmValue 0.01 -LhmUnit $w -Family Power)
    }
}

Describe 'matching' {
    BeforeAll {
        # Two CPU temperatures whose names overlap: the weaker "CPU Core" candidate must not take the
        # LHM "CPU Core #1" sensor that the HWiNFO "Core 1" reading matches best.
        $script:CpuLhm = @(
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/temperature/1' 'Temperature' 'Core #1' 50)
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/temperature/2' 'Temperature' 'Core #2' 60)
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/temperature/3' 'Temperature' 'Core #3' 70)
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/load/1' 'Load' 'CPU Total' 12)
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/power/0' 'Power' 'CPU Package' 80)
            (New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/clock/1' 'Clock' 'Core #1' 4000)
        )
        $script:CpuHw = @(
            (New-HwReading 'CPU [#0]: Example CPU' 'Core 1' 'temp' 'C' 50)
            (New-HwReading 'CPU [#0]: Example CPU' 'Core 2' 'temp' 'C' 60)
            (New-HwReading 'CPU [#0]: Example CPU' 'Core 3' 'temp' 'C' 70)
            (New-HwReading 'CPU [#0]: Example CPU' 'Total CPU Usage' 'usage' '%' 12)
            (New-HwReading 'CPU [#0]: Example CPU' 'CPU Package Power' 'power' 'W' 80)
            (New-HwReading 'CPU [#0]: Example CPU' 'Core 1 Clock' 'clock' 'MHz' 4000)
        )
        $script:StealLhm = @(
            (New-LhmReading 'Example Board' 'Motherboard' '/mb/fan/0' 'Fan' 'Example Board Fan 1' 1500)
            (New-LhmReading 'Example Board' 'Motherboard' '/mb/fan/1' 'Fan' 'Example Board Chassis Fan 1' 900)
        )
        $script:StealHw = @(
            (New-HwReading 'Example Board (Nuvoton NCT6799D)' 'Fan 1' 'fan' 'RPM' 900)
            (New-HwReading 'Example Board (Nuvoton NCT6799D)' 'Board Fan 1' 'fan' 'RPM' 1500)
        )
    }
    It 'gives the same report for every input order' {
        $d = Join-Path $TestDrive 'order'; New-Item -ItemType Directory -Path $d | Out-Null
        $base = Invoke-Compare $d (New-Lhm $script:CpuLhm) (New-Snapshot $script:CpuHw) 'base'
        $rev = Invoke-Compare $d (New-Lhm @($script:CpuLhm[($script:CpuLhm.Count - 1)..0])) (New-Snapshot @($script:CpuHw[($script:CpuHw.Count - 1)..0])) 'rev'
        $rot = Invoke-Compare $d (New-Lhm @($script:CpuLhm[2..($script:CpuLhm.Count - 1)] + $script:CpuLhm[0..1])) (New-Snapshot @($script:CpuHw[3..($script:CpuHw.Count - 1)] + $script:CpuHw[0..2])) 'rot'
        $rev | Should -Be $base
        $rot | Should -Be $base
        ($base -join "`n") | Should -Match '6 matched pairs \(6 close'
    }
    It 'does not let an earlier weaker pair steal a later reading''s best match' {
        # "Fan 1" comes first in HWiNFO order and scores 0.50 against "Example Board Fan 1" and 0.40
        # against "Example Board Chassis Fan 1". "Board Fan 1" comes second and scores 0.75 against the
        # first, 0.60 against the second. HWiNFO-order greedy gave "Example Board Fan 1" to "Fan 1" and
        # "Board Fan 1" the leftover; the global assignment pairs "Board Fan 1" with its best sensor.
        $d = Join-Path $TestDrive 'steal'; New-Item -ItemType Directory -Path $d | Out-Null
        $r = Invoke-Compare $d (New-Lhm $script:StealLhm) (New-Snapshot $script:StealHw)
        $text = $r -join "`
"
        $text | Should -Match '\| Board Fan 1 \(fan, RPM\) \| Example Board / Example Board Fan 1 \(Fan\) \| 1500 RPM \| 1500 RPM \| close \|'
        $text | Should -Match '\| Fan 1 \(fan, RPM\) \| Example Board / Example Board Chassis Fan 1 \(Fan\) \| 900 RPM \| 900 RPM \| close \|'
    }
    It 'gives the same report for the steal scenario in both input orders' {
        $d = Join-Path $TestDrive 'steal-order'; New-Item -ItemType Directory -Path $d | Out-Null
        $fwd = Invoke-Compare $d (New-Lhm $script:StealLhm) (New-Snapshot $script:StealHw) 'fwd'
        $back = Invoke-Compare $d (New-Lhm @($script:StealLhm[1], $script:StealLhm[0])) (New-Snapshot @($script:StealHw[1], $script:StealHw[0])) 'back'
        $back | Should -Be $fwd
    }
}

Describe 'component sections in the report' {
    It 'files a non-ASUS board and an Intel Arc B580 under their own components' {
        $d = Join-Path $TestDrive 'report'; New-Item -ItemType Directory -Path $d | Out-Null
        $lhm = New-Lhm @(
            (New-LhmReading 'ITE IT8689E' 'SuperIO' '/lpc/it8689e/0/fan/0' 'Fan' 'Fan #1' 1200)
            (New-LhmReading 'Intel(R) Arc(TM) B580 Graphics' 'GpuIntel' '/gpu-intel/0/temperature/0' 'Temperature' 'GPU Core' 41)
        )
        $hw = New-Snapshot @(
            (New-HwReading 'Gigabyte Z790 AORUS ELITE (ITE IT8689E)' 'Fan 1' 'fan' 'RPM' 1200)
            (New-HwReading 'GPU [#0]: Intel(R) Arc(TM) B580 Graphics' 'GPU Core Temperature' 'temp' 'C' 41)
        )
        $r = Invoke-Compare $d $lhm $hw
        (Get-Section $r 'Board') -join "`n" | Should -Match 'close'
        (Get-Section $r 'GPU (discrete)') -join "`n" | Should -Match 'Arc\(TM\) B580'
        $r | Should -Not -Contain '## GPU (integrated)'
        $r | Should -Not -Contain '## Other (unclassified)'
    }
}

Describe 'offline input' {
    It 'writes a snapshot that -HwinfoSnapshot can read back' {
        $d = Join-Path $TestDrive 'roundtrip'; New-Item -ItemType Directory -Path $d | Out-Null
        $snap = Join-Path $d 'snap.json'
        New-Snapshot @(New-HwReading 'CPU [#0]: Example CPU' 'Core 1' 'temp' 'C' 50) | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $snap -Encoding utf8
        $lhmPath = Join-Path $d 'lhm.json'
        New-Lhm @(New-LhmReading 'Example CPU' 'Cpu' '/cpu/0/temperature/1' 'Temperature' 'Core #1' 50) | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $lhmPath -Encoding utf8
        $out = Join-Path $d 'out.md'
        & $script:Tool -LhmDump $lhmPath -HwinfoSnapshot $snap -ReportOut $out *> $null
        $text = Get-Content -LiteralPath $out -Raw
        $text | Should -Match '\| Version \| LHM 0\.9\.4 \| 8\.5400 \|'
        $text | Should -Match 'Capture \| 2026-01-01T00:00:00(\.0+)?Z \| 2026-01-01 00:00:00Z'
    }
    It 'fails clearly when the snapshot file is missing' {
        $lhmPath = Join-Path $TestDrive 'lhm-missing.json'
        New-Lhm @() | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $lhmPath -Encoding utf8
        { & $script:Tool -LhmDump $lhmPath -HwinfoSnapshot (Join-Path $TestDrive 'nope.json') -ReportOut (Join-Path $TestDrive 'x.md') } |
            Should -Throw '*HWiNFO snapshot not found*'
    }
}
