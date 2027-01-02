# 2.0 collector mode (install.ps1 -SensorSource, rescan-hardware.ps1): the one-shot sensor scan with the collector
# and the hardware profile made from it, which kind of hardware profile a run may use, the dashboards a 2.0 PC
# gets next to its 1.x one, and what is said about it. Nothing here installs or changes an install: the callers do.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'SensorChoices.psm1')      # Get-SensorChoiceId

$script:ScanSeconds = 10        # the source is polled about once a second; a reading that needs two polls gets them
$script:ScanTimeoutSec = 120    # opening the sensors can take a while (many drives, a slow driver)
$script:SourceNames = @{ lhm = 'LibreHardwareMonitor'; hwinfo = 'HWiNFO' }

function Get-RecordValue($Object, [string]$Name) {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.PSObject.Properties[$Name].Value } else { $null }
}

# ------------------------------------------------------------------ which hardware profile a run may use
function Get-DefaultSensorSource {
    <#
    The sensor source of an install or upgrade that names none: HWiNFO through the 2.0 collector ('hwinfo'), or '' for the
    1.x plugin. A 1.x install changes to the collector with its first upgrade; its manifest has no sensorSource. An empty one
    was recorded by 2.0 for a PC that stays on the plugin, and is kept. A 1.x hardware profile given by hand asks for the
    plugin too, and without a collector package there is nothing else to install.
    #>
    param($Manifest, [string]$ProfilePath, [switch]$HasPackage)
    if (-not $HasPackage) { return '' }
    $s = if ($Manifest -and $Manifest.PSObject.Properties['settings']) { $Manifest.settings } else { $null }
    if ($s -and $s.PSObject.Properties['sensorSource']) { return "$($s.sensorSource)" }
    if ($ProfilePath) { try { if ((Get-ProfileSchemaVersion -Path $ProfilePath) -lt 2) { return '' } } catch { return '' } }      # one that cannot be read is reported where it is used
    'hwinfo'
}

function Get-ProfileModeProblem {
    <#
    Why -Path is not a hardware profile for this kind of install ($null when it is). With a -SensorSource it must be a
    valid 2.0 profile (SchemaVersion 2) of that source; without one (1.x) it must not be a 2.0 one. A file that cannot
    be read is a problem only with a -SensorSource: a 1.x install reports it itself, where it always has.
    -AnySource: a 2.0 profile of either source (another PC's, -ExtraProfiles).
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$SensorSource, [switch]$AnySource)
    try { $schema = Get-ProfileSchemaVersion -Path $Path } catch { if ($SensorSource) { return "$($_.Exception.Message)" } else { return $null } }
    if (-not $SensorSource) {
        if ($schema -lt 2) { return $null }
        return "The hardware profile $Path is a 2.0 one, for the 2.0 collector. Add -SensorSource (lhm or hwinfo, the source it was made with), or leave the profile out: this PC's hardware is then read from HWiNFO."
    }
    if ($schema -lt 2) { return "The hardware profile $Path is a 1.x one (made from HWiNFO). -SensorSource $SensorSource needs a 2.0 one: leave the profile out, and the collector scans this PC's sensors." }
    try { $p = Read-SensorProfile -Path $Path } catch { return "$($_.Exception.Message)" }
    if (-not $AnySource -and $p.Source -cne $SensorSource) { return "The hardware profile $Path lists the sensors of '$($p.Source)', not of '$SensorSource'. Leave it out to scan again, or use -SensorSource $($p.Source)." }
    $null
}

# ------------------------------------------------------------------ running a program with a time limit
function Stop-ProcessTree {
    <# Ends a process this module started, with everything it started. Returns $true once it has ended. #>
    param([Parameter(Mandatory)][Diagnostics.Process]$Process)
    if (-not $Process.HasExited) {
        try { $null = Invoke-Native -Exe (Join-Path ([Environment]::GetFolderPath('System')) 'taskkill.exe') -Arguments @('/PID', "$($Process.Id)", '/T', '/F') -What 'taskkill' -Quiet }
        catch { Write-Verbose "taskkill: $($_.Exception.Message)" }        # it may have ended meanwhile
        if (-not $Process.WaitForExit(5000)) { try { $Process.Kill() } catch { Write-Verbose "Kill: $($_.Exception.Message)" } }
    }
    $Process.WaitForExit(5000)
}

