<#
.SYNOPSIS
Removes what wintelefluxana installed on this PC, using the install manifest
(C:\ProgramData\wintelefluxana\install-manifest.json) to know exactly what that is.

.DESCRIPTION
Always removed: the wintelefluxana Telegraf service, its program folder, its config (which holds the
InfluxDB credentials), logs and backups, the tray and the installer copy it uses.

Each optional part the install added is listed and either removed or kept:
  Frame capture        the PresentMon copy in wintelefluxana's folder      removed  (-KeepFrameCapture)
  Local InfluxDB and   the programs, startup tasks, firewall rule and      removed  (-KeepLocalStack:
    Grafana            the filter that closes a port (-Local installs)               they keep running)
  Local history        their data: InfluxDB history, Grafana settings;     kept     (-RemoveData)
                       and the benchmark sessions kept in ProgramData
  Reports              incident reports, diagnostics exports, raw          removed  (-KeepReports)
                       benchmark captures
  HWiNFO               only if wintelefluxana's installer installed it     kept     (-RemoveHWiNFO:
                       (through WinGet)                                              its uninstaller opens)
  PawnIO driver        the same rule (2.0 on LibreHardwareMonitor)         kept     (-RemovePawnIO)
Anything that was on the PC before the install (HWiNFO, PawnIO, PresentMon, an InfluxDB or Grafana) is never
listed. Data in a remote InfluxDB/Grafana is never touched.

What is kept of wintelefluxana's own parts (local InfluxDB/Grafana, frame capture, history, reports) is
recorded in C:\ProgramData\wintelefluxana\kept-components.json: running the uninstaller again offers to
remove it, and installing again takes it over.

Never removed: anything not recorded. A service is only removed if it still runs the recorded program;
every folder is checked (no drive roots or system folders, and it must sit inside the recorded
install/data root) before it is deleted.

Installs made before the manifest existed (service "telegraf" in C:\Program Files\Telegraf) are
removed only when their telegraf.conf carries the wintelefluxana header.

Exit codes: 0 done | 1 error (including a requested HWiNFO or PawnIO removal that did not happen) | 2 not elevated, or
options that cannot be used (nothing was changed) | 3 cancelled in the menu (nothing was changed).

.EXAMPLE
.\uninstall.ps1                               # the defaults above
.\uninstall.ps1 -RemoveData                   # also the local history
.\uninstall.ps1 -KeepLocalStack               # keep the local InfluxDB and Grafana running, with their data
.\uninstall.ps1 -KeepReports -RemoveHWiNFO    # keep reports; also remove the HWiNFO the installer added
.\uninstall.ps1 -NonInteractive               # the defaults above, without any question
.\uninstall.ps1 -WhatIf                       # show what would be removed
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$RemoveData,                      # also the local history (InfluxDB data, Grafana settings and dashboards, benchmark sessions)
    [switch]$KeepLocalStack,                  # keep the local InfluxDB and Grafana (running, with their data)
    [switch]$KeepFrameCapture,                # keep the PresentMon copy used for frame capture
    [switch]$KeepReports,                     # keep incident reports, diagnostics exports and raw benchmark captures
    [switch]$RemoveHWiNFO,                    # also remove HWiNFO, if wintelefluxana's installer installed it
    [switch]$RemovePawnIO,                    # also remove the PawnIO driver, if wintelefluxana's installer installed it
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [switch]$KeepFiles,                       # remove services/tasks only; leave program and data folders
    [switch]$Local,                           # accepted for compatibility (the manifest says whether a local stack exists)
    [string]$LocalInstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$TaskPrefix = 'wintelefluxana',   # pre-manifest -Local installs only
    [switch]$Interactive,                     # always show the menu (shown anyway when run without flags in a console)
    [switch]$NonInteractive                   # never ask anything: the defaults, changed only by the other flags (not with -RemoveHWiNFO or -RemovePawnIO)
)
$ErrorActionPreference = 'Stop'
$wi = $WhatIfPreference; $WhatIfPreference = $false     # module loading would otherwise print -WhatIf noise
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Common.psm1') -Force      # first: it corrects the module path (started from PowerShell 7)
Import-Module CimCmdlets -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Tui.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\Uninstall.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\AppStartup.psm1') -Force       # the 2.0 app's startup entry and Start menu entry
Import-Module (Join-Path $PSScriptRoot 'scripts\HWiNFO.Setup.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\PawnIO.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\PortFilter.psm1') -Force
$WhatIfPreference = $wi

