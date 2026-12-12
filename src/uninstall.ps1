<#
.SYNOPSIS
Removes what wintelefluxana installed on this PC, using the install manifest
(C:\ProgramData\wintelefluxana\install-manifest.json) to know exactly what that is.

.DESCRIPTION
Always removed: the wintelefluxana Telegraf service, its program folder, its config (which holds the
InfluxDB credentials), logs and backups, the tray and the installer copy it uses.

Each optional part the install added is listed and either removed or kept:
  Frame capture        the PresentMon copy in wintelefluxana's folder      removed  (-KeepFrameCapture)
  Local InfluxDB and   the programs, logon tasks and firewall rule         removed  (-KeepLocalStack:
    Grafana            (-Local installs)                                             they keep running)
  Local history        their data: InfluxDB history, Grafana settings      kept     (-RemoveData)
  Reports              incident reports, diagnostics exports, raw          removed  (-KeepReports)
                       benchmark captures
  HWiNFO               only if wintelefluxana's installer installed it     kept     (-RemoveHWiNFO:
                       (through WinGet)                                              its uninstaller opens)
Anything that was on the PC before the install (HWiNFO, PresentMon, an InfluxDB or Grafana) is never
listed. Data in a remote InfluxDB/Grafana is never touched.

What is kept of wintelefluxana's own parts (local InfluxDB/Grafana, frame capture, history, reports) is
recorded in C:\ProgramData\wintelefluxana\kept-components.json: running the uninstaller again offers to
remove it, and installing again takes it over.

Never removed: anything not recorded. A service is only removed if it still runs the recorded program;
every folder is checked (no drive roots or system folders, and it must sit inside the recorded
install/data root) before it is deleted.

Installs made before the manifest existed (service "telegraf" in C:\Program Files\Telegraf) are
removed only when their telegraf.conf carries the wintelefluxana header.

Exit codes: 0 done | 1 error (including a requested HWiNFO removal that did not happen) | 2 not elevated.

.EXAMPLE
.\uninstall.ps1                               # the defaults above
.\uninstall.ps1 -RemoveData                   # also the local history
.\uninstall.ps1 -KeepLocalStack               # keep the local InfluxDB and Grafana running, with their data
.\uninstall.ps1 -KeepReports -RemoveHWiNFO    # keep reports; also remove the HWiNFO the installer added
.\uninstall.ps1 -WhatIf                       # show what would be removed
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$RemoveData,                      # also the local history (InfluxDB data, Grafana settings and dashboards)
    [switch]$KeepLocalStack,                  # keep the local InfluxDB and Grafana (running, with their data)
    [switch]$KeepFrameCapture,                # keep the PresentMon copy used for frame capture
    [switch]$KeepReports,                     # keep incident reports, diagnostics exports and raw benchmark captures
    [switch]$RemoveHWiNFO,                    # also remove HWiNFO, if wintelefluxana's installer installed it
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [switch]$KeepFiles,                       # remove services/tasks only; leave program and data folders
    [switch]$Local,                           # accepted for compatibility (the manifest says whether a local stack exists)
    [string]$LocalInstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$TaskPrefix = 'wintelefluxana',   # pre-manifest -Local installs only
    [switch]$Interactive                      # always show the menu (shown anyway when run without flags in a console)
)
$ErrorActionPreference = 'Stop'
$wi = $WhatIfPreference; $WhatIfPreference = $false     # module loading would otherwise print -WhatIf noise
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Common.psm1') -Force      # first: it corrects the module path (started from PowerShell 7)
Import-Module CimCmdlets -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Tui.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\Uninstall.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts\HWiNFO.Setup.psm1') -Force
$WhatIfPreference = $wi