function Invoke-BoundedProcess {
    <#
    Runs a program and waits at most -TimeoutSec for it; then it and everything it started are ended. Returns
    ExitCode ($null when it was ended), TimedOut, Stopped (nothing of it runs any more), Output and Errors (lines).
    It gets no .NET settings from the caller's environment (DOTNET_*, CORECLR_*...): those can load other code
    into it, and any program of the user can set them for an elevated run.
    #>
    param([Parameter(Mandatory)][string]$Exe, [string[]]$Arguments = @(), [Parameter(Mandatory)][ValidateRange(1, 3600)][int]$TimeoutSec)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-WindowsArgument "$_" }) -join ' '
    $psi.WorkingDirectory = [Environment]::GetFolderPath('System')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    foreach ($name in @($psi.EnvironmentVariables.Keys)) { if ($name -match '^(DOTNET|COMPLUS|CORECLR|COR)_') { $psi.EnvironmentVariables.Remove($name) } }
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()      # both at once: no pipe deadlock
        $p.StandardInput.Close()
        $ended = $p.WaitForExit($TimeoutSec * 1000)
        $stopped = if ($ended) { $true } else { Stop-ProcessTree -Process $p }
        # Bounded too: a process it left behind could hold the pipes open.
        $text = { param($task) try { if ($task.Wait(5000)) { @($task.Result -split '\r?\n' | Where-Object { $_ -match '\S' }) } } catch { Write-Verbose "output: $($_.Exception.Message)" } }
        [pscustomobject]@{ ExitCode = $(if ($ended) { $p.ExitCode } else { $null }); TimedOut = -not $ended; Stopped = $stopped; Output = @(& $text $out); Errors = @(& $text $err) }
    } finally {
        if (-not $p.HasExited) { $null = Stop-ProcessTree -Process $p }       # Ctrl+C while it ran
        $p.Dispose()
    }
}

# ------------------------------------------------------------------ the scan
function Get-CollectorScanProblem {
    <# What a scan's result means, as a message for the person installing ($null: it succeeded and wrote its file). #>
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$OutFile, [Parameter(Mandatory)][int]$TimeoutSec)
    $said = "$(@($Result.Errors | Where-Object { $_ -notlike 'warning: *' }) | Select-Object -Last 1)".Trim()
    $name = $script:SourceNames[$Source]
    if ($Result.TimedOut) {
        $text = "The sensor scan did not finish within $TimeoutSec s and was stopped."
        if (-not $Result.Stopped) { $text = "The sensor scan did not finish within $TimeoutSec s, and it could not be stopped: end Wtf.Collector.exe in Task Manager, or restart the PC." }
        return "$text A sensor or driver that does not answer can cause this: try again after a restart."
    }
    if ($Result.ExitCode -eq 1 -and $said -like 'no readings from *') {
        $why = if ($Source -eq 'hwinfo') { 'HWiNFO must be running, with Shared Memory Support on in its settings.' }
               else { "$name gave no sensor of this PC. That is normal in a virtual machine; on a real PC, try again after a restart." }
        return "The sensor scan found no sensors, so there is nothing to build dashboards from. $why The collector said: $said"
    }
    if ($Result.ExitCode -eq 1) { return "The sensor scan failed: $(if ($said) { $said } else { 'the collector gave no reason' })" }
    if ($Result.ExitCode -eq 2) { return "The collector did not accept the scan ($said). Use a collector package made for this version of wintelefluxana." }
    if ($Result.ExitCode -ne 0) { return "The collector stopped unexpectedly during the sensor scan (exit code $($Result.ExitCode)$(if ($said) { "; it said: $said" }))." }
    if (-not [IO.File]::Exists($OutFile)) { return 'The collector reported a finished sensor scan, but wrote no file. Use a collector package made for this version of wintelefluxana.' }
    $null
}

