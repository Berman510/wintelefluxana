# Makes a Linux PC's dashboards from a scan of collect.py, with the generator that WTFA has on Windows too (src/scripts).
# Run by dashboards.py. Writes to -OutputDir only.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Scripts, [Parameter(Mandatory)][string]$Scan, [Parameter(Mandatory)][string]$OutputDir,
    [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Datasource,
    [Parameter(Mandatory)][string]$Kinds)
$ErrorActionPreference = 'Stop'
foreach ($m in 'Dashboards', 'SensorProfile', 'DashboardKit') { Import-Module (Join-Path $Scripts "$m.psm1") }
$want = $Kinds -split ','
$file = Join-Path $OutputDir 'hardware-profile.json'
$hardware = New-SensorProfile -ScanPath $Scan -HostFacts (Get-SensorProfileHostFact -ComputerName $HostName) -GeneratorVersion $Version
Write-SensorProfile -SensorProfile $hardware -Path $file
$set = @{ ProfilePath = @($file); OutputDir = $OutputDir; HostName = $HostName; Title = 'PC Health & Performance'; Datasource = $Datasource
    Uid = (Get-PcDashboardUid $HostName -Sensor); PresentMon = [bool]$hardware.PresentMon.Enabled
    CaseDisplay = $(if ($want -contains 'Case') { 'Wide' } else { 'None' }); CaseUid = (Get-PcCaseDisplayUid $HostName); CaseHostName = $HostName
    NoFull = $want -notcontains 'Full'; NoOverview = $want -notcontains 'AllPCs' }
if ($want -contains 'Canvas') { $set.CanvasHostName = $HostName }
if ($want -contains 'Phone') { $set.PhoneHostName = $HostName }
$null = New-WtfDashboardSet @set
