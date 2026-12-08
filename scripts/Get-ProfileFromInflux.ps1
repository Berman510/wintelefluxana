<#
.SYNOPSIS
Builds a hardware profile for a PC from the HWiNFO data it already sends to
InfluxDB, so you can include other PCs in the shared dashboard without copying
files between machines.

.DESCRIPTION
The profile only carries what New-Dashboard.ps1 needs (which readings exist,
NVIDIA / PCIe counters / PresentMon availability). Telegraf configs must still
be generated on each PC with Get-HardwareProfile.ps1 / install.ps1.

.EXAMPLE
.\scripts\Get-ProfileFromInflux.ps1 -InfluxUrl http://influx:8086 -Username grafana -HostName GAMERIG -OutFile .\output\GAMERIG.json
.\scripts\New-Dashboard.ps1 -ProfilePath .\output\hardware-profile.json, .\output\GAMERIG.json -OutFile .\output\dashboard.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InfluxUrl,
    [Parameter(Mandatory)][string]$HostName,
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Database = 'pcmetrics',
    [string]$Username,
    [securestring]$Password,
    [int]$Minutes = 30
)
$ErrorActionPreference = 'Stop'
if ($Username -and -not $Password) { $Password = Read-Host "InfluxDB password for '$Username'" -AsSecureString }
$pw = if ($Password) { [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)) } else { '' }
$h = @{}
if ($Username) { $h.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$pw")) }
function Q([string]$q) {
    $uri = $InfluxUrl.TrimEnd('/') + "/query?db=$([uri]::EscapeDataString($Database))&q=$([uri]::EscapeDataString($q))"
    $r = (Invoke-WebRequest -UseBasicParsing -Uri $uri -Headers $h -TimeoutSec 60).Content | ConvertFrom-Json
    if ($r.results[0].error) { throw $r.results[0].error }
    $r.results[0]
}
$hq = $HostName -replace "'", "\'"
$res = Q "SELECT last(*) FROM ""hwinfo"" WHERE ""host"" = '$hq' AND time > now() - $($Minutes)m GROUP BY ""sensorName"", ""readingName"""
if (-not $res.series) { throw "No HWiNFO data for host '$HostName' in the last $Minutes minutes." }
$readings = foreach ($s in $res.series) {
    $v = $s.values[0]; $field = 'none'
    for ($i = 1; $i -lt $s.columns.Count; $i++) { if ($null -ne $v[$i]) { $field = $s.columns[$i] -replace '^last_', ''; break } }
    [ordered]@{ Sensor = $s.tags.sensorName; Reading = $s.tags.readingName; Field = $field; Unit = '' }
}
$sensors = @($readings | ForEach-Object { $_.Sensor } | Select-Object -Unique)
$gpuName = $sensors | Where-Object { $_ -match '^d?GPU \[#\d+\]: ' } | Select-Object -First 1
$cpuName = $sensors | Where-Object { $_ -match '^CPU \[#0\]: ' } | Select-Object -First 1
$nv = [bool](Q "SELECT count(""temperature_gpu"") FROM ""nvidia_smi"" WHERE ""host"" = '$hq' AND time > now() - $($Minutes)m").series

$profile = [ordered]@{
    GeneratedBy  = 'wintelefluxana/scripts/Get-ProfileFromInflux.ps1'
    GeneratedAt  = (Get-Date).ToString('s')
    ComputerName = $HostName
    SystemDrive  = 'C:'
    Gpu = [ordered]@{
        Sensor          = $gpuName
        Vendor          = if ($gpuName -match 'NVIDIA|GeForce|RTX') { 'NVIDIA' } elseif ($gpuName -match 'AMD|Radeon') { 'AMD' } else { 'Unknown' }
        NvidiaSmi       = $nv
        HasPcieCounters = [bool]($readings | Where-Object { $_.Sensor -eq $gpuName -and $_.Reading -eq 'Recovery Count' })
    }
    Cpu        = [ordered]@{ Vendor = if ($cpuName -match 'AMD|Ryzen') { 'AMD' } elseif ($cpuName -match 'Intel') { 'Intel' } else { 'Unknown' } }
    PresentMon = [ordered]@{ Enabled = [bool]($sensors | Where-Object { $_ -match '^PresentMon \[' }); Exclude = @() }
    Readings   = @($readings)
}
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutFile) | Out-Null
[IO.File]::WriteAllText($OutFile, ($profile | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
Write-Host "Profile for $HostName written to $OutFile ($(@($readings).Count) readings, $($sensors.Count) sensors)"