function Assert-CollectorRunnable([string]$Directory, [string]$ManifestSha256) {
    # Right before a collector package is run: intact, the one that was accepted before, and for an elevated run in a folder others cannot change.
    $refuse = { param([string]$m) $e = New-Object Exception $m; $e.Data['ExitCode'] = 2; throw $e }
    $state = Get-CollectorPackageState -Path $Directory
    if ($state.Problem) { & $refuse "The collector in $Directory is not intact, so it was not run: $("$($state.Problem)".TrimEnd('.'))." }
    if ($state.ManifestSha256 -ine $ManifestSha256) { & $refuse "The collector in $Directory is not the one that was checked, so it was not run." }
    if (Test-WtfElevated) {
        $weak = @(Find-ServiceTrustProblem -Path $Directory | Where-Object Scope -eq 'tree') | Select-Object -First 1
        if ($weak) { & $refuse "The collector in $Directory can be changed by non-administrators ($($weak.Path): $($weak.Problem)), so it was not run. Pass -CollectorDir with a collector package to replace it." }
    }
}
function Invoke-CollectorScan {
    <#
    Runs the one-shot sensor scan (Wtf.Collector profile) of the collector package in -Directory, into the new file
    -OutFile. The package must be the one that was accepted before (-ManifestSha256, from Confirm-CollectorPackage):
    every file is checked again right before it runs, and an elevated run refuses a folder that others can change.
    Throws with the reason (Exception.Data['ExitCode'] 2) when it finds nothing, fails, crashes or takes longer than
    -TimeoutSec. Returns the scan's warnings.
    #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][ValidateSet('lhm', 'hwinfo')][string]$Source, [Parameter(Mandatory)][string]$OutFile,
        [Parameter(Mandatory)][string]$ManifestSha256, [ValidateRange(1, 120)][int]$Seconds = $script:ScanSeconds, [int]$TimeoutSec = $script:ScanTimeoutSec)
    $refuse = { param([string]$m) $e = New-Object Exception $m; $e.Data['ExitCode'] = 2; throw $e }
    Assert-CollectorRunnable $Directory $ManifestSha256
    if (Test-Path -LiteralPath $OutFile) { & $refuse "The sensor scan writes a new file, and $OutFile already exists." }
    $r = Invoke-BoundedProcess -Exe (Join-Path $Directory 'Wtf.Collector.exe') -Arguments @('profile', '--source', $Source, '--out', $OutFile, '--seconds', "$Seconds") -TimeoutSec $TimeoutSec
    $why = Get-CollectorScanProblem -Result $r -Source $Source -OutFile $OutFile -TimeoutSec $TimeoutSec
    if ($why) { & $refuse $why }
    @($r.Errors | Where-Object { $_ -like 'warning: *' } | ForEach-Object { $_.Substring(9) })
}

function New-CollectorProfile {
    <#
    Scans the PC with the collector in -Directory (Invoke-CollectorScan) and makes its 2.0 hardware profile. Both files
    go to -WorkDirectory, a new folder of the caller's (administrators-only when elevated: the collector insists).
    Returns Path (hardware-profile.json there), Profile and Warnings; throws as Invoke-CollectorScan does.
    #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][ValidateSet('lhm', 'hwinfo')][string]$Source, [Parameter(Mandatory)][string]$WorkDirectory,
        [Parameter(Mandatory)][string]$ManifestSha256, [int]$Seconds = $script:ScanSeconds, [int]$TimeoutSec = $script:ScanTimeoutSec, $HostFacts)
    $scan = Join-Path $WorkDirectory 'scan.json'
    $warnings = @(Invoke-CollectorScan -Directory $Directory -Source $Source -OutFile $scan -ManifestSha256 $ManifestSha256 -Seconds $Seconds -TimeoutSec $TimeoutSec)
    if (-not $HostFacts) { $HostFacts = Get-SensorProfileHostFact }
    $path = Join-Path $WorkDirectory 'hardware-profile.json'
    try {
        $p = New-SensorProfile -ScanPath $scan -HostFacts $HostFacts -GeneratorVersion (Get-WtfVersion)
        if ($p.Source -cne $Source) { throw "the scan lists the sensors of '$($p.Source)', not of '$Source'" }
        Write-SensorProfile -Profile $p -Path $path
    } catch {
        $e = New-Object Exception("The sensor scan could not be used: $($_.Exception.Message)", $_.Exception); $e.Data['ExitCode'] = 2; throw $e
    }
    [pscustomobject]@{ Path = $path; Profile = $p; Warnings = $warnings }
}

