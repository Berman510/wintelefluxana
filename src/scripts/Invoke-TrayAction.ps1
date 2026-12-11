<#
.SYNOPSIS
Runs one of the setup folder's scripts for the tray (elevated, in its own window), then closes the window
when it worked.

.DESCRIPTION
The tray starts Settings... (install.ps1 -ChangeSettings) and Rescan hardware... (rescan-hardware.ps1)
through this script. When the script finishes, its window:
  - closes by itself 15 seconds after the script succeeds (exit code 0); any key closes it sooner;
  - stays open until Enter is pressed when the script failed (a non-zero exit code or an error), or
    when it ended with something to read and do (exit code 3, e.g. which files to import), so
    nothing that needs reading disappears.

.EXAMPLE
.\scripts\Invoke-TrayAction.ps1 -Script rescan-hardware.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('install.ps1', 'rescan-hardware.ps1')][string]$Script,
    [ValidateRange(0, 600)][int]$CloseAfter = 15,
    [Parameter(ValueFromRemainingArguments)][string[]]$Arguments = @()
)
$path = Join-Path (Split-Path -Parent $PSScriptRoot) $Script
# The arguments as named parameters ("-Name value", or "-Switch" alone): splatting the plain strings would
# pass "-Name" on as a value.
$named = @{}; $positional = @()
for ($i = 0; $i -lt $Arguments.Count; $i++) {
    $a = $Arguments[$i]
    if ($a -match '^-([A-Za-z][A-Za-z0-9]*)(:(.*))?$') {
        if ($Matches[2]) { $named[$Matches[1]] = $Matches[3] }
        elseif ($i + 1 -lt $Arguments.Count -and $Arguments[$i + 1] -notmatch '^-[A-Za-z]') { $named[$Matches[1]] = $Arguments[$i + 1]; $i++ }
        else { $named[$Matches[1]] = $true }
    } else { $positional += $a }
}
$code = 1
try {
    & $path @positional @named
    $code = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
} catch {
    Write-Host ''
    Write-Host ($_ | Out-String).Trim() -ForegroundColor Red
    $code = 1
}
Write-Host ''
switch ($code) {
    0 {
        Write-Host "Done. This window closes in $CloseAfter seconds (press any key to close it now)." -ForegroundColor Green
        $until = (Get-Date).AddSeconds($CloseAfter)
        try {
            while ((Get-Date) -lt $until) {
                if ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true); break }
                Start-Sleep -Milliseconds 200
            }
        } catch { Start-Sleep -Seconds $CloseAfter }      # no console input to read (redirected): wait the time out
    }
    3 { Write-Host 'Done; see above for what to do next. Press Enter to close this window.' -ForegroundColor Yellow; $null = Read-Host }
    default { Write-Host "That did not finish (exit code $code): see above. Press Enter to close this window." -ForegroundColor Red; $null = Read-Host }
}
exit $code
