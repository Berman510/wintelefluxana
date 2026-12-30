# Hardware profiles: detection from HWiNFO readings (pure function, testable without hardware),
# the versioned profile schema, validation and migration of older profiles.
#
# Schema history
#   0  (no SchemaVersion field) - wintelefluxana before the 2026-12 release builds
#   1  adds SchemaVersion, GeneratorVersion, Os, Architecture, Gpus[], Gpu.NvidiaSmiIndex,
#      PresentMon.State (active | inactive | unavailable), WireView.Detected; times are UTC
#   2  is the 2.0 sensor profile, built and read by SensorProfile.psm1; refused here

$script:SchemaVersion = 1
$script:Fields = @('none', 'temp', 'volt', 'fan', 'current', 'power', 'clock', 'usage', 'other')

# Apps that present frames but are not games (PresentMon). Regex alternation of exe names without ".exe".
$script:DefaultPresentMonExclude = @('dwm', 'explorer', 'ApplicationFrameHost', 'ShellHost', 'SearchHost', 'StartMenuExperienceHost', 'LockApp', 'SystemSettings',
    'TextInputHost', 'smartscreen', 'backgroundTaskHost', 'StoreDesktopExtension', 'csrss', 'audiodg', 'WindowsTerminal', 'powershell', 'pwsh',
    'firefox', 'chrome', 'msedge', 'msedgewebview2', 'opera', 'brave', 'vivaldi', 'Discord', 'Slack', 'Teams', 'ms-teams', 'Spotify', 'Code', 'claude',
    '1Password', 'steamwebhelper', 'Steam', 'EpicWebHelper', 'EpicGamesLauncher', 'Battle\.net', 'EADesktop', 'EACefSubProcess', 'Link2EA',
    'Launcher', 'REDlauncher', 'SocialClubHelper', 'RockstarService', 'GalaxyClient', 'UbisoftConnect', 'upc', 'Overwolf', 'obs64',
    'lghub', 'lghub_software_manager', 'iCUE', 'SignalRgb', 'FanControl', 'HWiNFO64', 'MSIAfterburner', 'RTSS', 'RadeonSoftware',
    'NVIDIA App', 'NVIDIA Overlay', 'aquasuite', 'vlc', 'mpc-hc64', 'CrashReportClient', 'Vortex')

function Get-DefaultPresentMonExclude { $script:DefaultPresentMonExclude }

