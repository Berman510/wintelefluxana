# Builds the dashboard files of an install from its hardware profile and settings: the main dashboard (this PC's own
# with a shared Grafana), the All PCs overview (shared Grafana only), the case display and the canvas overview. Used by install.ps1 and
# rescan-hardware.ps1, so a rescan builds exactly what an install would. A 1.x hardware profile gives the 1.x
# dashboards, a 2.0 one (SensorProfile.psm1) the 2.0 ones.

Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1')      # Get-ProfileSchemaVersion

function ConvertFrom-IntervalText([string]$Interval) {
    # Same as DashboardKit's ConvertTo-IntervalSecond (not imported here: the generators import it globally themselves).
    if ($Interval -match '^(\d+)ms$') { [double]$Matches[1] / 1000 } elseif ($Interval -match '^(\d+)s$') { [double]$Matches[1] }
    elseif ($Interval -match '^(\d+)m$') { 60 * [double]$Matches[1] } else { throw "Not an interval: '$Interval'" }
}
function New-WtfDashboardSet {
    <#
    Writes dashboard.json, overview.json (with -HostName) and case-display.json (unless -CaseDisplay None) to
    -OutputDir; removes an overview or case display that no longer applies. -DashboardOnly writes only
    dashboard.json. Returns the paths written (Dashboard, Overview, Case; $null for one not written).
    From a 2.0 hardware profile: -Uid must be the 2.0 dashboard's own; -CaseUid and -CaseHostName are the case
    display's (Get-CollectorDashboardPlan); -LinkHistory links the 1.x dashboards; -WireView and -HwinfoInterval do not apply.
    -ChoicesPath (sensor-choices.json) and -CatalogPath (the list of sensors and panels to choose from, written there and
    returned as Catalog) are for a 2.0 profile only (docs/sensor-choices.md): from a 1.x one, a catalog that is there is removed.
    -CanvasHostName: also canvas.json, the canvas overview of the PC with this host tag (2.0 only, returned as Canvas), with
    -CanvasSettingsPath when that file is there. One that cannot be made is a warning: the other dashboards do not depend on it.
    #>
    param([Parameter(Mandatory)][string[]]$ProfilePath, [Parameter(Mandatory)][string]$OutputDir, [string]$Title = 'Gaming PC Health & Performance',
        [string]$Uid = 'wintelefluxana-gaming', [string]$HostName, [switch]$WireView, [switch]$PresentMon, [switch]$FrameCapture,
        [string]$Datasource = 'PC Metrics', [string]$Interval = '10s', [string]$HwinfoInterval = '1s', [string]$CaseDisplay = 'Wide', [switch]$DashboardOnly,
        [string]$CaseUid, [string]$CaseHostName, [switch]$LinkHistory, [string]$ChoicesPath, [string]$CatalogPath,
        [string]$CanvasHostName, [string]$CanvasSettingsPath)
    $scripts = $PSScriptRoot
    # Telegraf's interval: telemetry coverage, and where graph lines break (off, asleep, paused, outages).
    $collect = ConvertFrom-IntervalText $Interval
    $out = [ordered]@{ Dashboard = (Join-Path $OutputDir 'dashboard.json'); Overview = $null; Case = $null; Canvas = $null; Catalog = $null }
    $pcArg = if ($HostName) { @{ HostName = $HostName } } else { @{} }
    $caseArg = @{}
    if ((Get-ProfileSchemaVersion -Path $ProfilePath[0]) -ge 2) {
        if ($ChoicesPath) { $pcArg.ChoicesPath = $caseArg.ChoicesPath = $ChoicesPath }
        if ($CatalogPath) { $pcArg.CatalogPath = $out.Catalog = $CatalogPath }
        if ($CaseUid) { $caseArg.Uid = $CaseUid }; if ($CaseHostName) { $caseArg.HostName = $CaseHostName }
        & (Join-Path $scripts 'New-SensorDashboard.ps1') -ProfilePath $ProfilePath -OutFile $out.Dashboard -Title $Title -Uid $Uid `
            -FrameCapture:$FrameCapture -LinkHistory:$LinkHistory -Datasource $Datasource -CollectionIntervalSeconds $collect @pcArg
    } else {
        if ($CatalogPath -and (Test-Path -LiteralPath $CatalogPath)) { Remove-Item -LiteralPath $CatalogPath -Force }
        & (Join-Path $scripts 'New-Dashboard.ps1') -ProfilePath $ProfilePath -OutFile $out.Dashboard -Title $Title -Uid $Uid `
        -WireView:$WireView -PresentMon:$PresentMon -FrameCapture:$FrameCapture -Datasource $Datasource -CollectionIntervalSeconds $collect -HwinfoInterval $HwinfoInterval @pcArg }
    if ($DashboardOnly) { return [pscustomobject]$out }
    $overview = Join-Path $OutputDir 'overview.json'
    if ($HostName) { & (Join-Path $scripts 'New-OverviewDashboard.ps1') -OutFile $overview -Datasource $Datasource -IntervalSeconds $collect, (ConvertFrom-IntervalText $HwinfoInterval); $out.Overview = $overview }
    elseif (Test-Path -LiteralPath $overview) { Remove-Item -LiteralPath $overview -Force }
    $case = Join-Path $OutputDir 'case-display.json'
    if ($CaseDisplay -and $CaseDisplay -ne 'None') {
        & (Join-Path $scripts 'New-CaseDisplayDashboard.ps1') -ProfilePath $ProfilePath -OutFile $case -Shape $CaseDisplay -PresentMon:$PresentMon -Datasource $Datasource @caseArg
        $out.Case = $case
    } elseif (Test-Path -LiteralPath $case) { Remove-Item -LiteralPath $case -Force }
    $canvas = Join-Path $OutputDir 'canvas.json'
    if (Test-Path -LiteralPath $canvas) { Remove-Item -LiteralPath $canvas -Force }
    if ($CanvasHostName -and (Get-ProfileSchemaVersion -Path $ProfilePath[0]) -ge 2) {
        $canvasArg = @{}
        if ($ChoicesPath) { $canvasArg.ChoicesPath = $ChoicesPath }
        if ($CanvasSettingsPath -and (Test-Path -LiteralPath $CanvasSettingsPath)) { $canvasArg.SettingsPath = $CanvasSettingsPath }
        try {
            & (Join-Path $scripts 'New-CanvasDashboard.ps1') -ProfilePath $ProfilePath[0] -OutFile $canvas -HostName $CanvasHostName -MainUid $Uid `
                -Datasource $Datasource -CollectionIntervalSeconds $collect @canvasArg
            $out.Canvas = $canvas
        } catch {
            if (Test-Path -LiteralPath $canvas) { Remove-Item -LiteralPath $canvas -Force }
            Write-Warning "The Canvas overview was not made: $($_.Exception.Message) The other dashboards are not affected."
        }
    }
    [pscustomobject]$out
}

function Compare-HardwareProfileDevice {
    <#
    The devices (HWiNFO sensors) a new hardware profile has that the old one did not, and the other way round.
    Game and app entries (PresentMon) come and go with what runs, so they are left out. Returns Added, Removed.
    Two 2.0 profiles are compared by part and name ("gpu[0]: <model>"), so another GPU in the same slot is a change.
    #>
    param($Old, [Parameter(Mandatory)]$New)
    $names = { param($p) @(if ($p) { @($p.Readings) | ForEach-Object { if ($_.sourceSensorName) { "$($_.sensor): $($_.sourceSensorName)" } else { "$($_.Sensor)" } } | Where-Object { $_ -and $_ -notmatch '^PresentMon' } | Select-Object -Unique }) }
    $o = & $names $Old; $n = & $names $New
    [pscustomobject]@{ Added = @($n | Where-Object { $o -notcontains $_ } | Sort-Object); Removed = @($o | Where-Object { $n -notcontains $_ } | Sort-Object) }
}

Export-ModuleMember -Function New-WtfDashboardSet, Compare-HardwareProfileDevice
