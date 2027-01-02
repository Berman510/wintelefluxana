# Builds the dashboard files of an install from its hardware profile and settings: the main dashboard (this PC's own
# with a shared Grafana), the All PCs overview (shared Grafana only), the case display and the canvas overview. Used by install.ps1 and
# rescan-hardware.ps1, so a rescan builds exactly what an install would. A 1.x hardware profile gives the 1.x
# dashboards, a 2.0 one (SensorProfile.psm1) the 2.0 ones.

Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1')      # Get-ProfileSchemaVersion
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1')       # Get-PcCanvasUid, Get-PcPhoneUid

function ConvertFrom-IntervalText([string]$Interval) {
    # Same as DashboardKit's ConvertTo-IntervalSecond (not imported here: the generators import it globally themselves).
    if ($Interval -match '^(\d+)ms$') { [double]$Matches[1] / 1000 } elseif ($Interval -match '^(\d+)s$') { [double]$Matches[1] }
    elseif ($Interval -match '^(\d+)m$') { 60 * [double]$Matches[1] } else { throw "Not an interval: '$Interval'" }
}
# ------------------------------------------------------------------ which dashboards an install makes
# Canvas and Phone need the 2.0 collector, AllPCs a Grafana that several PCs share.
$script:DashboardKinds = 'Canvas', 'Full', 'Phone', 'AllPCs', 'Case'