function Get-InstalledCollector {
    <#
    The collector a 2.0 install runs, when it may be run again (rescan-hardware.ps1): Directory and ManifestSha256.
    Throws when it is not the one the install manifest records, or an unfinished install left it moved aside.
    #>
    param([Parameter(Mandatory)][string]$InstallDir, $Recorded)
    $again = 'Run .\install.ps1 -Upgrade with -CollectorDir and a collector package.'
    $sha = "$(Get-RecordValue $Recorded 'manifestSha256')"
    if (-not $sha) { throw "This install does not record its collector. $again" }
    if ((Get-CollectorRecovery -InstallDir $InstallDir -RecordedSha256 $sha).Action -ne 'none') { throw 'An unfinished install left the collector moved aside: run .\install.ps1 -Upgrade, which puts it back.' }
    $dir = (Get-CollectorFolderPath -InstallDir $InstallDir).Directory
    $s = Get-CollectorPackageState -Path $dir
    if ($s.Problem) { throw "The installed collector in $dir is not intact: $("$($s.Problem)".TrimEnd('.')). $again" }
    if ($s.ManifestSha256 -ine $sha) { throw "The collector in $dir is not the one this install recorded. $again" }
    [pscustomobject]@{ Directory = $dir; ManifestSha256 = $sha }
}

