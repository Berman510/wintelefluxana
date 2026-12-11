# Builds the dashboard files of an install from its hardware profile and settings: the main dashboard (this PC's own
# with a shared Grafana), the All PCs overview (shared Grafana only) and the case display. Used by install.ps1 and
# rescan-hardware.ps1, so a rescan builds exactly what an install would.

function New-WtfDashboardSet {
    <#
    Writes dashboard.json, overview.json (with -HostName) and case-display.json (unless -CaseDisplay None) to
    -OutputDir; removes an overview or case display that no longer applies. -DashboardOnly writes only
    dashboard.json. Returns the paths written (Dashboard, Overview, Case; $null for one not written).
    #>
    param([Parameter(Mandatory)][string[]]$ProfilePath, [Parameter(Mandatory)][string]$OutputDir, [string]$Title = 'Gaming PC Health & Performance',
        [string]$Uid = 'wintelefluxana-gaming', [string]$HostName, [switch]$WireView, [switch]$PresentMon, [switch]$FrameCapture,
        [string]$Datasource = 'PC Metrics', [string]$HwinfoInterval = '1s', [string]$CaseDisplay = 'Wide', [switch]$DashboardOnly)
    $scripts = $PSScriptRoot
    $out = [ordered]@{ Dashboard = (Join-Path $OutputDir 'dashboard.json'); Overview = $null; Case = $null }
    $pcArg = if ($HostName) { @{ HostName = $HostName } } else { @{} }
    & (Join-Path $scripts 'New-Dashboard.ps1') -ProfilePath $ProfilePath -OutFile $out.Dashboard -Title $Title -Uid $Uid `
        -WireView:$WireView -PresentMon:$PresentMon -FrameCapture:$FrameCapture -Datasource $Datasource -HwinfoInterval $HwinfoInterval @pcArg
    if ($DashboardOnly) { return [pscustomobject]$out }
    $overview = Join-Path $OutputDir 'overview.json'
    if ($HostName) { & (Join-Path $scripts 'New-OverviewDashboard.ps1') -OutFile $overview -Datasource $Datasource; $out.Overview = $overview }
    elseif (Test-Path -LiteralPath $overview) { Remove-Item -LiteralPath $overview -Force }
    $case = Join-Path $OutputDir 'case-display.json'
    if ($CaseDisplay -and $CaseDisplay -ne 'None') {
        & (Join-Path $scripts 'New-CaseDisplayDashboard.ps1') -ProfilePath $ProfilePath -OutFile $case -Shape $CaseDisplay -PresentMon:$PresentMon -Datasource $Datasource
        $out.Case = $case
    } elseif (Test-Path -LiteralPath $case) { Remove-Item -LiteralPath $case -Force }
    [pscustomobject]$out
}

function Compare-HardwareProfileDevice {
    <#
    The devices (HWiNFO sensors) a new hardware profile has that the old one did not, and the other way round.
    Game and app entries (PresentMon) come and go with what runs, so they are left out. Returns Added, Removed.
    #>
    param($Old, [Parameter(Mandatory)]$New)
    $names = { param($p) @(if ($p) { @($p.Readings) | ForEach-Object { "$($_.Sensor)" } | Where-Object { $_ -and $_ -notmatch '^PresentMon' } | Select-Object -Unique }) }
    $o = & $names $Old; $n = & $names $New
    [pscustomobject]@{ Added = @($n | Where-Object { $o -notcontains $_ } | Sort-Object); Removed = @($o | Where-Object { $n -notcontains $_ } | Sort-Object) }
}

Export-ModuleMember -Function New-WtfDashboardSet, Compare-HardwareProfileDevice