$why = Get-UninstallOptionProblem -NonInteractive:$NonInteractive -Interactive:$Interactive -RemoveHWiNFO:$RemoveHWiNFO -RemovePawnIO:$RemovePawnIO -ConfirmEachStep:([bool]$PSBoundParameters['Confirm'])
if ($why) { Write-Host "$why Nothing was changed." -ForegroundColor Red; exit 2 }
if ($NonInteractive) { $ConfirmPreference = 'None' }      # also when the session it runs in asks for confirmations

$manifestPath = Get-WtfManifestPath -DataRoot $DataRoot
$keptPath = Get-KeptRecordPath -DataRoot $DataRoot
$m = $null; $kept = $null
# The manifest or record decides what is shown, offered and deleted, so it must be one only administrators could have written.
# That is checked before anything in it is used, and the file is read once: what was checked is what is used.
try {
    $recorded = Read-InstallRecord -Path $manifestPath -Kind manifest -TrustedOnly:(-not $WhatIfPreference)
    if ($recorded) { $m = $recorded.Record }
    else { $recorded = Read-InstallRecord -Path $keptPath -Kind kept -TrustedOnly:(-not $WhatIfPreference); if ($recorded) { $kept = $recorded.Record } }
} catch { Write-Host "ERROR: $($_.Exception.Message) Nothing was changed." -ForegroundColor Red; exit 1 }
if ($recorded -and $recorded.Problem) {
    if (-not $WhatIfPreference) { Write-Host "ERROR: $($recorded.Problem). It may not have been written by wintelefluxana's installer, so nothing was changed. If it is yours, make it and its folder changeable by administrators only and run this again." -ForegroundColor Red; exit 1 }
    Write-Warning "$($recorded.Problem). A real run would refuse to use it; this only shows what it lists."
}
$hwRecord = if ($m -and $m.settings -and $m.settings.PSObject.Properties['hwinfoInstalled']) { $m.settings.hwinfoInstalled } elseif ($kept -and $kept.PSObject.Properties['hwinfo']) { $kept.hwinfo } else { $null }
$hwEntries = @(if ($hwRecord) { Get-HwinfoUninstallEntry })
$pawnRecorded = ($m -and $m.settings -and $m.settings.PSObject.Properties['pawnIOInstalled'] -and $m.settings.pawnIOInstalled) -or ($kept -and $kept.PSObject.Properties['pawnio'] -and $kept.pawnio)
$pawnEntries = @(if ($pawnRecorded) { Get-PawnIOUninstallEntry })
$notes = New-Object System.Collections.Generic.List[string]
$components = @(Get-UninstallComponent -Manifest $m -Kept $kept -HwinfoEntries $hwEntries -PawnIOEntries $pawnEntries -Notes $notes)