# ------------------------------------------------------------------ what the scan did not find
function Test-PawnIOInstalled {
    <# Whether the PawnIO driver is installed, by the uninstall entry LibreHardwareMonitor itself looks for. #>
    param([string[]]$Key = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO'))
    [bool]@($Key | Where-Object { Test-Path -LiteralPath $_ }).Count
}

function Get-ChoiceSet([string[]]$Id) {
    $set = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($i in $Id) { if ($i) { [void]$set.Add($i) } }
    , $set
}
function Get-SensorGap {
    <#
    The key readings a 2.0 hardware profile has no value for, by name, in the order people look for them. -NotCollected
    (sensor ids, SensorChoices.psm1): what is turned off is not missing. A profile lists those sensors with the value they
    have, so they are no gap; a kind without a value of which every sensor is turned off is not one either.
    #>
    param([Parameter(Mandatory)]$SensorProfile, [AllowNull()][string[]]$NotCollected)
    $have = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $off = Get-ChoiceSet $NotCollected
    $kinds = @{}      # of the sensors without a value: whether all of the kind are turned off
    foreach ($r in $SensorProfile.Readings) {
        $kind = "$($r.component) $($r.unit)"
        if ($r.hasValue) { [void]$have.Add($kind) }
        elseif ($off.Count) { $kinds[$kind] = $kinds[$kind] -ne $false -and $off.Contains((Get-SensorChoiceId -Reading $r)) }
    }
    foreach ($kind in $kinds.Keys) { if ($kinds[$kind]) { [void]$have.Add($kind) } }
    foreach ($k in @(
            @('CPU temperature', 'cpu celsius'), @('CPU power', 'cpu watt'), @('CPU clock speeds', 'cpu mhz')
            @('motherboard temperatures', 'board celsius'), @('motherboard voltages', 'board volt'), @('fan speeds from the motherboard', 'board rpm')
            @('memory module temperatures', 'dimm celsius'), @('GPU temperature', 'gpu celsius'), @('drive temperatures', 'drive celsius'))) {
        if (-not $have.Contains($k[1])) { $k[0] }
    }
}

function Get-SensorChoiceProblem {
    <# Why these choices cannot be used with this PC's sensors ($null: they can): nothing with a value would be left to collect. #>
    param([Parameter(Mandatory)]$SensorProfile, [AllowNull()][string[]]$NotCollected)
    $off = Get-ChoiceSet $NotCollected
    if (-not $off.Count) { return $null }
    $with = @($SensorProfile.Readings | Where-Object { $_.hasValue })
    if (-not $with.Count) { $with = @($SensorProfile.Readings) }      # none has a value yet: then all count
    foreach ($r in $with) { if (-not $off.Contains((Get-SensorChoiceId -Reading $r))) { return $null } }
    'Every sensor this PC has a value for would be turned off, so nothing would be collected. Leave at least one on (-ExcludeSensor lists the ones that are off; an empty list turns all of them on).'
}
function Get-UnknownChoice {
    <# The ids among -Id that no sensor of this PC has (now): they are kept, and have no effect until the device is there. #>
    param([Parameter(Mandatory)]$SensorProfile, [AllowNull()][string[]]$Id)
    if (-not @($Id | Where-Object { $_ }).Count) { return }
    $known = Get-ChoiceSet @($SensorProfile.Readings | ForEach-Object { Get-SensorChoiceId -Reading $_ })
    foreach ($i in $Id) { if ($i -and -not $i.StartsWith('presentmon|', [StringComparison]::Ordinal) -and -not $known.Contains($i)) { $i } }      # a game's readings are there only while one runs
}
function Test-CollectorGame {
    <#
    Whether the collector in -Directory can run PresentMon for the games' readings (run --presentmon). Asked as
    Get-CollectorChoiceProblem asks, and as there only the clear answer of an older one counts as no.
    #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$ManifestSha256, [int]$TimeoutSec = 30)
    Assert-CollectorRunnable $Directory $ManifestSha256
    $r = Invoke-BoundedProcess -Exe (Join-Path $Directory 'Wtf.Collector.exe') -Arguments @('run', '--presentmon') -TimeoutSec $TimeoutSec
    $usage = @($r.Errors | Where-Object { $_ -like 'usage:*' }) -join ' '
    -not ($r.ExitCode -eq 2 -and $usage -and $usage -notlike '*--presentmon*')
}
function Get-CollectorChoiceProblem {
    <#
    Why the collector in -Directory cannot be used with this installer ($null: it can). The Telegraf config names a choices
    file (run --choices); a collector from before that ends at once, Telegraf starts it again for ever, and nothing is
    collected. Asked with an incomplete command, which it answers with its usage text without looking at a sensor. Only
    that clear answer counts: anything else is left to the check that data arrives. Throws as Invoke-CollectorScan does
    when the package is not the one that was accepted (-ManifestSha256).
    #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$ManifestSha256, [int]$TimeoutSec = 30)
    Assert-CollectorRunnable $Directory $ManifestSha256
    $r = Invoke-BoundedProcess -Exe (Join-Path $Directory 'Wtf.Collector.exe') -Arguments @('run', '--choices') -TimeoutSec $TimeoutSec
    $usage = @($r.Errors | Where-Object { $_ -like 'usage:*' }) -join ' '
    if ($r.ExitCode -eq 2 -and $usage -and $usage -notlike '*--choices*') { 'The collector is older than this installer: it does not know the choice of sensors, and would not start. Pass -CollectorDir with the collector package of this release.' }
}
function Update-TrayMissingReading {
    <# After a new scan: the kinds of readings it has no value for, in the tray's public settings (tray.json). Nothing else in it changes. #>
    param([Parameter(Mandatory)][string]$TrayDir, [Parameter(Mandatory)]$SensorProfile, [AllowNull()][string[]]$NotCollected)
    $file = Join-Path $TrayDir 'tray.json'
    if (-not (Test-Path -LiteralPath $file)) { return }
    $j = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
    $j | Add-Member -NotePropertyName missingReadings -NotePropertyValue ([string[]]@(Get-SensorGap -SensorProfile $SensorProfile -NotCollected $NotCollected)) -Force
    Write-PublicReadFile -Path $file -Content ($j | ConvertTo-Json)
}

function Get-SensorSourceNote {
    <#
    What the chosen sensor source means for this PC, said before anything is changed. HWiNFO is the default and the
    more complete one. LibreHardwareMonitor on its own is a choice, and the lines say what it can cost. -PawnIO: whether
    the driver LibreHardwareMonitor reads the CPU and the motherboard through is installed. -NoOption: without the
    command-line option to use instead (the wizard asks).
    #>
    param([Parameter(Mandatory)][ValidateSet('lhm', 'hwinfo')][string]$Source, [bool]$PawnIO = (Test-PawnIOInstalled), [switch]$NoOption)
    if ($Source -eq 'hwinfo') {
        'Sensor source: HWiNFO (the default, and the most complete). It must be installed and running on this PC, as with 1.x.'
        return
    }
    'Sensor source: LibreHardwareMonitor, without HWiNFO. It can show fewer sensors than HWiNFO, which is the default.'
    'Often missing: some CPU, GPU and memory temperatures, voltages and power readings. Game FPS and frame times come from Intel PresentMon, which is installed with it.'
    if (-not $PawnIO) { 'The PawnIO driver is not installed on this PC, so CPU temperatures and power, and the motherboard, fan and memory module sensors will be missing too (https://pawnio.eu).' }
    if (-not $NoOption) { 'For the most sensors, use HWiNFO: -SensorSource hwinfo.' }
}

function Get-SensorSummary {
    <#
    What a scan found, for the end of an install: one line with the counts, and when key readings are missing, which
    and why. -PawnIO: whether the driver LibreHardwareMonitor reads the CPU and the motherboard through is installed.
    -NotCollected: the sensor ids that are turned off, which are counted and not called missing.
    #>
    param([Parameter(Mandatory)]$SensorProfile, [bool]$PawnIO = (Test-PawnIOInstalled), [AllowNull()][string[]]$NotCollected)
    $p = $SensorProfile
    $with = @($p.Readings | Where-Object { $_.hasValue }).Count
    "$with sensor readings from $($script:SourceNames["$($p.Source)"])$(if ($with -lt @($p.Readings).Count) { " ($(@($p.Readings).Count - $with) more without a value yet)" })"
    $off = Get-ChoiceSet $NotCollected
    $off = if ($off.Count) { @($p.Readings | Where-Object { $off.Contains((Get-SensorChoiceId -Reading $_)) }).Count } else { 0 }
    if ($off) { "$off of them $(if ($off -eq 1) { 'is' } else { 'are' }) turned off: not collected, and not on the dashboards." }
    $gap = @(Get-SensorGap -SensorProfile $p -NotCollected $NotCollected)
    if (-not $gap.Count) { return }
    "No values for: $($gap -join ', '). The dashboards have no panels for them."
    if ($p.Source -ceq 'hwinfo') { 'HWiNFO does not list them on this PC (or they are turned off in its sensors window).' }
    elseif ($PawnIO) { 'The PawnIO driver is installed, so that is not the reason: LibreHardwareMonitor may not support them on this hardware.' }
    else {
        $driver = @($gap | Where-Object { $_ -match '^(CPU|motherboard|fan|memory)' })
        if ($driver.Count) { "LibreHardwareMonitor reads the CPU, the motherboard and the memory modules through the PawnIO driver (https://pawnio.eu), which is not installed on this PC. To add it: .\install.ps1 -Upgrade -InstallPawnIO; or install it yourself and scan again: .\rescan-hardware.ps1" }
        if ($driver.Count -lt $gap.Count) { "This PC gave LibreHardwareMonitor no value for: $(@($gap | Where-Object { $_ -notin $driver }) -join ', ')." }
    }
}

# ------------------------------------------------------------------ the dashboards of a 2.0 PC, next to its 1.x one
function Get-CollectorDashboardPlan {
    <#
    Which dashboards a run makes, from the install manifest and what was given (nothing is read or changed):
     - Uid, Title: this PC's main dashboard. The first 2.0 run gives it a uid and title of its own, so the PC's 1.x
       dashboard stays as it is; later runs keep them. Going back to 1.x returns to the 1.x ones.
     - File: its file in a local Grafana's provisioning folder; the 1.x one keeps its own.
     - CaseUid, CaseHostName: the case display. All 1.x PCs share one; on a shared Grafana (-PerPc) a 2.0 PC has its
       own, because the two read different data. A local install has one PC, and keeps the one its screen may show.
     - From1x: this run turns a recorded 1.x install into a 2.0 one. Has1x: its 1.x dashboard is kept as history.
     - Replaces: the recorded uid when this run makes another one, for links to it.
     - Problem: why the uid given cannot be used.
    -PcUid, -SensorPcUid, -SensorCaseUid: this PC's uids on a shared Grafana (Get-PcDashboardUid, Get-PcCaseDisplayUid).
    #>
    param([string]$SensorSource, $Manifest, [switch]$PerPc, [string]$HostName, [string]$Uid, [switch]$UidGiven, [string]$Title, [switch]$TitleGiven,
        [string]$PcUid, [string]$SensorPcUid, [string]$SensorCaseUid)
    $s = Get-RecordValue $Manifest 'settings'
    $was2 = [int](Get-RecordValue $s 'hardwareProfileSchema') -ge 2
    $history = Get-RecordValue $s 'upgradedFrom1x'
    $recordedUid = "$(Get-RecordValue $Manifest 'dashboardUid')"
    $r = [pscustomobject]@{ Uid = $Uid; Title = $Title; File = 'wintelefluxana.json'; CaseUid = 'wintelefluxana-case'; CaseHostName = ''; From1x = $false; Has1x = $false; Replaces = $null; Problem = $null }
    if ($SensorSource) {
        $r.File = 'wintelefluxana2.json'
        if ($PerPc) { $r.CaseUid = $SensorCaseUid; $r.CaseHostName = $HostName }
        $r.From1x = [bool]$Manifest -and -not $was2
        $r.Has1x = $r.From1x -or [bool]$history
        $own = if ($PerPc) { $SensorPcUid } else { 'wintelefluxana-gaming2' }
        if (-not $UidGiven -and (-not $was2 -or $Uid -in 'wintelefluxana-gaming', 'wintelefluxana-gaming2', $PcUid, $SensorPcUid)) { $r.Uid = $own }
        $of1x = if ($r.From1x) { $recordedUid } else { "$(Get-RecordValue $history 'dashboardUid')" }
        if ($of1x -and $r.Uid -ceq $of1x) { $r.Problem = "-DashboardUid $($r.Uid) is this PC's 1.x dashboard, which is kept for its history. Leave -DashboardUid out, or choose another uid for the 2.0 dashboard." }
        # The names it was made with until 2.0.1 ("Gaming PC ... 2.0") give way to the shorter one; a title of the user's stays.
        if (-not $TitleGiven -and $Title -cin 'Gaming PC Health & Performance', 'Gaming PC Health & Performance 2.0') { $r.Title = 'PC Health & Performance' }
        # Two dashboards with one title in a folder are refused by older Grafana versions, and confusing in all.
        elseif (-not $TitleGiven -and $Title -cne 'PC Health & Performance' -and $Title -notmatch '\b2\.0$' -and -not ($was2 -and $Title -ceq "$(Get-RecordValue $s 'dashboardTitle')")) { $r.Title = "$Title 2.0" }
    } elseif ($was2) {
        if (-not $UidGiven) { $r.Uid = if (Get-RecordValue $history 'dashboardUid') { "$($history.dashboardUid)" } elseif ($PerPc) { $PcUid } else { 'wintelefluxana-gaming' } }
        if (-not $TitleGiven) { $r.Title = if (Get-RecordValue $history 'dashboardTitle') { "$($history.dashboardTitle)" } elseif ($Title -ceq 'PC Health & Performance') { 'Gaming PC Health & Performance' } else { $Title -replace ' 2\.0$', '' } }
    }
    if (($SensorSource -or $was2) -and $recordedUid -and $recordedUid -cne $r.Uid) { $r.Replaces = $recordedUid }
    $r
}

function New-UpgradeHistory {
    <#
    The install manifest's settings.upgradedFrom1x: when a 1.x install became a 2.0 one and where its history is, so a
    later version can offer to remove the 1.x dashboard once its data is gone. -ProfileCopy: the 1.x hardware profile
    that was kept, if there was one. retentionDays only for a local install: a server's own setting is not known here.
    #>
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$HostName, [string]$ProfileCopy, [DateTime]$At = [DateTime]::UtcNow)
    $s = Get-RecordValue $Manifest 'settings'
    $local = "$(Get-RecordValue $Manifest 'mode')" -eq 'local'
    $days = $null; if ($local) { $days = Get-RecordValue $s 'retentionDays' }
    $copy = $null; if ($ProfileCopy) { $copy = $ProfileCopy }
    [ordered]@{
        upgradedAt = $At.ToUniversalTime().ToString('o'); fromVersion = "$(Get-RecordValue $Manifest 'version')"; mode = "$(Get-RecordValue $Manifest 'mode')"
        dashboardUid = "$(Get-RecordValue $Manifest 'dashboardUid')"; dashboardTitle = "$(Get-RecordValue $s 'dashboardTitle')"; grafanaUrl = Get-RecordValue $s 'grafanaUrl'
        host = $HostName; measurement = 'hwinfo'; influxUrl = Get-RecordValue $s 'influxUrl'; database = Get-RecordValue $s 'database'; retentionDays = $days
        hardwareProfile = $copy
    }
}

