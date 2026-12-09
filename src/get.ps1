<#
.SYNOPSIS
Downloads, verifies and starts wintelefluxana with one line, in an elevated PowerShell:

    irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1 | iex

With installer options (any of install.ps1's):

    & ([scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))) -Local -GrafanaAnonymous

.DESCRIPTION
The release build writes its version and the SHA-256 of its ZIP into the get.ps1 it publishes. So
get.ps1 from a release installs exactly that release's ZIP, checked against that hash.

The ZIP is extracted to C:\Program Files\wintelefluxana\setup, which only administrators can change,
replacing an earlier copy there. Then install.ps1 (or uninstall.ps1 with -Uninstall) runs in a new
Windows PowerShell process with the options given here, in this window. The setup folder stays, so
.\install.ps1 -Upgrade, the scripts and the uninstaller remain available.

This file never calls exit: piped into iex it runs in your own window.

.PARAMETER Uninstall
Runs uninstall.ps1 of the downloaded release instead of install.ps1. The setup folder is removed afterwards when that succeeds.

.PARAMETER DownloadOnly
Download, verify and extract; run nothing. Needs no administrator rights when -Destination is writable.

.PARAMETER Version
Another release than this get.ps1's own, for example 1.1.2. It is checked against that release's published .sha256.
#>
& {
    [CmdletBinding()]
    param(
        [switch]$Uninstall,
        [switch]$DownloadOnly,
        [string]$Version,
        [string]$Destination = (Join-Path $env:ProgramFiles 'wintelefluxana\setup'),
        [string]$BaseUrl,                     # tests: a folder with the release files instead of GitHub
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$InstallerArguments
    )
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $ownVersion = ''     # written by tools/Build-Release.ps1
    $ownSha256 = ''      # written by tools/Build-Release.ps1
    $repoUrl = 'https://github.com/Berman510/wintelefluxana'

    if (-not $Version) { $Version = $ownVersion }
    if (-not $Version) { throw 'This get.ps1 is the repository copy and has no version: pass -Version, or use the one published with a release.' }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "-Version '$Version' is not MAJOR.MINOR.PATCH." }
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin -and -not $DownloadOnly) {
        throw 'Run this in an elevated PowerShell: right-click PowerShell (or Terminal) > Run as administrator, then paste the same line again. Installing a Windows service needs it.'
    }
    # Windows PowerShell 5.1 on older Windows may not offer TLS 1.2 by default (GitHub requires it).
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $base = if ($BaseUrl) { $BaseUrl.TrimEnd('/') } else { "$repoUrl/releases/download/v$Version" }
    $zipName = "wintelefluxana-$Version.zip"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('wtf-get-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $stage = $null
    try {
        Write-Host "Downloading wintelefluxana $Version" -ForegroundColor Cyan
        $zip = Join-Path $tmp $zipName
        # file:// (tests, offline mirrors): PowerShell 7's Invoke-WebRequest only does http(s).
        $fetch = { param($u, $out) $uri = [uri]$u; if ($uri.IsFile) { Copy-Item -LiteralPath $uri.LocalPath -Destination $out } else { Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $out } }
        & $fetch "$base/$zipName" $zip
        $want = if ($Version -eq $ownVersion -and $ownSha256) { $ownSha256 } else {
            & $fetch "$base/$zipName.sha256" "$zip.sha256"
            ([IO.File]::ReadAllText("$zip.sha256").Trim() -split '\s+')[0]
        }
        $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        if ($got -ne $want) { throw "Checksum mismatch for ${zipName}: got $got, expected $want. Nothing was installed; try again later." }
        Write-Host "    SHA-256 verified ($($got.ToLower()))"
        Unblock-File -LiteralPath $zip

        # Extract next to the destination (same volume), then swap it in.
        $parent = Split-Path -Parent $Destination
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        $stage = "$Destination.new-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        Expand-Archive -LiteralPath $zip -DestinationPath $stage
        $new = Join-Path $stage 'wintelefluxana'
        if (-not (Test-Path -LiteralPath (Join-Path $new 'install.ps1'))) { throw "$zipName does not contain wintelefluxana\install.ps1." }
        if (Test-Path -LiteralPath $Destination) {
            # Only an earlier copy of ours is replaced, and never through a link.
            $old = Get-Item -LiteralPath $Destination -Force
            $ours = (Test-Path -LiteralPath (Join-Path $Destination 'install.ps1')) -and (Test-Path -LiteralPath (Join-Path $Destination 'VERSION'))
            $links = @(Get-ChildItem -LiteralPath $Destination -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue)
            if (($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $links.Count -or -not $ours) {
                throw "$Destination exists but is not an earlier wintelefluxana setup folder (or contains links); nothing was changed. Pass -Destination with another folder."
            }
            Remove-Item -LiteralPath $Destination -Recurse -Force
        }
        Move-Item -LiteralPath $new -Destination $Destination
        Write-Host "    Extracted to $Destination"
        if ($DownloadOnly) { Write-Host "Ready: cd '$Destination', then .\install.ps1" -ForegroundColor Green; return }

        # Rebuild the options as PowerShell source: names as given, every value single-quoted, and
        # -Switch:$false (which arrives as '-Switch:' and 'False') as a real boolean.
        $parts = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $InstallerArguments.Count; $i++) {
            $a = $InstallerArguments[$i]
            if ($a -match '^-[A-Za-z][A-Za-z0-9]*:$' -and $i + 1 -lt $InstallerArguments.Count) {
                $v = $InstallerArguments[++$i]
                $parts.Add($a + $(if ($v -in 'True', 'False') { "`$$($v.ToLower())" } else { "'" + $v.Replace("'", "''") + "'" }))
            } elseif ($a -match '^-[A-Za-z][A-Za-z0-9]*$') { $parts.Add($a) }
            else { $parts.Add("'" + $a.Replace("'", "''") + "'") }
        }
        $entry = Join-Path $Destination $(if ($Uninstall) { 'uninstall.ps1' } else { 'install.ps1' })
        $cmd = "Set-Location -LiteralPath '$($Destination.Replace("'", "''"))'; & '$($entry.Replace("'", "''"))' $($parts -join ' '); exit `$LASTEXITCODE"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
        $code = $LASTEXITCODE
        if ($Uninstall -and $code -eq 0) {
            Remove-Item -LiteralPath $Destination -Recurse -Force -ErrorAction SilentlyContinue
            $p = Split-Path -Parent $Destination
            if ((Test-Path -LiteralPath $p) -and -not @(Get-ChildItem -LiteralPath $p -Force).Count) { Remove-Item -LiteralPath $p -Force }
        } elseif ($code) {
            Write-Warning "$(Split-Path -Leaf $entry) exited with code $code. The files are in $Destination (cd there to run it again)."
        } else {
            Write-Host "The installer and its scripts are in $Destination (e.g. .\install.ps1 -Upgrade, .\uninstall.ps1)." -ForegroundColor DarkGray
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
    }
} @args