# ---- choices: flags first; the menu (with -Interactive, or when run without any flag from a console) starts from them
$choices = @{}
foreach ($f in @(@('KeepFrameCapture', 'frameCapture', $true), @('KeepLocalStack', 'localStack', $true), @('KeepReports', 'reports', $true),
                 @('RemoveData', 'localData', $false), @('RemoveHWiNFO', 'hwinfo', $false), @('RemovePawnIO', 'pawnio', $false))) {
    if ($PSBoundParameters.ContainsKey($f[0])) {
        $on = [bool]$PSBoundParameters[$f[0]]
        $choices[$f[1]] = $(if ($on -eq $f[2]) { 'keep' } else { 'remove' })
    }
}
if (Test-UninstallMenu -NonInteractive:$NonInteractive -Interactive:$Interactive -OptionCount $PSBoundParameters.Count -Console (Test-TuiAvailable)) {
    if (-not (Test-TuiAvailable)) { Write-Host '-Interactive needs an interactive console.' -ForegroundColor Red; exit 2 }
    $rows = [ordered]@{}
    if ($m) {
        $rows['Installed'] = "wintelefluxana $($m.version), $($m.mode) mode, since $($m.installedAt)"
        $rows['Service'] = (@($m.services) | ForEach-Object { $_.name }) -join ', '
        $rows['Program files'] = $m.paths.installDir
        $rows['Config + logs'] = "$($m.paths.dataDir) (holds the InfluxDB credentials; always removed)"
    } elseif ($kept) {
        $rows['Kept'] = "parts of wintelefluxana $($kept.version) that an uninstall kept on $($kept.keptAt)"
    } else { $rows['Installed'] = 'no install manifest found: only a pre-2026-12 install (if any) is looked for' }
    Show-TuiSummary 'wintelefluxana uninstall' $rows
    if ($components.Count) {
        while ($true) {
            $sel = [bool[]]@($components | ForEach-Object { $d = $(if ($choices.ContainsKey($_.Id)) { $choices[$_.Id] } else { $_.Default }); $d -eq 'remove' })
            $pick = Read-TuiMenu -Title 'Choose what to remove (checked = removed, unchecked = kept)' -Multi -Selected $sel `
                -Options @($components | ForEach-Object { [pscustomobject]@{ Label = $_.Label; Description = $_.Description } })
            if ($null -eq $pick) { Write-Host 'Cancelled: nothing was changed.'; exit 3 }
            for ($i = 0; $i -lt $components.Count; $i++) { $choices[$components[$i].Id] = $(if ($pick[$i]) { 'remove' } else { 'keep' }) }
            try { $null = Resolve-UninstallChoice -Components $components -Choices $choices; break }
            catch { Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow; $choices.Remove('localData') }
        }
    }
    $opts = @(@{ Label = $(if ($m) { 'Remove wintelefluxana' } else { 'Remove what is checked' }); Description = 'as chosen above; data in your InfluxDB/Grafana server is never touched' }
              @{ Label = 'Only show what would be removed'; Description = 'same as -WhatIf' }
              @{ Label = 'Cancel'; Description = 'nothing is changed' })
    $c = Read-TuiMenu -Title 'What do you want to do?' -Options $opts
    $label = if ($null -ne $c) { $opts[$c].Label } else { 'Cancel' }
    switch -Wildcard ($label) {
        'Only show*' { $WhatIfPreference = $true }
        'Cancel' { Write-Host 'Cancelled: nothing was changed.'; exit 3 }
    }
}
try { $choice = Resolve-UninstallChoice -Components $components -Choices $choices }
catch { Write-Host "ERROR: $($_.Exception.Message) Nothing was changed." -ForegroundColor Red; exit 1 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfPreference) { Write-Host 'Run from an elevated PowerShell.' -ForegroundColor Red; exit 2 }

function Info([string]$m) { Write-Host "  $m" }
function Remove-OwnedService([string]$name, [string]$binary) {
    $s = Get-ServiceInfo $name
    if (-not $s) { return }
    if ($binary -and -not (Test-OwnedServiceBinary -CommandLine $s.PathName -Binary $binary)) { Write-Warning "Service '$name' does not run $binary ($($s.PathName)); left untouched."; return }
    if ($PSCmdlet.ShouldProcess("service '$name'", 'Stop and remove')) {
        if ($s.State -ne 'Stopped') { Stop-Service -Name $name -Force }
        $null = Invoke-Native 'sc.exe' @('delete', $name) "Removing service $name"
        # Windows keeps the trace session of a PresentMon that was killed with the collector (PresentMonProcess.cs): that one, by its name, and mostly there is none.
        try { $null = Invoke-Native 'logman.exe' @('stop', 'wintelefluxana_games', '-ets') 'Stopping the trace session' -Quiet } catch { Write-Verbose "No trace session: $_" }
        Info "Removed service '$name'"
    }
}
function Remove-OwnedTask([string]$name, [string[]]$roots) {
    # Only a task that runs a program (or script) inside wintelefluxana's own folders: a name proves nothing.
    $why = Get-TaskOwnershipProblem -Name $name -Roots $roots
    if ($why) { Write-Warning "Kept $why."; return }
    if ((Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess("scheduled task '$name'", 'Stop and remove')) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Info "Removed scheduled task '$name'"
    }
}
function Remove-OwnedFirewallRule([string]$name, [string[]]$roots) {
    $why = Get-FirewallRuleOwnershipProblem -DisplayName $name -Roots $roots
    if ($why) { Write-Warning "Kept $why."; return }
    Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | ForEach-Object {
        if ($PSCmdlet.ShouldProcess("firewall rule '$name'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Info "Removed firewall rule '$name'" }
    }
}
function Remove-OwnedPortFilter($recorded) {
    <# The filter that closes a port of the local InfluxDB: ours by its GUID, so also one that no record mentions. #>
    try {
        if ((Get-PortFilter) -and $PSCmdlet.ShouldProcess('the filter that closes a port of the local InfluxDB', 'Remove')) { $null = Remove-PortFilter; Info 'Removed the filter that closed a port of the local InfluxDB' }
    } catch {
        if ($recorded -and -not $WhatIfPreference) { Write-Warning "The filter that closes port $recorded could not be removed ($($_.Exception.GetBaseException().Message)). The command in docs/troubleshooting.md, 'The port of InfluxDB that setup closes', removes it." }
    }
}
function Stop-ProcessesUnder([string[]]$roots) {
    $roots = @($roots | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    if (-not $roots.Count) { return }
    Get-CimInstance Win32_Process | Where-Object {
        $p = $_.ExecutablePath; $p -and @($roots | Where-Object { $p.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count
    } | ForEach-Object { if ($PSCmdlet.ShouldProcess("$($_.Name) (pid $($_.ProcessId))", 'Stop')) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
}
function Remove-Folder([string]$path, [string[]]$under, [string]$what, [string]$Kind) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    if ($Kind) {
        # Only what wintelefluxana created: if anything else is in there, delete our entries and keep the folder.
        $foreign = @(Get-UnownedEntry -Path $path -Kind $Kind)
        if ($foreign.Count) {
            foreach ($e in Get-ChildItem -LiteralPath $path -Force | Where-Object { $_.Name -notin $foreign }) {
                if ($PSCmdlet.ShouldProcess($e.FullName, "Delete ($what)")) { Remove-SafePath -Path $e.FullName -Under @($path) }
            }
            Write-Warning "Kept ${path}: it also contains files wintelefluxana did not create ($(($foreign | Select-Object -First 3) -join ', '))."
            return
        }
    }
    if (-not (Test-SafeRemovalPath -Path $path -Under $under)) { Write-Warning "Not deleting '$path': it is not a safe, project-owned folder."; return }
    $noun = if (Test-Path -LiteralPath $path -PathType Leaf) { 'file' } else { 'folder' }
    if ($PSCmdlet.ShouldProcess($path, "Delete $noun ($what)")) { Remove-SafePath -Path $path -Under $under; Info "Deleted $path" }
}
function Get-Component([string]$id) { $components | Where-Object Id -eq $id | Select-Object -First 1 }
function Remove-OptionalPart([string]$installRoot, [string]$dataRoot) {
    <# The optional components chosen for removal, except the local history, HWiNFO and PawnIO (done last). #>
    $ls = Get-Component 'localStack'
    if (-not $ls) { Remove-OwnedPortFilter }
    elseif ($choice['localStack'] -eq 'remove') {
        foreach ($t in $ls.Tasks) { Remove-OwnedTask $t $ls.Folders }
        Stop-ProcessesUnder $ls.Folders      # Grafana plugins run as separate processes
        if (-not $WhatIfPreference) { Start-Sleep -Seconds 2 }
        foreach ($r in $ls.FirewallRules) { Remove-OwnedFirewallRule $r $ls.Folders }
        Remove-OwnedPortFilter $ls.PortFilter
        if (-not $KeepFiles) { foreach ($f in $ls.Folders) { Remove-Folder $f @($installRoot) "local $(Split-Path -Leaf $f) program files" } }
    }
    if ($KeepFiles) { return }
    $fc = Get-Component 'frameCapture'
    if ($fc -and $choice['frameCapture'] -eq 'remove') { foreach ($f in $fc.Folders) { Remove-Folder $f @($installRoot) 'frame capture (PresentMon copy)' } }
    $rep = Get-Component 'reports'
    if ($rep -and $choice['reports'] -eq 'remove') { foreach ($f in $rep.Folders) { Remove-Folder $f @($dataRoot) "reports ($(Split-Path -Leaf $f))" } }
}
function Save-KeptRecord($rec) {
    <# Written before anything is deleted, so an interrupted uninstall still knows what is to be kept. #>
    if (-not $rec -or -not $PSCmdlet.ShouldProcess($keptPath, 'Record what is kept')) { return }
    Write-RestrictedFile -Path $keptPath -Content ($rec | ConvertTo-Json -Depth 5)
}
function Remove-LocalData([string]$dataRoot, $rec) {
    <# The local history (only its folders while something is kept; otherwise every entry an install creates). #>
    $ld = Get-Component 'localData'
    $all = (-not $rec) -and (($ld -and $choice['localData'] -eq 'remove') -or (-not $ld -and $RemoveData))
    if ($ld -and $choice['localData'] -eq 'remove' -and $rec) { foreach ($f in $ld.Folders) { Remove-Folder $f @($dataRoot) "local history ($(Split-Path -Leaf $f))" }; return }
    if (-not $all) { return }
    if (-not (Test-PathWithin -Path $dataRoot -Roots @($DataRoot)) -or -not (Test-PathWithin -Path $DataRoot -Roots @($dataRoot))) {
        Write-Warning "Kept ${dataRoot}: it is not the data folder this uninstaller was run for ($DataRoot)."; return
    }
    $e = Get-DataRootEntry -DataRoot $dataRoot -Exclude @('install-manifest.json', 'install-manifest.json.previous', 'kept-components.json')
    # The Telegraf data folder keeps what wintelefluxana did not create in it, as when it is removed on its own.
    foreach ($f in $e.Owned) { if ((Split-Path -Leaf $f) -eq 'telegraf') { Remove-Folder $f @($dataRoot) 'local data' -Kind DataDir } else { Remove-Folder $f @($dataRoot) 'local data' } }
    if ($e.Foreign.Count) { Write-Warning "Kept in ${dataRoot}: $(($e.Foreign | Select-Object -First 5) -join ', ') (not created by wintelefluxana)." }
}
function Complete-Uninstall([string]$installRoot, [string]$dataRoot, $rec) {
    <# Last: the record (if nothing is kept any more) and the folders left empty. #>
    if (-not $rec -and (Test-Path -LiteralPath $keptPath) -and $PSCmdlet.ShouldProcess($keptPath, 'Delete the record of kept parts')) { Remove-Item -LiteralPath $keptPath -Force }
    foreach ($root in $installRoot, $dataRoot) {
        if ($root -and (Test-Path -LiteralPath $root) -and -not (Get-ChildItem -LiteralPath $root -Force)) { Remove-Folder $root $null 'empty folder' }
    }
    if ($rec) { Info "Kept: $((@($components | Where-Object { $rec.kept -contains $_.Id }) | ForEach-Object { $_.Label }) -join ', ') (recorded in $keptPath; run the uninstaller again to remove them)" }
    elseif (-not $WhatIfPreference -and $dataRoot -and (Test-Path -LiteralPath $dataRoot)) {
        $left = @(Get-ChildItem -LiteralPath $dataRoot -Force | ForEach-Object { $_.Name })
        Info "Left $dataRoot in place: it still holds $(($left | Select-Object -First 5) -join ', '). Delete it yourself if you no longer need it."
    }
}
function Remove-AddedProgram([string]$installRoot, [string]$dataRoot, [string]$version) {
    <#
    HWiNFO and PawnIO, last: programs the installer added through WinGet. Checked again after WinGet; one that is still
    there stays in the record, so a later run can retry. False when a requested removal did not happen.
    #>
    $pending = @{}
    foreach ($p in @{ Id = 'hwinfo'; Name = 'HWiNFO'; Flag = '-RemoveHWiNFO' }, @{ Id = 'pawnio'; Name = 'PawnIO'; Flag = '-RemovePawnIO' }) {
        $c = Get-Component $p.Id
        if (-not $c -or $choice[$p.Id] -ne 'remove') { continue }
        if (-not $PSCmdlet.ShouldProcess("$($p.Name) ($($c.Hwinfo.installLocation))", 'Uninstall through WinGet (its uninstaller opens)')) { continue }
        $r = if ($p.Id -eq 'hwinfo') { Uninstall-HwinfoPackage } else { Uninstall-PawnIOPackage }
        $entries = @(if ($p.Id -eq 'hwinfo') { Get-HwinfoUninstallEntry } else { Get-PawnIOUninstallEntry })
        $still = (Get-HwinfoOwnership -Record $c.Hwinfo -Entries $entries -Name $p.Name).Owned
        if ($r.Ok -and -not $still) { Info $r.Message; continue }
        Write-Host "  $(if ($r.Ok) { "WinGet reported success, but $($p.Name) is still installed." } else { $r.Message })" -ForegroundColor Yellow
        $pending[$p.Id] = $c.Hwinfo
        if (-not $KeepFiles) { Info "Run the uninstaller again ($($p.Flag)) to try again." }
    }
    if (-not $pending.Count) { return $true }
    if (-not $KeepFiles) {
        $rec = New-KeptRecord -Components $components -Choice $choice -InstallRoot $installRoot -DataRoot $dataRoot -Version $version -HwinfoPending $pending['hwinfo'] -PawnIOPending $pending['pawnio']
        if ($PSCmdlet.ShouldProcess($keptPath, 'Record what is left for a later attempt')) {
            if (-not (Test-Path -LiteralPath $dataRoot)) { New-RestrictedDirectory -Path $dataRoot | Out-Null }
            Write-RestrictedFile -Path $keptPath -Content ($rec | ConvertTo-Json -Depth 5)
            Info "Recorded in $keptPath."
        }
    }
    $false
}

$failed = $false
try {
    if ($m) {
        Write-Host "Removing wintelefluxana $($m.version) ($($m.mode) install, recorded $($m.installedAt))" -ForegroundColor Cyan
        foreach ($c in $components) { Info (Get-UninstallComponentLine $c $choice[$c.Id]) }
        $installRoot = $m.paths.installRoot; $dataRoot = $m.paths.dataRoot
        $rec = if ($KeepFiles) { $null } else { New-KeptRecord -Components $components -Choice $choice -InstallRoot $installRoot -DataRoot $dataRoot -Version "$($m.version)" }
        Save-KeptRecord $rec
        $stackTasks = @(if (Get-Component 'localStack') { (Get-Component 'localStack').Tasks })
        foreach ($s in @($m.services)) { Remove-OwnedService $s.name $s.binary }
        foreach ($t in @($m.scheduledTasks) | Where-Object { $_ -and $_ -notin $stackTasks }) { Remove-OwnedTask $t @($installRoot) }
        # The app (2.0), where install.ps1 puts it. Its programs are ended first, a setup window too: Windows does not delete a program in use.
        $appDir = (Get-CollectorFolderPath -InstallDir $installRoot -Kind app).Directory
        $hasApp = [bool]($m.paths.PSObject.Properties['appDir'] -and "$($m.paths.appDir)" -ieq $appDir)
        # What starts the app, by the program it starts: a value or a shortcut of that name can be somebody else's.
        $appExe = if ($hasApp) { Join-Path $appDir 'wintelefluxana.exe' }
        $starts = Get-StartupOwnership -Own $appExe
        if ($starts.Entry -and $PSCmdlet.ShouldProcess("startup entry 'wintelefluxana'", 'Remove')) {
            Remove-StartupEntry
            Clear-StartupDisabled -UserSid (@("$($m.settings.trayUser)") + @(Get-DesktopUser | ForEach-Object Sid))
            Info "Removed the startup entry 'wintelefluxana'"
        }
        if ($starts.Shortcut -and $PSCmdlet.ShouldProcess((Get-StartMenuPath), 'Delete the Start menu entry')) { Restore-StartMenuEntry -Entry $null; Info "Deleted $(Get-StartMenuPath)" }
        foreach ($f in $starts.Foreign) { Write-Warning "Left $f." }
        if ($hasApp -and -not $WhatIfPreference) { Remove-TrayStartTask -Executable $appExe }      # left by an install that was killed
        if (($m.paths.trayDir -or $hasApp) -and $PSCmdlet.ShouldProcess('the tray (every signed-in user)', 'Stop')) { $null = Stop-TrayProcess -TrayDir "$($m.paths.trayDir)" -AppDir $(if ($hasApp) { $appDir, (Join-Path $installRoot 'setup\app') }) -SetupToo }
        Remove-OptionalPart $installRoot $dataRoot
        if (-not $KeepFiles) {
            Remove-Folder $m.paths.installDir @($installRoot) 'Telegraf program files' -Kind InstallDir
            Remove-Folder $m.paths.trayDir @($installRoot) 'tray program files'
            if ($hasApp) {
                Remove-Folder $appDir @($installRoot) 'app (tray and setup window)'
                Remove-Folder "$appDir.previous" @($installRoot) 'app folder kept by an unfinished install'
            }
            # The installer copy the tray runs (Settings); get.ps1 -Uninstall deletes it itself when this runs from it.
            $setupDir = Join-Path $installRoot 'setup'
            if ([IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') -ne $setupDir) { Remove-Folder $setupDir @($installRoot) 'installer copy for the tray' }
            foreach ($l in @(Get-ChildItem -LiteralPath $installRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^setup\.(new|old)-[0-9a-f]{6,8}$' })) {
                Remove-Folder $l.FullName @($installRoot) 'setup folder left by an unfinished upgrade'
            }
            foreach ($l in @(Get-ChildItem -LiteralPath $installRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^((collector|app)\.staging-[0-9a-f]{32}|stack-[0-9a-f]{12})$' })) {
                Remove-Folder $l.FullName @($installRoot) 'staging folder left by an unfinished install'
            }
            Remove-Folder $m.paths.statusDir @($dataRoot) 'collector status for the tray'
            Remove-Folder (Join-Path $dataRoot 'output') @($dataRoot) 'generated dashboards and config'      # an install from a Windows Installer package
            # The Telegraf data folder holds the InfluxDB credentials (config + backups): always removed.
            Remove-Folder $m.paths.dataDir @($dataRoot) 'Telegraf config with credentials, logs, backups' -Kind DataDir
            Remove-LocalData $dataRoot $rec
            # The manifest goes last: until then, running this again finds the install and finishes the job.
            if ($PSCmdlet.ShouldProcess($manifestPath, 'Delete install manifest')) {
                # The record of an unfinished install, the install's Grafana token, the copy kept by the last upgrade, the manifest.
                foreach ($p in (Join-Path $DataRoot 'install-transaction.json'), (Join-Path $DataRoot 'grafana-token.json'), "$manifestPath.previous", $manifestPath) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
            }
            Complete-Uninstall $installRoot $dataRoot $rec
        }
        foreach ($n in $notes) { Info $n }
        if (-not (Remove-AddedProgram $installRoot $dataRoot "$($m.version)")) { $failed = $true }
    } elseif ($kept) {
        # ---- what an earlier uninstall kept
        Write-Host "Removing what the uninstall of wintelefluxana $($kept.version) kept on $($kept.keptAt)" -ForegroundColor Cyan
        if (-not $components.Count) { Info 'None of it is still there.' }
        foreach ($c in $components) { Info (Get-UninstallComponentLine $c $choice[$c.Id]) }
        $installRoot = "$($kept.installRoot)"; $dataRoot = "$($kept.dataRoot)"
        $rec = if ($KeepFiles) { $kept } else { New-KeptRecord -Components $components -Choice $choice -InstallRoot $installRoot -DataRoot $dataRoot -Version "$($kept.version)" }
        if (-not $KeepFiles) { Save-KeptRecord $rec }
        Remove-OptionalPart $installRoot $dataRoot
        if (-not $KeepFiles) { Remove-LocalData $dataRoot $rec; Complete-Uninstall $installRoot $dataRoot $rec }
        foreach ($n in $notes) { Info $n }
        if (-not (Remove-AddedProgram $installRoot $dataRoot "$($kept.version)")) { $failed = $true }
    } else {
        # ---- installs from before the manifest existed
        $found = $false
        $legacy = Get-ServiceInfo 'telegraf'
        if ($legacy) {
            $conf = Get-ServiceConfigPath $legacy.PathName
            if (Test-WintelefluxanaConfig $conf) {
                $found = $true
                Write-Host "Removing the pre-manifest wintelefluxana install (service 'telegraf', $conf)" -ForegroundColor Cyan
                Remove-OwnedService 'telegraf' $null
                if (-not $KeepFiles) {
                    $dir = Split-Path -Parent $conf
                    $known = '^(telegraf\.exe|hwinfo-telegraf-plugin\.exe|telegraf\.conf(\.bak-\d{8}-\d{6})?|telegraf(\.\d{4}-\d{2}-\d{2}-\d+)?\.log(\.\d+)?)$'
                    $others = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch $known })
                    if ($others.Count) { Write-Warning "Left $dir in place: it contains files wintelefluxana did not create." } else { Remove-Folder $dir $null 'old Telegraf install' }
                }
            } else { Write-Warning "Service 'telegraf' is not a wintelefluxana install ($($legacy.PathName)); left untouched." }
        }
        $legacyHomes = @((Join-Path $LocalInstallRoot 'influxdb'), (Join-Path $LocalInstallRoot 'grafana'))
        foreach ($name in "$TaskPrefix Grafana", "$TaskPrefix InfluxDB") {
            if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { $found = $true; Remove-OwnedTask $name $legacyHomes }
        }
        if ($found -or $Local) {
            Stop-ProcessesUnder $legacyHomes
            foreach ($rule in @(Get-NetFirewallRule -DisplayName "$TaskPrefix Grafana (TCP *)" -ErrorAction SilentlyContinue | ForEach-Object { $_.DisplayName } | Select-Object -Unique)) {
                Remove-OwnedFirewallRule $rule @(Join-Path $LocalInstallRoot 'grafana')
            }
            Remove-OwnedPortFilter
            if (-not $KeepFiles) {
                Remove-Folder (Join-Path $LocalInstallRoot 'influxdb') @($LocalInstallRoot) 'local InfluxDB program files'
                Remove-Folder (Join-Path $LocalInstallRoot 'grafana') @($LocalInstallRoot) 'local Grafana program files'
                if ($RemoveData) { Remove-LocalData $DataRoot $null; Complete-Uninstall $null $DataRoot $null }
                elseif (Test-Path -LiteralPath $DataRoot) { Info "Kept $DataRoot (collected data, Grafana settings). Re-run with -RemoveData to delete it." }
            }
        }
        if (-not $found -and -not $Local) { Write-Host 'No wintelefluxana installation found on this PC.' }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    $failed = $true
}
if ($failed) { exit 1 }
