<#
.SYNOPSIS
Runs the README's quick-start block exactly as written, in a new empty folder, then checks the
result: the extracted folder has install.ps1, reports the expected version, and generates a
config and dashboard offline.

.DESCRIPTION
Only the first line ($url = ...) is replaced when -BaseUrl is given: CI points it at the freshly
built release (file:///...) before publishing; after publishing, the release workflow runs it
against the real "latest" URL. Everything else runs unchanged, in a separate Windows PowerShell
process like a user's.

.EXAMPLE
.\tests\Test-QuickStart.ps1 -BaseUrl ([uri](Resolve-Path dist).Path).AbsoluteUri -ExpectVersion 1.2.0
.\tests\Test-QuickStart.ps1                       # the real latest release on GitHub
#>
[CmdletBinding()]
param([string]$BaseUrl, [string]$ExpectVersion)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$readme = [IO.File]::ReadAllText((Join-Path $repo 'README.md'))
$m = [regex]::Match($readme, '(?s)<!-- quickstart:begin[^>]*-->\s*```powershell\r?\n(.*?)```\s*<!-- quickstart:end -->')
if (-not $m.Success) { throw 'No quickstart block (<!-- quickstart:begin --> ... <!-- quickstart:end -->) in README.md.' }
$lines = @($m.Groups[1].Value -split '\r?\n' | ForEach-Object { $_ -replace '^   ', '' } | Where-Object { $_.Trim() })
if ($lines[0] -notmatch '^\$url = ') { throw 'The quickstart block must start with the $url line.' }
if ($BaseUrl) { $lines[0] = "`$url = '$($BaseUrl.TrimEnd('/'))'" }

$work = Join-Path ([IO.Path]::GetTempPath()) ('wtf-qs-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $script = Join-Path $work 'quickstart.ps1'
    # The block, then what a user does next: the checks run in the folder the block ends in.
    $check = @'
if (-not (Test-Path .\install.ps1)) { throw "install.ps1 is not in the folder the quick start ends in ($PWD)." }
Import-Module .\scripts\Wtf.Common.psm1
"VERSION=$(Get-WtfVersion)"
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -GenerateOnly -NonInteractive -InfluxUrl http://192.0.2.10:8086 -InfluxVersion 1 -Username telegraf -ProfilePath .\examples\hardware-profile.json -OutputDir .\output | Out-Null
if ($LASTEXITCODE) { throw "install.ps1 -GenerateOnly exited with $LASTEXITCODE" }
if (-not (Test-Path .\output\telegraf.conf) -or -not (Test-Path .\output\dashboard.json)) { throw 'Offline generation wrote no config/dashboard.' }
'OK'
'@
    [IO.File]::WriteAllText($script, (($lines -join "`r`n") + "`r`n" + $check.Replace("`r`n", "`n").Replace("`n", "`r`n")), (New-Object Text.UTF8Encoding $true))
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Set-Location -LiteralPath '$work'; & '$script'; exit `$(if (`$?) { 0 } else { 1 })" 2>&1 | Out-String
    $code = $LASTEXITCODE
    Write-Host $out.Trim()
    if ($code -ne 0 -or $out -notmatch '(?m)^OK\s*$') { throw "Quick start failed (exit $code)." }
    if ($ExpectVersion -and $out -notmatch "VERSION=$([regex]::Escape($ExpectVersion))") { throw "The downloaded package does not report version $ExpectVersion." }
    Write-Host 'Quick start passed: README commands download, verify, extract and run the package.'

    # The one-liner: the README's get.ps1 URL (or the built one), fetched as irm does, run with
    # -DownloadOnly (installing needs an elevated, interactive session).
    $o = [regex]::Match($readme, '(?s)<!-- oneliner:begin[^>]*-->\s*```powershell\r?\n\s*irm (\S+) \| iex')
    if (-not $o.Success) { throw 'No one-liner block (<!-- oneliner:begin --> irm <url> | iex <!-- oneliner:end -->) in README.md.' }
    $getUrl = if ($BaseUrl) { "$($BaseUrl.TrimEnd('/'))/get.ps1" } else { $o.Groups[1].Value }
    $dest = Join-Path $work 'setup'
    $fetch = if ($getUrl -like 'file:*') { "[IO.File]::ReadAllText(([uri]'$getUrl').LocalPath)" } else { "Invoke-RestMethod '$getUrl'" }
    $run = "`$src = $fetch; if (`$src[0] -eq [char]0xFEFF) { throw 'get.ps1 starts with a BOM: iex would fail.' }; & ([scriptblock]::Create(`$src)) -DownloadOnly -Destination '$dest'$(if ($BaseUrl) { " -BaseUrl '$BaseUrl'" }); 'VERSION=' + [IO.File]::ReadAllText('$dest\VERSION').Trim()"
    $out2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $run 2>&1 | Out-String
    Write-Host $out2.Trim()
    if ($LASTEXITCODE -or $out2 -notmatch 'VERSION=\d+\.\d+\.\d+' -or -not (Test-Path -LiteralPath (Join-Path $dest 'install.ps1'))) { throw 'One-line install (get.ps1 -DownloadOnly) failed.' }
    if ($ExpectVersion -and $out2 -notmatch "VERSION=$([regex]::Escape($ExpectVersion))") { throw "get.ps1 extracted another version than $ExpectVersion." }
    Write-Host 'One-liner passed: get.ps1 downloads, verifies and extracts the release.'
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