# ------------------------------------------------------------------ does the collector really deliver?
function ConvertFrom-CollectorHealth {
    <# Written (readings the collector wrote), Readings and State from Get-DeliveryCheckQuery's Health result; $null when no health line arrived. #>
    param($Result)
    if ($null -eq $Result -or -not (Get-RecordValue $Result 'series')) { return $null }
    $row = @($Result.series[0].values[0])
    $h = [pscustomobject]@{ Written = 0.0; Readings = 0.0; State = '' }
    $columns = @($Result.series[0].columns)
    for ($i = 0; $i -lt $columns.Count; $i++) {
        if ($null -eq $row[$i]) { continue }
        switch ($columns[$i]) { 'written' { $h.Written = [double]$row[$i] } 'readings' { $h.Readings = [double]$row[$i] } 'state' { $h.State = "$($row[$i])" } }
    }
    $h
}

function Get-CollectorDeliveryProblem {
    <# Why a running 2.0 service counts as not delivering, for the failure message. -Health: ConvertFrom-CollectorHealth of the last look. #>
    param($Health, [Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][int]$Seconds, [Parameter(Mandatory)][string]$Log)
    $hint = if ($Source -eq 'hwinfo') { ' Check that HWiNFO is running with Shared Memory Support on.' } else { '' }
    if (-not $Health) { return "The collector on $HostName did not report within $Seconds s: no wtf_collector_health data reached InfluxDB.$hint See $Log." }
    if ($Health.Written -le 0) { return "The collector on $HostName runs, but wrote no sensor readings within $Seconds s (its state: $(if ($Health.State) { $Health.State } else { 'unknown' })).$hint See $Log." }
    "The collector on $HostName wrote $($Health.Written) sensor readings, but this service's sensor data did not reach InfluxDB within $Seconds s.$hint See $Log."
}