function ConvertTo-RegexLiteral([string]$s) {
    # Escapes a literal for use inside an InfluxQL /regex/ (Go RE2) AND a .NET regex.
    [regex]::Replace($s, '[\\.+*?()|\[\]{}^$/]', { param($m) '\' + $m.Value })
}
function New-SensorSelector([string[]]$names) {
    if (-not $names -or $names.Count -eq 0) { return $null }
    [ordered]@{ Names = @($names); Regex = '^(' + (($names | ForEach-Object { ConvertTo-RegexLiteral $_ }) -join '|') + ')$' }
}
function Select-SensorNames($readings, [string]$sensorRx) { @($readings | Where-Object { $_.SensorName -match $sensorRx } | Select-Object -ExpandProperty SensorName -Unique) }

function Get-PresentMonState {
    <# active: a non-excluded app presents frames; inactive: PresentMon works but only desktop apps present; unavailable: no PresentMon sensors. #>
    param([string[]]$SensorNames, [string[]]$Exclude = $script:DefaultPresentMonExclude)
    $pm = @($SensorNames | Where-Object { $_ -match '^PresentMon \[(.+)\.exe\]$' })
    if (-not $pm.Count) { return 'unavailable' }
    $rx = '^PresentMon \[(' + ($Exclude -join '|') + ')\.exe\]$'
    if (@($pm | Where-Object { $_ -notmatch $rx }).Count) { 'active' } else { 'inactive' }
}

function ConvertTo-HardwareProfile {
    <#
    .SYNOPSIS
    Builds a hardware profile from HWiNFO readings (objects with SensorName, ReadingName, Type, Unit).
    Pure: everything machine-specific comes in through parameters, so tests can use synthetic readings.
    .PARAMETER NvidiaSmiGpus
    Rows from nvidia-smi: objects with Index, Name, MemoryMB, PowerLimitW (empty if not NVIDIA / no nvidia-smi).
    #>
    param([Parameter(Mandatory)][object[]]$Readings, [string]$ComputerName = $env:COMPUTERNAME, [string]$SystemDrive = 'C:',
          [object[]]$NvidiaSmiGpus = @(), [bool]$NvidiaSmiAvailable = $false, $Os = $null, [string]$Architecture = 'AMD64',
          [string]$GeneratorVersion = 'dev', [string[]]$PresentMonExclude = $script:DefaultPresentMonExclude)
    $all = $Readings
    $sensorNames = @($all | Select-Object -ExpandProperty SensorName -Unique)

    # --- GPUs: every GPU sensor with a temperature; primary = discrete GPU with the most readings
    $gpuGroups = @($all | Where-Object { $_.SensorName -match '^(dGPU|GPU|iGPU) \[#\d+\]: ' } | Group-Object SensorName |
        Where-Object { $_.Group.ReadingName -contains 'GPU Temperature' } | Sort-Object Count -Descending)
    $gpus = @(foreach ($g in $gpuGroups) {
        $n = $g.Name
        [ordered]@{ Sensor = $n; Vendor = (Get-GpuVendor $n); Integrated = [bool]($n -match '^iGPU '); Readings = $g.Count
            HasPcieCounters = [bool]($g.Group | Where-Object ReadingName -eq 'Recovery Count') }
    })
    $primary = @($gpus | Where-Object { -not $_.Integrated }) | Select-Object -First 1
    if (-not $primary) { $primary = $gpus | Select-Object -First 1 }
    $gpuName = if ($primary) { $primary.Sensor } else { $null }
    $gpuVendor = if ($primary) { $primary.Vendor } else { 'Unknown' }
    $gpuReadings = @($all | Where-Object SensorName -eq $gpuName)

    # nvidia-smi index of the primary GPU: match by model name; ambiguous (identical cards) -> $null
    $smiIndex = $null; $vramMB = $null; $powerLimitW = $null
    if ($gpuVendor -eq 'NVIDIA' -and $NvidiaSmiGpus.Count) {
        $model = ($gpuName -replace '^d?GPU \[#\d+\]:\s*', '').Trim()
        $match = @($NvidiaSmiGpus | Where-Object { $_.Name -and ($model -like "*$($_.Name)*" -or $_.Name -like "*$model*") })
        if ($match.Count -eq 1) { $smiIndex = [int]$match[0].Index; $vramMB = $match[0].MemoryMB; $powerLimitW = $match[0].PowerLimitW }
        elseif ($NvidiaSmiGpus.Count -eq 1 -and @($gpus | Where-Object { $_.Vendor -eq 'NVIDIA' }).Count -eq 1) {
            $smiIndex = [int]$NvidiaSmiGpus[0].Index; $vramMB = $NvidiaSmiGpus[0].MemoryMB; $powerLimitW = $NvidiaSmiGpus[0].PowerLimitW
        }
    }
    if (-not $vramMB) {
        $alloc = ($gpuReadings | Where-Object ReadingName -eq 'GPU Memory Allocated' | Select-Object -First 1).Value
        $avail = ($gpuReadings | Where-Object ReadingName -eq 'GPU Memory Available' | Select-Object -First 1).Value
        if ($alloc -and $avail) { $vramMB = [int]($alloc + $avail) }
    }

    # --- CPU / board / memory / storage
    $cpuNames   = Select-SensorNames $all '^CPU \[#0\]:'
    $cpuMain    = $cpuNames | Where-Object { $_ -notmatch ':\s*(Enhanced|C-State Residency|DTS|Performance Limit Reasons)$' } | Select-Object -First 1
    $cpuVendor  = if ($cpuMain -match 'AMD|Ryzen|EPYC|Threadripper') { 'AMD' } elseif ($cpuMain -match 'Intel|Core|Xeon') { 'Intel' } else { 'Unknown' }
    $boardNames = Select-SensorNames $all '\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5}).*\)$'
    $systemName = Select-SensorNames $all '^System:' | Select-Object -First 1
    $timingName = Select-SensorNames $all '^Memory Timings$' | Select-Object -First 1
    $dimmNames  = Select-SensorNames $all '^DDR\d DIMM'
    $ddr4Temps  = Select-SensorNames $all '^DIMM Temperature Sensor$'
    $smartNames = Select-SensorNames $all '^S\.M\.A\.R\.T\.:'
    $driveNames = Select-SensorNames $all '^Drive:'
    $pmState    = Get-PresentMonState -SensorNames $sensorNames -Exclude $PresentMonExclude
    $memType    = if ($dimmNames | Where-Object { $_ -match '^DDR5' }) { 'DDR5' } elseif ($dimmNames | Where-Object { $_ -match '^DDR4' }) { 'DDR4' } elseif ($ddr4Temps) { 'DDR4' } else { 'Unknown' }

    [ordered]@{
        SchemaVersion    = $script:SchemaVersion
        GeneratedBy      = 'wintelefluxana/scripts/Get-HardwareProfile.ps1'
        GeneratorVersion = $GeneratorVersion
        GeneratedAt      = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        ComputerName     = $ComputerName
        SystemDrive      = $SystemDrive
        Os               = $Os
        Architecture     = $Architecture
        Gpu = [ordered]@{
            Sensor          = $gpuName
            ShortName       = if ($gpuName) { ($gpuName -replace '^[di]?GPU \[#\d+\]:\s*', '') -replace '^(NVIDIA|AMD|Intel)\s+', '' -replace '^GeForce\s+', '' } else { $null }
            Vendor          = $gpuVendor
            NvidiaSmi       = [bool]($NvidiaSmiAvailable -and $gpuVendor -eq 'NVIDIA')
            NvidiaSmiIndex  = $smiIndex
            VramMB          = $vramMB
            PowerLimitW     = $powerLimitW
            HasPcieCounters = [bool]($gpuReadings | Where-Object ReadingName -eq 'Recovery Count')
        }
        Gpus        = @($gpus)
        Cpu = [ordered]@{
            Vendor    = $cpuVendor
            ShortName = if ($cpuMain) { $cpuMain -replace '^CPU \[#0\]:\s*', '' -replace '^(AMD|Intel)\s+', '' } else { $null }
            Sensors   = New-SensorSelector $cpuNames
        }
        Memory      = [ordered]@{ Type = $memType }
        Board       = New-SensorSelector $boardNames
        System      = New-SensorSelector @($systemName | Where-Object { $_ })
        MemTimings  = New-SensorSelector @($timingName | Where-Object { $_ })
        Dimms       = New-SensorSelector $dimmNames
        Smart       = New-SensorSelector $smartNames
        Drives      = New-SensorSelector $driveNames
        PresentMon  = [ordered]@{ Enabled = ($pmState -ne 'unavailable'); State = $pmState; Exclude = @($PresentMonExclude) }
        WireView    = [ordered]@{ Detected = [bool]($sensorNames | Where-Object { $_ -match '(?i)wireview' }) }
        # Every reading HWiNFO currently exposes; New-Dashboard.ps1 uses this to drop panels/queries
        # for readings no profiled machine has.
        Readings = @($all | Sort-Object SensorName, ReadingName | ForEach-Object {
            [ordered]@{ Sensor = $_.SensorName; Reading = $_.ReadingName; Field = $_.Type; Unit = $_.Unit } })
    }
}

function Get-GpuVendor([string]$name) {
    if ($name -match 'NVIDIA|GeForce|RTX|GTX|Quadro') { 'NVIDIA' } elseif ($name -match 'AMD|Radeon') { 'AMD' } elseif ($name -match 'Intel|Arc|Iris|UHD') { 'Intel' } else { 'Unknown' }
}

function Test-HardwareProfile {
    <# Returns a list of problems (empty = valid). Works on schema 0 and 1 profiles. #>
    param([Parameter(Mandatory)][Alias('Profile')]$HardwareProfile)
    $errs = New-Object Collections.Generic.List[string]
    $sv = if ($null -ne $HardwareProfile.SchemaVersion) { $HardwareProfile.SchemaVersion } else { 0 }
    if ($sv -isnot [int] -and $sv -isnot [long] -and "$sv" -notmatch '^\d+$') { $errs.Add("SchemaVersion must be a whole number (got '$sv').") }
    # 2 is the 2.0 sensor profile (SensorProfile.psm1): another format, so nothing else here is worth reporting.
    elseif ([int]$sv -eq 2) { return 'SchemaVersion 2 is a 2.0 sensor profile, not a 1.x hardware profile; this command reads SchemaVersion 0 and 1.' }
    elseif ([int]$sv -gt $script:SchemaVersion) { $errs.Add("SchemaVersion $sv is newer than this wintelefluxana supports ($script:SchemaVersion); update wintelefluxana.") }
    if (-not $HardwareProfile.ComputerName -or "$($HardwareProfile.ComputerName)" -notmatch '\S') { $errs.Add('ComputerName is missing.') }
    if ($null -eq $HardwareProfile.Readings -or @($HardwareProfile.Readings).Count -eq 0) { $errs.Add('Readings is missing or empty (the list of HWiNFO readings; is HWiNFO running with shared memory enabled?).') }
    else {
        $i = 0
        foreach ($r in @($HardwareProfile.Readings)) {
            if (-not $r.Sensor -or $null -eq $r.Reading) { $errs.Add("Readings[$i] needs Sensor and Reading (Reading may be empty)."); if ($errs.Count -gt 20) { break } }
            elseif ($r.Field -and $r.Field -notin $script:Fields) { $errs.Add("Readings[$i] ($($r.Sensor) / $($r.Reading)) has unknown Field '$($r.Field)'.") }
            $i++
        }
    }
    foreach ($sel in 'Board', 'System', 'MemTimings', 'Dimms', 'Smart', 'Drives') {
        $s = $HardwareProfile.$sel
        if ($s -and $s.Regex) { try { [void][regex]::new($s.Regex) } catch { $errs.Add("$sel.Regex is not a valid regular expression.") } }
    }
    if ($HardwareProfile.PresentMon -and $HardwareProfile.PresentMon.Exclude) {
        try { [void][regex]::new('^(' + (@($HardwareProfile.PresentMon.Exclude) -join '|') + ')$') } catch { $errs.Add('PresentMon.Exclude contains an invalid regular expression.') }
    }
    $errs.ToArray()
}

function Update-HardwareProfileSchema {
    <# Migrates a profile object to the current schema in memory (older files keep working). #>
    param([Parameter(Mandatory)][Alias('Profile')]$HardwareProfile)
    $p = $HardwareProfile
    function Set-Prop($o, [string]$n, $v) { if ($o.PSObject.Properties[$n]) { $o.$n = $v } else { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v } }
    $sv = if ($null -ne $p.SchemaVersion) { [int]$p.SchemaVersion } else { 0 }
    if ($sv -lt 1) {
        Set-Prop $p 'SchemaVersion' 1
        if (-not $p.PSObject.Properties['GeneratorVersion']) { Set-Prop $p 'GeneratorVersion' 'pre-release' }
        if (-not $p.PresentMon) { Set-Prop $p 'PresentMon' ([pscustomobject]@{ Enabled = $false; Exclude = @() }) }
        if (-not $p.PresentMon.PSObject.Properties['State']) { Set-Prop $p.PresentMon 'State' $(if ($p.PresentMon.Enabled) { 'active' } else { 'unknown' }) }
        if (-not $p.PSObject.Properties['Gpus']) {
            Set-Prop $p 'Gpus' @(if ($p.Gpu -and $p.Gpu.Sensor) { [pscustomobject]@{ Sensor = $p.Gpu.Sensor; Vendor = $p.Gpu.Vendor; Integrated = $false; HasPcieCounters = [bool]$p.Gpu.HasPcieCounters } })
        }
        if (-not $p.PSObject.Properties['WireView']) {
            Set-Prop $p 'WireView' ([pscustomobject]@{ Detected = [bool](@($p.Readings) | Where-Object { $_.Sensor -match '(?i)wireview' } | Select-Object -First 1) })
        }
        if ($p.Gpu -and -not $p.Gpu.PSObject.Properties['NvidiaSmiIndex']) { Set-Prop $p.Gpu 'NvidiaSmiIndex' $null }
        if (-not $p.PSObject.Properties['SystemDrive'] -or -not $p.SystemDrive) { Set-Prop $p 'SystemDrive' 'C:' }
    }
    $p
}

function Read-HardwareProfile {
    <# Loads, validates and migrates a hardware-profile.json; throws a readable error when invalid. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Hardware profile not found: $Path" }
    try { $p = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { throw "Hardware profile $Path is not valid JSON: $($_.Exception.Message)" }
    $problems = @(Test-HardwareProfile -Profile $p)
    if ($problems.Count) { throw ("Hardware profile $Path is invalid:`n  - " + ($problems -join "`n  - ")) }
    Update-HardwareProfileSchema -Profile $p
}

function Protect-ProfileIdentity {
    <#
    Returns a copy of a profile that is safe to share: drive serial numbers (HWiNFO puts them in
    "Drive: <model> (<serial>) [C:]" sensor names) become "(SERIAL)", and the computer name is
    replaced. Sensor patterns used by the generators still match, so the copy works for them.
    #>
    param([Parameter(Mandatory)][Alias('Profile')]$HardwareProfile, [string]$ComputerName = 'MY-GAMING-PC')
    $json = $HardwareProfile | ConvertTo-Json -Depth 20
    $p = $json | ConvertFrom-Json
    $serials = @(@($p.Readings) | ForEach-Object { $_.Sensor } | Where-Object { $_ -match '^(S\.M\.A\.R\.T\.|Drive): .*\(([^()]{4,40})\)( \[[^\]]*\])?$' } |
        ForEach-Object { if ($_ -match '\(([^()]{4,40})\)( \[[^\]]*\])?$') { $Matches[1] } } | Select-Object -Unique)
    foreach ($s in $serials) { $json = $json.Replace($s, 'SERIAL') }
    $orig = "$($p.ComputerName)"
    if ($orig) { $json = $json.Replace($orig, $ComputerName) }
    $json | ConvertFrom-Json
}

Export-ModuleMember -Function Protect-ProfileIdentity, ConvertTo-HardwareProfile, Test-HardwareProfile, Update-HardwareProfileSchema, Read-HardwareProfile,
    Get-PresentMonState, Get-DefaultPresentMonExclude, Get-GpuVendor, ConvertTo-RegexLiteral, New-SensorSelector