$manifestPath = Get-WtfManifestPath -DataRoot $DataRoot
$keptPath = Get-KeptRecordPath -DataRoot $DataRoot
$m = $null; $kept = $null
try {
    $m = Read-WtfManifest -Path $manifestPath
    if (-not $m) { $kept = Read-KeptRecord -Path $keptPath }
} catch { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
$hwEntries = @(if ($m -and $m.settings -and $m.settings.PSObject.Properties['hwinfoInstalled'] -and $m.settings.hwinfoInstalled) { Get-HwinfoUninstallEntry })
$components = @(Get-UninstallComponent -Manifest $m -Kept $kept -HwinfoEntries $hwEntries)

# ---- choices: flags first; the menu (with -Interactive, or when run without any flag from a console) starts from them
$choices = @{}
foreach ($f in @(@('KeepFrameCapture', 'frameCapture', $true), @('KeepLocalStack', 'localStack', $true), @('KeepReports', 'reports', $true),
                 @('RemoveData', 'localData', $false), @('RemoveHWiNFO', 'hwinfo', $false))) {
    if ($PSBoundParameters.ContainsKey($f[0])) {
        $on = [bool]$PSBoundParameters[$f[0]]
        $choices[$f[1]] = $(if ($on -eq $f[2]) { 'keep' } else { 'remove' })
    }
}
if ($Interactive -or ($PSBoundParameters.Count -eq 0 -and (Test-TuiAvailable))) {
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
            if ($null -eq $pick) { Write-Host 'Cancelled: nothing was changed.'; exit 0 }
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
        'Cancel' { Write-Host 'Cancelled: nothing was changed.'; exit 0 }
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
    if ($binary -and $s.PathName -notlike "*$binary*") { Write-Warning "Service '$name' no longer runs $binary ($($s.PathName)); left untouched."; return }
    if ($PSCmdlet.ShouldProcess("service '$name'", 'Stop and remove')) {
        if ($s.State -ne 'Stopped') { Stop-Service -Name $name -Force }
        $null = Invoke-Native 'sc.exe' @('delete', $name) "Removing service $name"
        Info "Removed service '$name'"
    }
}
function Remove-OwnedTask([string]$name) {
    if ((Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess("scheduled task '$name'", 'Stop and remove')) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Info "Removed scheduled task '$name'"
    }
}
function Remove-OwnedFirewallRule([string]$name) {
    Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | ForEach-Object {
        if ($PSCmdlet.ShouldProcess("firewall rule '$name'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Info "Removed firewall rule '$name'" }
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
    if ($PSCmdlet.ShouldProcess($path, "Delete folder ($what)")) { Remove-SafePath -Path $path -Under $under; Info "Deleted $path" }
}
function Get-Component([string]$id) { $components | Where-Object Id -eq $id | Select-Object -First 1 }
function Remove-OptionalPart([string]$installRoot, [string]$dataRoot) {
    <# The optional components chosen for removal, except the local history and HWiNFO (done last). #>
    $ls = Get-Component 'localStack'
    if ($ls -and $choice['localStack'] -eq 'remove') {
        foreach ($t in $ls.Tasks) { Remove-OwnedTask $t }
        Stop-ProcessesUnder $ls.Folders      # Grafana plugins run as separate processes
        if (-not $WhatIfPreference) { Start-Sleep -Seconds 2 }
        foreach ($r in $ls.FirewallRules) { Remove-OwnedFirewallRule $r }
        if (-not $KeepFiles) { foreach ($f in $ls.Folders) { Remove-Folder $f @($installRoot) "local $(Split-Path -Leaf $f) program files" } }
    }
    if ($KeepFiles) { return }
    $fc = Get-Component 'frameCapture'
    if ($fc -and $choice['frameCapture'] -eq 'remove') { foreach ($f in $fc.Folders) { Remove-Folder $f @($installRoot) 'frame capture (PresentMon copy)' } }
    $rep = Get-Component 'reports'
    if ($rep -and $choice['reports'] -eq 'remove') { foreach ($f in $rep.Folders) { Remove-Folder $f @($dataRoot) "reports ($(Split-Path -Leaf $f))" } }
}
function Complete-OptionalPart([string]$installRoot, [string]$dataRoot, [string]$version) {
    <# The local history, the record of what is kept, and the empty folders. #>
    $ld = Get-Component 'localData'
    $rec = New-KeptRecord -Components $components -Choice $choice -InstallRoot $installRoot -DataRoot $dataRoot -Version $version
    if ($ld -and $choice['localData'] -eq 'remove') {
        if ($rec) { foreach ($f in $ld.Folders) { Remove-Folder $f @($dataRoot) "local history ($(Split-Path -Leaf $f))" } }
        else { Remove-Folder $dataRoot $null 'all local data (InfluxDB history, Grafana settings)' }
    } elseif (-not $ld -and $RemoveData -and -not $rec) { Remove-Folder $dataRoot $null 'all local data' }
    if ($rec) {
        if ($PSCmdlet.ShouldProcess($keptPath, 'Record what is kept')) {
            Write-RestrictedFile -Path $keptPath -Content ($rec | ConvertTo-Json -Depth 5)
            Info "Kept: $((@($components | Where-Object { $rec.kept -contains $_.Id }) | ForEach-Object { $_.Label }) -join ', ') (recorded in $keptPath; run the uninstaller again to remove them)"
        }
    } elseif ((Test-Path -LiteralPath $keptPath) -and $PSCmdlet.ShouldProcess($keptPath, 'Delete the record of kept parts')) { Remove-Item -LiteralPath $keptPath -Force }
    foreach ($root in $installRoot, $dataRoot) {
        if ($root -and (Test-Path -LiteralPath $root) -and -not (Get-ChildItem -LiteralPath $root -Force)) { Remove-Folder $root $null 'empty folder' }
    }
    if (-not $rec -and -not $WhatIfPreference -and $dataRoot -and (Test-Path -LiteralPath $dataRoot)) {
        $left = @(Get-ChildItem -LiteralPath $dataRoot -Force | ForEach-Object { $_.Name })
        Info "Left $dataRoot in place: it still holds $(($left | Select-Object -First 5) -join ', '). Delete it yourself if you no longer need it."
    }
}
function Remove-HwinfoIfChosen {
    $hw = Get-Component 'hwinfo'
    if (-not $hw -or $choice['hwinfo'] -ne 'remove') { return $true }
    if (-not $PSCmdlet.ShouldProcess("HWiNFO ($($hw.Hwinfo.installLocation))", 'Uninstall through WinGet (its uninstaller opens)')) { return $true }
    $r = Uninstall-HwinfoPackage
    if ($r.Ok) { Info $r.Message; return $true }
    Write-Host "  $($r.Message)" -ForegroundColor Yellow
    $false
}

$failed = $false
try {
    if ($m) {
        Write-Host "Removing wintelefluxana $($m.version) ($($m.mode) install, recorded $($m.installedAt))" -ForegroundColor Cyan
        foreach ($c in $components) { Info "$(if ($choice[$c.Id] -eq 'keep') { 'Keep  ' } else { 'Remove' })  $($c.Label): $($c.Description)" }
        $installRoot = $m.paths.installRoot; $dataRoot = $m.paths.dataRoot
        $stackTasks = @(if (Get-Component 'localStack') { (Get-Component 'localStack').Tasks })
        foreach ($s in @($m.services)) { Remove-OwnedService $s.name $s.binary }
        foreach ($t in @($m.scheduledTasks) | Where-Object { $_ -and $_ -notin $stackTasks }) { Remove-OwnedTask $t }
        if ($m.paths.trayDir -and $PSCmdlet.ShouldProcess('the tray (every signed-in user)', 'Stop')) { Stop-TrayProcess -TrayDir $m.paths.trayDir }
        Remove-OptionalPart $installRoot $dataRoot
        if (-not $KeepFiles) {
            Remove-Folder $m.paths.installDir @($installRoot) 'Telegraf program files' -Kind InstallDir
            Remove-Folder $m.paths.trayDir @($installRoot) 'tray program files'
            # The installer copy the tray runs (Settings); get.ps1 -Uninstall deletes it itself when this runs from it.
            $setupDir = Join-Path $installRoot 'setup'
            if ([IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') -ne $setupDir) { Remove-Folder $setupDir @($installRoot) 'installer copy for the tray' }
            foreach ($l in @(Get-ChildItem -LiteralPath $installRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^setup\.(new|old)-[0-9a-f]{8}$' })) {
                Remove-Folder $l.FullName @($installRoot) 'setup folder left by an unfinished upgrade'
            }
            Remove-Folder $m.paths.statusDir @($dataRoot) 'collector status for the tray'
            # The Telegraf data folder holds the InfluxDB credentials (config + backups): always removed.
            Remove-Folder $m.paths.dataDir @($dataRoot) 'Telegraf config with credentials, logs, backups' -Kind DataDir
            if ($PSCmdlet.ShouldProcess($manifestPath, 'Delete install manifest')) {
                # The manifest, the copy kept by the last upgrade, the record of an unfinished install, the install's Grafana token.
                foreach ($p in $manifestPath, "$manifestPath.previous", (Join-Path $DataRoot 'install-transaction.json'), (Join-Path $DataRoot 'grafana-token.json')) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
            }
            Complete-OptionalPart $installRoot $dataRoot "$($m.version)"
        }
        if (-not (Remove-HwinfoIfChosen)) { $failed = $true }
    } elseif ($kept) {
        # ---- what an earlier uninstall kept
        Write-Host "Removing what the uninstall of wintelefluxana $($kept.version) kept on $($kept.keptAt)" -ForegroundColor Cyan
        if (-not $components.Count) { Info 'None of it is still there.' }
        foreach ($c in $components) { Info "$(if ($choice[$c.Id] -eq 'keep') { 'Keep  ' } else { 'Remove' })  $($c.Label): $($c.Description)" }
        Remove-OptionalPart "$($kept.installRoot)" "$($kept.dataRoot)"
        if (-not $KeepFiles) { Complete-OptionalPart "$($kept.installRoot)" "$($kept.dataRoot)" "$($kept.version)" }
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
        foreach ($name in "$TaskPrefix Grafana", "$TaskPrefix InfluxDB") {
            if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { $found = $true; Remove-OwnedTask $name }
        }
        if ($found -or $Local) {
            Stop-ProcessesUnder @((Join-Path $LocalInstallRoot 'influxdb'), (Join-Path $LocalInstallRoot 'grafana'))
            Get-NetFirewallRule -DisplayName "$TaskPrefix Grafana (TCP *)" -ErrorAction SilentlyContinue | ForEach-Object {
                if ($PSCmdlet.ShouldProcess("firewall rule '$($_.DisplayName)'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Info "Removed firewall rule '$($_.DisplayName)'" }
            }
            if (-not $KeepFiles) {
                Remove-Folder (Join-Path $LocalInstallRoot 'influxdb') @($LocalInstallRoot) 'local InfluxDB program files'
                Remove-Folder (Join-Path $LocalInstallRoot 'grafana') @($LocalInstallRoot) 'local Grafana program files'
                if ($RemoveData) { Remove-Folder $DataRoot $null 'all local data' }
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
