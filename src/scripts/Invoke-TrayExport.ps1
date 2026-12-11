<#
.SYNOPSIS
Exports diagnostics for the tray: the installed Export-Diagnostics.ps1, run elevated so it can read
the collector's InfluxDB credentials.

.DESCRIPTION
The tray starts it through the normal UAC prompt after checking that only administrators can change
this folder. Its only input from the user session is one validated request (start and end in UTC,
the kind of export, whether to redact: base64 JSON from ConvertTo-TrayExportRequest).
Export-Diagnostics.ps1 comes from the setup folder named in tray.json next to this script, and runs
only if administrators alone can change that folder.

The ZIP is saved in the user's %LOCALAPPDATA%\wintelefluxana\exports, so the account approving the
prompt must be the tray's own account. A different administrator account is refused: run
Export-Diagnostics.ps1 from an elevated PowerShell instead.

The window shows the progress and closes by itself when the export worked; the outcome goes to
tray-export.json next to the exports folder, for the tray to show and to open the folder.

.EXAMPLE
.\Invoke-TrayExport.ps1 -Request <base64>
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateLength(1, 1024)][string]$Request)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Invoke-TrayExport.ps1 needs administrator rights (the tray asks through UAC).'
}
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force
$host.UI.RawUI.WindowTitle = 'wintelefluxana: export diagnostics'

$appDir = Join-Path $env:LOCALAPPDATA 'wintelefluxana'
$outDir = Join-Path $appDir 'exports'
$resultFile = Join-Path $appDir 'tray-export.json'
function Write-Outcome([bool]$Ok, [string]$Message, [string]$Path) {
    try {
        [void][IO.Directory]::CreateDirectory($appDir)
        Write-Utf8File -Path $resultFile -Content (([ordered]@{ action = 'Export'; ok = $Ok; message = $Message; path = $Path; at = [DateTime]::UtcNow.ToString('o') }) | ConvertTo-Json)
    } catch { Write-Warning "Could not record the outcome for the tray: $_" }
}

try {
    $req = ConvertFrom-TrayExportRequest -Encoded $Request
    # ---- where things are, all from admin-only places
    $tray = Read-TraySettings -Path (Join-Path $PSScriptRoot 'tray.json')
    if (-not $tray.SetupDir) { throw 'tray.json names no setup folder.' }
    $why = Find-TrayPathProblem -Path $tray.SetupDir
    if ($why) { throw "The setup folder is not protected: $why." }
    $export = Join-Path $tray.SetupDir 'scripts\Export-Diagnostics.ps1'
    foreach ($f in $export, (Join-Path $tray.SetupDir 'scripts\Diagnostics.psm1')) { if (-not (Test-Path -LiteralPath $f)) { throw "$f is missing: upgrade wintelefluxana." } }
    $manifest = if ($tray.StatusFile) { Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot (Split-Path -Parent (Split-Path -Parent $tray.StatusFile))) } else { $null }
    if (-not $manifest) { throw 'No wintelefluxana installation is recorded.' }

    # ---- only for the tray's own account: the export goes to its profile
    $trayUser = "$($manifest.settings.trayUser)"
    if (-not $trayUser) { throw 'The install records no tray user.' }
    if ($me.User.Value -ne $trayUser) {
        throw ('Exports from the tray are saved in the tray user''s own profile, but the prompt was approved by a different account. ' +
            'Run scripts\Export-Diagnostics.ps1 from an elevated PowerShell in that account instead.')
    }
    # No link may redirect what this elevated process writes in the user's profile.
    foreach ($c in @($appDir, $outDir)) {
        if ([IO.Directory]::Exists($c) -and ([IO.File]::GetAttributes($c) -band [IO.FileAttributes]::ReparsePoint)) { throw "$c is a link or junction." }
    }

    $start = [datetime]::Parse($req.start, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $end = [datetime]::Parse($req.end, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    Write-Host "Exporting $($start.ToLocalTime().ToString('ddd yyyy-MM-dd HH:mm')) to $($end.ToLocalTime().ToString('ddd yyyy-MM-dd HH:mm')) (local time)$(if ($req.redact) { ', redacted' })."
    Write-Host 'This takes a minute or a few, depending on the window and on InfluxDB. Collection goes on meanwhile.'
    Write-Host ''
    $r = & $export -Start $start -End $end -OutDir $outDir -Redact:$req.redact -Label $req.label
    $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Path'] })[-1]
    $msg = "Saved $(Split-Path -Leaf $r.Path) ($([math]::Max(0.1, [math]::Round($r.Bytes / 1MB, 1))) MB)"
    $notes = @()
    if (@($r.RowLimitReached).Count) { $notes += "row limit reached for $(@($r.RowLimitReached) -join ', ')" }
    if (@($r.Failed).Count) { $notes += "not exported: $(@($r.Failed) -join ', ')" }
    if ($r.ReportFailed) { $notes += 'no incident report' }
    if ($notes.Count) { $msg += " ($($notes -join '; '); see README.txt in it)" }
    Write-Outcome $true $msg $r.Path
    Write-Host ''
    Write-Host $msg -ForegroundColor Green
    for ($i = 5; $i -gt 0; $i--) { Write-Host -NoNewline "`rThis window closes in $i s. "; Start-Sleep -Seconds 1 }
    exit 0
} catch {
    $m = $_.Exception.Message
    Write-Outcome $false $m $null
    Write-Host ''
    Write-Host "The export did not complete: $m" -ForegroundColor Red
    Write-Host 'Press Enter to close this window.'
    try { [void](Read-Host) } catch { Write-Verbose "$_" }
    exit 1
}