function Get-DashboardChoice {
    <#
    Which dashboards an install makes. Given: install.ps1 -Dashboards (names, also as one text with commas; None for none);
    else what the install recorded (Settings, of its manifest); else, for one from before there was a choice, what it has; else,
    for a new install, the Canvas overview and the full dashboard. CaseDisplay is the case display's layout; CaseGiven: it was
    given now, and then it alone decides about the case display (None: without).
    Returns Names (the choice, which an install keeps), Made (those of them this install can have: Local, Collector2), Case (the
    layout, None without), First (what opens first: FirstDashboard when it is made, else the next best, '' for none), Problem.
    #>
    param([string[]]$Given, $Settings, [string]$CaseDisplay = 'Wide', [switch]$CaseGiven, [string]$FirstDashboard = 'Canvas', [switch]$Local, [switch]$Collector2)
    $recorded = if ($Settings -and $Settings.PSObject.Properties['dashboards']) { @($Settings.dashboards | Where-Object { $_ }) } else { @() }
    $wanted = @(@($Given) -split ',' | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $problem = $null
    if ($wanted.Count) {
        $unknown = @($wanted | Where-Object { $_ -notin $script:DashboardKinds + 'None' })
        if ($unknown.Count) { $problem = "-Dashboards does not know '$($unknown -join "', '")': choose from $($script:DashboardKinds -join ', '), or None." }
        elseif ($wanted -contains 'None' -and @($wanted | Where-Object { $_ -ne 'None' }).Count) { $problem = '-Dashboards None is for no dashboard at all: leave None out, or the others.' }
    } elseif ($recorded.Count) { $wanted = $recorded }
    elseif ($Settings) { $wanted = @('Canvas', 'Full') + @(if (-not $Local) { 'AllPCs' }) + @(if ("$($Settings.PSObject.Properties['caseDisplay'] | ForEach-Object { $_.Value })" -ne 'None') { 'Case' }) }
    else { $wanted = 'Canvas', 'Full' }
    if ($CaseGiven) { $wanted = @($wanted | Where-Object { $_ -ne 'Case' }) + @(if ($CaseDisplay -ne 'None') { 'Case' }) }
    $names = @($script:DashboardKinds | Where-Object { $wanted -contains $_ })
    $made = @($names | Where-Object { -not ($_ -eq 'AllPCs' -and $Local) -and ($Collector2 -or $_ -notin 'Canvas', 'Phone') })
    $first = @(@($FirstDashboard) + 'Canvas', 'Full', 'Phone', 'Case', 'AllPCs' | Where-Object { $made -contains $_ })[0]
    [pscustomobject]@{ Names = $names; Made = $made; First = "$first"; Problem = $problem
        Case = $(if ($made -notcontains 'Case') { 'None' } elseif ($CaseDisplay -in 'Wide', 'Tall', 'Small') { $CaseDisplay } else { 'Wide' }) }
}

function Get-DroppedDashboard {
    <#
    What an install had (-Was, Get-DashboardChoice) and no longer makes (-Now), with what an earlier run could not take out of
    Grafana (Settings.dashboardsToRemove): that is tried again until it worked, or the dashboard is chosen again.
    #>
    param($Was, [Parameter(Mandatory)]$Now, $Settings)
    $left = @(if ($Settings -and $Settings.PSObject.Properties['dashboardsToRemove']) { $Settings.dashboardsToRemove })
    @($script:DashboardKinds | Where-Object { ($left -contains $_ -or ($Was -and $Was.Names -contains $_)) -and $Now.Names -notcontains $_ })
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
    -PhoneHostName: also phone.json, the phone overview of that PC (2.0 only, returned as Phone), in the same way.
    -NoFull: no dashboard.json. Its generator runs all the same, since the list of what there is to choose from comes from it.
    The profile of a Linux PC (source "kernel") gives the same dashboards, and an All PCs overview that shows Linux PCs too.
    -NoOverview: no overview.json with -HostName, which also names the PC's own dashboard.
    #>
    param([Parameter(Mandatory)][string[]]$ProfilePath, [Parameter(Mandatory)][string]$OutputDir, [string]$Title = 'Gaming PC Health & Performance',
        [string]$Uid = 'wintelefluxana-gaming', [string]$HostName, [switch]$WireView, [switch]$PresentMon, [switch]$FrameCapture,
        [string]$Datasource = 'PC Metrics', [string]$Interval = '10s', [string]$HwinfoInterval = '1s', [string]$CaseDisplay = 'Wide', [switch]$DashboardOnly,
        [string]$CaseUid, [string]$CaseHostName, [switch]$LinkHistory, [string]$ChoicesPath, [string]$CatalogPath,
        [string]$CanvasHostName, [string]$CanvasSettingsPath, [string]$PhoneHostName, [switch]$NoFull, [switch]$NoOverview)
    $scripts = $PSScriptRoot
    # Telegraf's interval: telemetry coverage, and where graph lines break (off, asleep, paused, outages).
    $collect = ConvertFrom-IntervalText $Interval
    $out = [ordered]@{ Dashboard = (Join-Path $OutputDir 'dashboard.json'); Overview = $null; Case = $null; Canvas = $null; Phone = $null; Catalog = $null }
    $pcArg = if ($HostName) { @{ HostName = $HostName } } else { @{} }
    $caseArg = @{}; $overviewArg = @{}
    if ((Get-ProfileSchemaVersion -Path $ProfilePath[0]) -ge 2) {
        if (Test-KernelProfile (Read-SensorProfile -Path $ProfilePath[0])) { $overviewArg.IncludeLinux = $true }
        if ($ChoicesPath) { $pcArg.ChoicesPath = $caseArg.ChoicesPath = $ChoicesPath }
        if ($CatalogPath) { $pcArg.CatalogPath = $out.Catalog = $CatalogPath }
        if ($CaseUid) { $caseArg.Uid = $CaseUid }; if ($CaseHostName) { $caseArg.HostName = $CaseHostName }
        & (Join-Path $scripts 'New-SensorDashboard.ps1') -ProfilePath $ProfilePath -OutFile $out.Dashboard -Title $Title -Uid $Uid `
            -FrameCapture:$FrameCapture -LinkHistory:$LinkHistory -Datasource $Datasource -CollectionIntervalSeconds $collect @pcArg
    } else {
        if ($CatalogPath -and (Test-Path -LiteralPath $CatalogPath)) { Remove-Item -LiteralPath $CatalogPath -Force }
        & (Join-Path $scripts 'New-Dashboard.ps1') -ProfilePath $ProfilePath -OutFile $out.Dashboard -Title $Title -Uid $Uid `
        -WireView:$WireView -PresentMon:$PresentMon -FrameCapture:$FrameCapture -Datasource $Datasource -CollectionIntervalSeconds $collect -HwinfoInterval $HwinfoInterval @pcArg }
    if ($NoFull) { Remove-Item -LiteralPath $out.Dashboard -Force; $out.Dashboard = $null }
    if ($DashboardOnly) { return [pscustomobject]$out }
    $overview = Join-Path $OutputDir 'overview.json'
    if ($HostName -and -not $NoOverview) { & (Join-Path $scripts 'New-OverviewDashboard.ps1') -OutFile $overview -Datasource $Datasource -IntervalSeconds $collect, (ConvertFrom-IntervalText $HwinfoInterval) @overviewArg; $out.Overview = $overview }
    elseif (Test-Path -LiteralPath $overview) { Remove-Item -LiteralPath $overview -Force }
    $case = Join-Path $OutputDir 'case-display.json'
    if ($CaseDisplay -and $CaseDisplay -ne 'None') {
        & (Join-Path $scripts 'New-CaseDisplayDashboard.ps1') -ProfilePath $ProfilePath -OutFile $case -Shape $CaseDisplay -PresentMon:$PresentMon -Datasource $Datasource @caseArg
        $out.Case = $case
    } elseif (Test-Path -LiteralPath $case) { Remove-Item -LiteralPath $case -Force }
    # The phone overview first: the canvas overview links to it only when it was made.
    foreach ($kind in 'Phone', 'Canvas') {
        $file = Join-Path $OutputDir "$($kind.ToLowerInvariant()).json"
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        $pc = if ($kind -eq 'Phone') { $PhoneHostName } else { $CanvasHostName }
        if (-not $pc -or (Get-ProfileSchemaVersion -Path $ProfilePath[0]) -lt 2) { continue }
        $canvasArg = @{ Phone = $kind -eq 'Phone'; NoFullDashboard = $NoFull }
        if ($kind -eq 'Phone') { if ($CanvasHostName) { $canvasArg.OtherUid = Get-PcCanvasUid $CanvasHostName } } elseif ($out.Phone) { $canvasArg.OtherUid = Get-PcPhoneUid $PhoneHostName }
        if ($ChoicesPath) { $canvasArg.ChoicesPath = $ChoicesPath }
        if ($CanvasSettingsPath -and (Test-Path -LiteralPath $CanvasSettingsPath)) { $canvasArg.SettingsPath = $CanvasSettingsPath }
        try {
            & (Join-Path $scripts 'New-CanvasDashboard.ps1') -ProfilePath $ProfilePath[0] -OutFile $file -HostName $pc -MainUid $Uid `
                -Datasource $Datasource -CollectionIntervalSeconds $collect @canvasArg
            $out.$kind = $file
        } catch {
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
            Write-Warning "The $kind overview was not made: $($_.Exception.Message) The other dashboards are not affected."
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

Export-ModuleMember -Function Get-DashboardChoice, Get-DroppedDashboard, New-WtfDashboardSet, Compare-HardwareProfileDevice
