<#
.SYNOPSIS
Exports diagnostics for the tray: the installed Export-Diagnostics.ps1, run elevated so it can read the collector's
InfluxDB credentials.

.DESCRIPTION
The tray starts it through the normal UAC prompt after checking that only administrators can change this folder.
Its only input from the user session is one validated request (start and end in UTC, the kind of export, the
privacy mode, and a request id: base64 JSON from ConvertTo-TrayExportRequest). Export-Diagnostics.ps1 comes from
the setup folder named in tray.json next to this script, and runs only if administrators alone can change it.

Nothing is written in the user's profile by this elevated process. The export is made, checked and kept in the
admin-only %ProgramData%\wintelefluxana\diagnostics; this script then lets the tray's own account (and only it,
checked by SID) read that one ZIP and the outcome record diagnostics\tray\<request id>.json. The tray, not
elevated, copies the ZIP to its own %LOCALAPPDATA%\wintelefluxana\exports and checks its SHA-256.

The window shows the progress and closes by itself when the export worked; on a failure it stays open until Enter.

.EXAMPLE
.\Invoke-TrayExport.ps1 -Request <base64>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateLength(1, 1024)][string]$Request,
    [ValidatePattern('^(S-1-5-21-\d+(-\d+)+)?$')][string]$User         # the account whose tray asked (the tray for every user)
)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Invoke-TrayExport.ps1 needs administrator rights (the tray asks through UAC).'
}
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force
try { $host.UI.RawUI.WindowTitle = 'wintelefluxana: export diagnostics' } catch { Write-Verbose "$_" }

$outcome = $null; $trayUser = $null
function Get-StoreProblem([string]$Dir) {
    # The outcome record goes only into a folder of the protected store that passes the same checks as the store itself.
    if (-not [IO.Directory]::Exists($Dir)) { return "$Dir is missing" }
    $link = Find-ReparsePointInPath -Path $Dir
    if ($link) { return "$link is a link or junction" }
    $bad = @(Find-ServiceTrustProblem -Path $Dir -Ancestors)
    if ($bad.Count) { return "$($bad[0].Path) can be changed by non-administrators ($($bad[0].Problem))" }
    $null
}
function Enable-Outcome([string]$DataRoot, [string]$Id, [string]$User) {
    $dir = Join-Path $DataRoot 'diagnostics\tray'
    if (Get-StoreProblem $dir) { return }
    $script:trayUser = $User; $script:outcome = Join-Path $dir "$Id.json"
}
function Write-Outcome([bool]$Ok, [string]$Message, [string]$Path, [string]$Sha256, [string]$Privacy) {
    # Only into the protected store, only once the store passed its checks, readable by the tray's account alone.
    if (-not $script:outcome -or -not $script:trayUser) { return }
    try {
        $body = [ordered]@{ action = 'Export'; ok = $Ok; message = $Message; path = $Path; sha256 = $Sha256; privacy = $Privacy; at = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json
        $sec = New-AdminOnlySecurity
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $script:trayUser), 'Read', 'Allow')))
        Write-AtomicBytes -Path $script:outcome -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($body)) -Security $sec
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
    foreach ($f in $export, (Join-Path $tray.SetupDir 'scripts\Diagnostics.psm1'), (Join-Path $tray.SetupDir 'scripts\DiagnosticsCsv.cs')) {
        if (-not (Test-Path -LiteralPath $f)) { throw "$f is missing: upgrade wintelefluxana." }
    }
    if (-not $tray.StatusFile) { throw 'tray.json names no status file.' }
    $dataRoot = Split-Path -Parent (Split-Path -Parent $tray.StatusFile)
    $manifest = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $dataRoot)
    if (-not $manifest) { throw 'No wintelefluxana installation is recorded.' }

    # ---- only for the tray's own account: it is the one that may read the result
    $tu = Get-TrayAccount -Settings $manifest.settings -Requester $User
    if ($me.User.Value -ne $tu) {
        throw ('The prompt was approved by a different account than the tray''s. ' +
            'Run scripts\Export-Diagnostics.ps1 from an elevated PowerShell in that account instead.')
    }
    Enable-Outcome $dataRoot $req.id $tu         # when a store from an earlier export is there: failures are recorded too
    $privacy = if ($req.privacy -eq 'full') { 'Full' } else { 'Shareable' }
    $r = & $export -Start ([datetime]::Parse($req.start, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)) `
        -End ([datetime]::Parse($req.end, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)) `
        -Privacy $privacy -Label $req.label -DataRoot $dataRoot
    $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Path'] -and $_.PSObject.Properties['Sha256'] })[-1]
    Enable-Outcome $dataRoot $req.id $tu
    if (-not $script:outcome) { throw 'The diagnostics folder failed its check after the export.' }
    $exports = [IO.Path]::GetFullPath((Join-Path $dataRoot 'diagnostics\exports'))
    if (-not $r -or [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($r.Path)) -ne $exports -or [IO.Path]::GetExtension($r.Path) -ne '.zip') { throw 'The export did not end in the diagnostics folder.' }
    $why = Get-StoreProblem $exports
    if ($why) { throw "The diagnostics folder is not protected: $why." }
    # The tray's account may read this one ZIP (by its full path; the folders stay closed to it).
    $acl = Get-Acl -LiteralPath $r.Path
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $tu), 'Read', 'Allow')))
    Set-Acl -LiteralPath $r.Path -AclObject $acl
    $msg = "Saved ($([math]::Max(0.1, [math]::Round($r.Bytes / 1MB, 1))) MB, $($privacy.ToLowerInvariant()))"
    $notes = @()
    if (@($r.Truncated).Count) { $notes += "cut short by a limit: $(@($r.Truncated) -join ', ')" }
    if (@($r.Failed).Count) { $notes += "not exported: $(@($r.Failed) -join ', ')" }
    if ($r.ReportFailed) { $notes += 'no incident report' }
    if ($notes.Count) { $msg += "; $($notes -join '; '); see README.txt in it" }
    Write-Outcome $true $msg $r.Path $r.Sha256 $privacy.ToLowerInvariant()
    Write-Host ''
    Write-Host $msg -ForegroundColor Green
    for ($i = 5; $i -gt 0; $i--) { Write-Host -NoNewline "`rThis window closes in $i s. "; Start-Sleep -Seconds 1 }
    exit 0
} catch {
    $m = $_.Exception.Message
    Write-Outcome $false $m $null $null $null
    Write-Host ''
    Write-Host "The export did not complete: $m" -ForegroundColor Red
    Write-Host 'Nothing was saved. Press Enter to close this window.'
    try { [void](Read-Host) } catch { Write-Verbose "$_" }
    exit 1
}
