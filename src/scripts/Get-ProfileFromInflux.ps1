<#
.SYNOPSIS
Builds hardware profiles (schema v1) for PCs from the HWiNFO data they already send to InfluxDB,
so New-Dashboard.ps1 can include every PC without copying files between machines.

.DESCRIPTION
Uses the same profile builder as Get-HardwareProfile.ps1 (scripts\HardwareProfile.psm1), fed with
the latest value of every HWiNFO reading the host reported in the last -Minutes, plus its
nvidia-smi rows (GPU index, name, VRAM, power limit) when present.

What it cannot know from InfluxDB: the Windows version, and whether a reading exists that the
PC has not reported in the window. Telegraf configs must still be generated on each PC itself
(install.ps1 / Get-HardwareProfile.ps1), from live HWiNFO data.

This is for 1.x data only (measurement hwinfo). A 2.0 PC (wtf_sensor) makes its own 2.0 profile
(hardware-profile.json, written by its install and by rescan-hardware.ps1); it is named and skipped.

Credentials: InfluxQL read access is enough (-Username/-Password for 1.x, -Token for 2.x/3.x).
TLS certificate validation is never disabled.

.EXAMPLE
.\scripts\Get-ProfileFromInflux.ps1 -InfluxUrl http://influx:8086 -Username grafana -HostName PC2 -OutFile .\output\PC2.json
.\scripts\Get-ProfileFromInflux.ps1 -InfluxUrl http://influx:8086 -Username grafana -AllHosts -OutDir .\output\profiles
.\scripts\New-Dashboard.ps1 -ProfilePath (Get-ChildItem .\output\profiles\*.json).FullName -OutFile .\output\dashboard.json
#>
# Both are used, inside the functions below (Invoke-Q and the profile loop), which the analyzer does not follow.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Database', Justification = 'Used in Invoke-Q')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Redact', Justification = 'Used in a nested function')]
[CmdletBinding(DefaultParameterSetName = 'One')]
param(
    [Parameter(Mandatory)][string]$InfluxUrl,
    [Parameter(Mandatory, ParameterSetName = 'One')][string]$HostName,
    [Parameter(Mandatory, ParameterSetName = 'One')][string]$OutFile,
    [Parameter(Mandatory, ParameterSetName = 'All')][switch]$AllHosts,
    [Parameter(Mandatory, ParameterSetName = 'All')][string]$OutDir,
    [string]$Database = 'pcmetrics',
    [string]$Username,                 # InfluxDB 1.x
    [securestring]$Password,           # InfluxDB 1.x
    [securestring]$Token,              # InfluxDB 2.x / 3.x (a read token is enough)
    [ValidateRange(1, 43200)][int]$Minutes = 30,
    [switch]$Redact                    # replace drive serials and host names (for sharing the files)
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
$InfluxUrl = Protect-Url $InfluxUrl
if (Test-InsecureTransport $InfluxUrl) { Write-Warning "$InfluxUrl is plain http: credentials cross the network unencrypted." }
if ($Username -and -not $Password) {
    if ([Console]::IsInputRedirected) { throw "-Password is required for user '$Username' when there is no interactive console." }
    $Password = Read-Host "InfluxDB password for '$Username'" -AsSecureString
}
$fromItsOwnInstall = 'sends 2.0 sensor data (wtf_sensor): its 2.0 profile is the hardware-profile.json its own install writes (rescan-hardware.ps1 renews it). This script builds 1.x profiles from HWiNFO data only.'
$h = if ($Token) { New-InfluxHeaders -Major 2 -Token (ConvertFrom-SecureStringPlain $Token) }
     else { New-InfluxHeaders -Major 1 -Username $Username -Password (ConvertFrom-SecureStringPlain $Password) }
function Invoke-Q([string]$q) { Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Query $q -Headers $h }
function ConvertTo-InfluxString([string]$s) { $s.Replace('\', '\\').Replace("'", "\'") }

function Get-HostProfile([string]$name) {
    $hq = ConvertTo-InfluxString $name
    $win = "time > now() - $($Minutes)m"
    $res = Invoke-Q "SELECT last(*) FROM ""hwinfo"" WHERE ""host"" = '$hq' AND $win GROUP BY ""sensorName"", ""readingName"", ""unit"""
    if (-not $res.PSObject.Properties['series'] -or -not $res.series) {
        $new = Invoke-Q "SELECT last(""value"") FROM ""wtf_sensor"" WHERE ""host"" = '$hq' AND $win"
        if ($new.PSObject.Properties['series'] -and $new.series) { throw "Host '$name' $fromItsOwnInstall" }
        throw "No HWiNFO data for host '$name' in the last $Minutes minutes (is that PC on, with HWiNFO running?)."
    }
    $readings = foreach ($s in $res.series) {
        if (-not $s.tags.sensorName) { continue }     # rows from other/older collectors without HWiNFO tags
        $v = $s.values[0]; $field = 'none'
        for ($i = 1; $i -lt $s.columns.Count; $i++) { if ($null -ne $v[$i]) { $field = $s.columns[$i] -replace '^last_', ''; break } }
        [pscustomobject]@{ SensorName = $s.tags.sensorName; ReadingName = "$($s.tags.readingName)"; Type = $field; Unit = "$($s.tags.unit)" }
    }
    $smi = Invoke-Q "SELECT last(""memory_total"") AS ""mem"", last(""power_limit"") AS ""pl"" FROM ""nvidia_smi"" WHERE ""host"" = '$hq' AND $win GROUP BY ""index"", ""name"""
    $gpus = @(foreach ($s in @($smi.series)) {
        if (-not $s) { continue }
        [pscustomobject]@{ Index = [int]$s.tags.index; Name = $s.tags.name; MemoryMB = $s.values[0][1]; PowerLimitW = $s.values[0][2] }
    })
    $p = ConvertTo-HardwareProfile -Readings @($readings) -ComputerName $name -SystemDrive 'C:' -NvidiaSmiGpus $gpus `
        -NvidiaSmiAvailable ($gpus.Count -gt 0) -GeneratorVersion ("$(Get-WtfVersion) (from InfluxDB)")
    if ($Redact) { $p = Protect-ProfileIdentity -HardwareProfile $p -ComputerName ('PC-' + ([Math]::Abs($name.GetHashCode()) % 10000)) }
    $p
}

function Save-Profile($p, [string]$path) {
    $problems = @(Test-HardwareProfile -HardwareProfile $p)
    if ($problems.Count) { Write-Warning ("Profile for $($p.ComputerName) has problems:`n  - " + ($problems -join "`n  - ")) }
    $dir = Split-Path -Parent ([IO.Path]::GetFullPath($path))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Utf8File -Path $path -Content ($p | ConvertTo-Json -Depth 10)
    Write-Host ("Profile for {0} written to {1} ({2} readings, GPU: {3}, PresentMon: {4})" -f $p.ComputerName, $path, @($p.Readings).Count, $p.Gpu.Sensor, $p.PresentMon.State)
}

if ($AllHosts) {
    $tv = Invoke-Q "SHOW TAG VALUES FROM ""hwinfo"" WITH KEY = ""host"" WHERE time > now() - $($Minutes)m"
    $hosts = @(if ($tv.PSObject.Properties['series']) { $tv.series | ForEach-Object { $_.values } | ForEach-Object { $_[1] } | Where-Object { $_ } | Select-Object -Unique })
    $tv2 = Invoke-Q "SHOW TAG VALUES FROM ""wtf_sensor"" WITH KEY = ""host"" WHERE time > now() - $($Minutes)m"
    foreach ($n in @(if ($tv2.PSObject.Properties['series']) { $tv2.series | ForEach-Object { $_.values } | ForEach-Object { $_[1] } | Where-Object { $_ -and $hosts -notcontains $_ } | Select-Object -Unique })) {
        Write-Warning "Skipped ${n}: it $fromItsOwnInstall"
    }
    if (-not $hosts.Count) { throw "No host sent HWiNFO data in the last $Minutes minutes." }
    $failures = 0
    foreach ($n in $hosts) {
        try {
            $p = Get-HostProfile $n
            $file = ($p.ComputerName -replace '[^A-Za-z0-9_.-]', '_') + '.json'
            Save-Profile $p (Join-Path $OutDir $file)
        } catch { $failures++; Write-Warning "Skipped ${n}: $($_.Exception.Message)" }
    }
    if ($failures -eq $hosts.Count) { throw 'No profile could be built.' }
} else {
    Save-Profile (Get-HostProfile $HostName) $OutFile
}