function Resolve-DashboardLink {
    <#
    The tray's link when it goes to one of this PC's own dashboards (-MainUid, -CanvasUid, -PhoneUid): to -OpenUid, the one that opens
    first, with the rest of the link as it is. Any other link (a Home Assistant panel, another dashboard) stays as given.
    -OtherUid: one more that counts as its own. Without an -OpenUid there is none to open: the link goes to Grafana itself.
    #>
    param([string]$Link, [Parameter(Mandatory)][string]$MainUid, [Parameter(Mandatory)][string]$CanvasUid, [string]$PhoneUid, [string]$OtherUid, [string]$OpenUid)
    # After the uid comes the other dashboard's name, which goes; Grafana does not need one.
    $own = @($MainUid, $CanvasUid, $PhoneUid, $OtherUid | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    if (-not $OpenUid) { return $Link -replace "/d/(?:$own)(?:[/?#].*)?$", '/' }
    $Link -replace "/d/(?:$own)(?:/[^?#]*)?(?=[?#]|$)", "/d/$OpenUid"
}

Export-ModuleMember -Function Resolve-DashboardLink, Get-DefaultSensorSource, Get-ProfileModeProblem, Invoke-BoundedProcess, Get-CollectorScanProblem, Invoke-CollectorScan, New-CollectorProfile, Get-InstalledCollector,
    Test-PawnIOInstalled, Get-SensorGap, Get-SensorChoiceProblem, Get-UnknownChoice, Get-CollectorChoiceProblem, Test-CollectorGame, Update-TrayMissingReading, Get-SensorSourceNote, Get-SensorSummary, Get-CollectorDashboardPlan, New-UpgradeHistory, ConvertFrom-CollectorHealth, Get-CollectorDeliveryProblem
