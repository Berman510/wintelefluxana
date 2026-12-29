<#
.SYNOPSIS
Builds a setup folder for testing 2.0 by hand on a PC: the setup files, the app and the collector, all unsigned.

.DESCRIPTION
Builds the app (tools/Build-App.ps1) and the collector (tools/Build-Collector.ps1 -SingleFile, the form a release has),
and puts them with the setup files (tools/Build-Release.ps1) into output\test-<version>\. That folder is what a release's
ZIP holds in its wintelefluxana folder, plus DEVELOPMENT-BUILD.txt, which says what it is. Start it with

    output\test-<version>\app\wintelefluxana.exe setup

It is a development build: neither pinned nor signed. The setup window asks once before it installs these programs;
install.ps1 takes them only with -AllowUntrustedApp and -AllowUntrustedCollector. Never publish it.

This script installs nothing. It replaces an earlier test folder of its own, and no other. The version is src\VERSION, so
a test build of a coming version still carries the last number: DEVELOPMENT-BUILD.txt names the commit.

-NoSmoke skips the test runs of the two programs. When run as administrator, the collector's test needs a temporary folder
in %ProgramData% for a moment.

.EXAMPLE
.\tools\New-TestPackage.ps1
.\tools\New-TestPackage.ps1 -NoSmoke
#>
[CmdletBinding()]
param(
    [string]$OutDir,                # the folder that gets test-<version>; default: output
    [string]$AppPackage,            # an app package folder built before; default: built now
    [string]$CollectorPackage,      # the same for the collector
    [switch]$NoSmoke
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
if (-not $OutDir) { $OutDir = Join-Path $repo 'output' }
$OutDir = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir))
$source = Get-BuildSource
$marker = 'DEVELOPMENT-BUILD.txt'
$target = Join-Path $OutDir "test-$($source.Version)"
# Before the long part: only an earlier test folder is replaced.
if ((Test-Path -LiteralPath $target) -and -not (Test-Path -LiteralPath (Join-Path $target $marker) -PathType Leaf)) { throw "$target exists and is not a test folder of this script (no $marker): move it away, or pass -OutDir." }

$name = "$($source.Version)-$($source.Commit)"
if (-not $AppPackage) {
    & (Join-Path $PSScriptRoot 'Build-App.ps1') -OutDir (Join-Path $OutDir 'app') -NoSmoke:$NoSmoke
    $AppPackage = Join-Path $OutDir "app\wtf-app-$name\package"
}
if (-not $CollectorPackage) {
    & (Join-Path $PSScriptRoot 'Build-Collector.ps1') -OutDir (Join-Path $OutDir 'collector') -SingleFile -NoSmoke:$NoSmoke
    $CollectorPackage = Join-Path $OutDir "collector\wtf-collector-single-$name\package"
}

$work = Join-Path $OutDir ('test-build-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    & (Join-Path $PSScriptRoot 'Build-Release.ps1') -OutDir $work -TestBuild -AppDir $AppPackage -CollectorDir $CollectorPackage
    $new = Join-Path $work "wintelefluxana-$($source.Version)"
    $dirty = @(& git -C $repo status --porcelain --untracked-files=no).Count
    $text = @"
DEVELOPMENT BUILD - for testing only, not a release of wintelefluxana.

Version:  $($source.Version) (the last release's number until the next one is set), commit $($source.Commit)$(if ($dirty) { ' with uncommitted changes' })
Built:    $([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm')) UTC

app\wintelefluxana.exe and collector\Wtf.Collector.exe are not signed. Windows may warn about them, and shows an unknown
publisher when it asks for administrator rights. Setup asks before it installs them.

Start it:           app\wintelefluxana.exe setup
Without a window:   install.ps1 with -AllowUntrustedApp and, with -SensorSource, -AllowUntrustedCollector
Go back:            uninstall.ps1, then install a release (docs\installation.md, "Going back to an older version")
"@
    [IO.File]::WriteAllText((Join-Path $new $marker), ($text -replace "`r?`n", "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $false))
    if (Test-Path -LiteralPath $target) {
        # Renamed first: a folder with a running program in it cannot be, and is then still whole.
        try { [IO.Directory]::Move($target, (Join-Path $work 'previous')) } catch { throw "$target is in use (a setup window or console may be open there): close it and run this again. $($_.Exception.Message)" }
    }
    [IO.Directory]::Move($new, $target)
} finally { if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force } }

Write-Host ''
Write-Host "Test folder (unsigned development build, commit $($source.Commit)$(if ($dirty) { ' with uncommitted changes' })): $target" -ForegroundColor Green
Write-Host "Start it:  & '$(Join-Path $target 'app\wintelefluxana.exe')' setup"
