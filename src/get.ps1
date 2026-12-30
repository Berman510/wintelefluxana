<#
.SYNOPSIS
Downloads, verifies and starts wintelefluxana with one line, in an elevated PowerShell:

    irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1 | iex

With installer options (any of install.ps1's):

    & ([scriptblock]::Create((irm https://github.com/Berman510/wintelefluxana/releases/latest/download/get.ps1))) -Local -GrafanaAnonymous

.DESCRIPTION
The release build writes its version and the SHA-256 of its ZIP into the get.ps1 it publishes. So
get.ps1 from a release installs exactly that release's ZIP, checked against that hash.

The ZIP is hashed and extracted from one open handle that nothing else can write to meanwhile, so
the bytes extracted are the bytes checked. It is extracted to C:\Program Files\wintelefluxana\setup:
before anything runs elevated, the folder above it must be changeable only by administrators and
no folder on the way may be a link or junction, and the extracted files are checked the same way.
An earlier copy there is replaced only if it is one of ours with no links in it; it is moved aside
first and put back if the new one cannot be moved in. Then install.ps1 (or uninstall.ps1 with
-Uninstall) runs in a new Windows PowerShell process (from the Windows folder, not from PATH) with
the options given here, in this window. Without options, a release that has the app (2.0) opens its
setup window instead. The setup folder stays, so .\install.ps1 -Upgrade, the
scripts and the uninstaller remain available.

This file does not verify the release's build attestation: see docs/security.md to check a
download before running it. It never calls exit: piped into iex it runs in your own window.

.PARAMETER Uninstall
Runs uninstall.ps1 of the downloaded release instead of install.ps1. The setup folder is removed afterwards when the
install is gone (not after a cancelled uninstall, -WhatIf or -KeepFiles).

.PARAMETER DownloadOnly
Download, verify and extract; run nothing. Needs no administrator rights when -Destination is writable.

.PARAMETER Version
Another release than this get.ps1's own, for example 1.1.2. It is checked against that release's published .sha256.
Not one older than what is installed: uninstall first to go back.

.NOTES
On a PC where wintelefluxana was installed as a Windows Installer package, only -DownloadOnly to a folder of your own
works. Everything else stops before anything is downloaded.
#>
& {
    # No positional binding: a mistyped option (--Usernaame) must not become -Version or -Destination.
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [switch]$Uninstall,
        [switch]$DownloadOnly,
        [string]$Version,
        [string]$Destination = (Join-Path $env:ProgramFiles 'wintelefluxana\setup'),
        [string]$BaseUrl,                     # tests: a folder with the release files instead of GitHub
        [Parameter(ValueFromRemainingArguments = $true)][object[]]$InstallerArguments      # objects: a SecureString or credential stays one
    )
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $ownVersion = ''     # written by tools/Build-Release.ps1
    $ownSha256 = ''      # written by tools/Build-Release.ps1
    $repoUrl = 'https://github.com/Berman510/wintelefluxana'

    if (-not $Version) { $Version = $ownVersion }
    if (-not $Version) { throw 'This get.ps1 is the repository copy and has no version: pass -Version, or use the one published with a release.' }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "-Version '$Version' is not MAJOR.MINOR.PATCH." }
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin -and -not $DownloadOnly) {
        throw 'Run this in an elevated PowerShell: right-click PowerShell (or Terminal) > Run as administrator, then paste the same line again. Installing a Windows service needs it.'
    }

    # ---- what is installed already: refused before anything is downloaded or changed. The same rules as install.ps1
    # (Get-WtfPackage and Get-InstallConflict in scripts/Wtf.Common.psm1), written out here: nothing to import yet.
    $dataFolder = Join-Path $env:ProgramData 'wintelefluxana'
    $setupFolder = Join-Path $env:ProgramFiles 'wintelefluxana\setup'
    $packageHive = 'LocalMachine'
    $packageKey = 'SOFTWARE\wintelefluxana\Package'
    $Destination = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    $package = $null; $packageVersion = ''
    $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$packageHive, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $hive.OpenSubKey($packageKey)
        if ($key) {
            try {
                $named = "$($key.GetValue('InstallFolder', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames))"
                # A record without its folder (a package removed by hand) does not block an install.
                if ($named -match '^[A-Za-z]:\\[^\\]' -and $named.Substring(2) -notmatch '[:*?"<>|%]' -and [IO.File]::Exists((Join-Path $named 'install.ps1'))) {
                    $package = [IO.Path]::GetFullPath($named).TrimEnd('\'); $packageVersion = "$($key.GetValue('Version', ''))"
                }
            } finally { $key.Dispose() }
        }
    } finally { $hive.Dispose() }
    $manifestFile = Join-Path $dataFolder 'install-manifest.json'
    # Not readable without administrator rights: then there is no version to compare (only -DownloadOnly gets this far).
    $manifest = if (Test-Path -LiteralPath $manifestFile) { try { [IO.File]::ReadAllText($manifestFile) | ConvertFrom-Json } catch { $null } } else { $null }
    if ($manifest -and $manifest.product -eq 'wintelefluxana' -and $manifest.paths.installRoot) { $setupFolder = Join-Path ([IO.Path]::GetFullPath("$($manifest.paths.installRoot)").TrimEnd('\')) 'setup' }
    # -DownloadOnly only matters here when it would replace the installer an install uses.
    $touchesInstall = -not $DownloadOnly -or $Destination -ieq $setupFolder
    if ($package) {
        $is = "wintelefluxana $packageVersion is installed on this PC as a Windows Installer package, in $package. Nothing was downloaded or changed."
        if ($Uninstall) { throw "$is Remove it in Settings > Apps > Installed apps." }
        if ("$Destination\".StartsWith("$package\", [StringComparison]::OrdinalIgnoreCase)) { throw "$is That folder belongs to the package: pass -Destination with another one." }
        if ($touchesInstall) { throw "$is For a newer version, get its package: $repoUrl/releases$(if ($DownloadOnly) { ' (or pass -Destination with another folder)' })" }
    }
    if ($manifest -and $touchesInstall -and "$($manifest.version)" -match '^\d+\.\d+\.\d+$' -and [version]$Version -lt [version]"$($manifest.version)") {
        $is = "wintelefluxana $($manifest.version) is installed, and this is the older $Version. Nothing was downloaded or changed."
        if ($Uninstall) { throw "$is Uninstall with the installed version's own $(Join-Path $setupFolder 'uninstall.ps1'), or with -Version $($manifest.version)." }
        throw "$is To go back to $Version, uninstall first (the local history is kept), then install $Version.$(if ($DownloadOnly) { ' To only download it, pass -Destination with another folder.' })"
    }

    # Windows PowerShell 5.1 on older Windows may not offer TLS 1.2 by default (GitHub requires it).
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # ---- small, standalone versions of the installer's path checks (nothing is installed yet to import)
    # Who may change what runs elevated: SYSTEM, Administrators, TrustedInstaller. Not this user's own
    # account: its processes that are not elevated could change it too.
    $adminSids = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    # Only rights that change something (Modify also contains the read bits). 0x50000000: generic all/write.
    $writeRights = [int][Security.AccessControl.FileSystemRights]'CreateFiles, AppendData, WriteExtendedAttributes, WriteAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x50000000
    $replaceRights = [int][Security.AccessControl.FileSystemRights]'Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x10000000
    $adminsSid = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $isLink = { param([string]$p) ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) -ne 0 }
    $exists = { param([string]$p) [IO.File]::Exists($p) -or [IO.Directory]::Exists($p) }
    # The first existing component of $p (itself or a folder above it, below the drive root) that is a link or junction.
    $linkIn = { param([string]$p)
        $p = [IO.Path]::GetFullPath($p).TrimEnd('\')
        while ($p -and $p.Length -gt 3) { if ((& $exists $p) -and (& $isLink $p)) { return $p }; $p = [IO.Path]::GetDirectoryName($p) }
    }
    # A reason why someone other than an administrator could change $p ($Rights), or nothing.
    $aclProblem = { param([string]$p, $Rights)
        $above = $Rights -eq $replaceRights      # entries for new children do not matter there, and a drive's root cannot be deleted or renamed
        if ($above -and [IO.Path]::GetPathRoot($p) -ieq $p) { $Rights = $Rights -band -bnot 0x10000 }
        $acl = Get-Acl -LiteralPath $p
        $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $adminSids) { return "$p is owned by $($acl.Owner)" }
        foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($r.AccessControlType -ne 'Allow' -or ($above -and ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly))) { continue }
            if ($r.IdentityReference.Value -in $adminSids -or $r.IdentityReference.Value -eq 'S-1-3-0') { continue }   # CREATOR OWNER: new children only
            if (([int]$r.FileSystemRights -band $Rights) -ne 0) {
                $who = try { $r.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { $r.IdentityReference.Value }
                return "$p can be changed by $who ($($r.FileSystemRights))"
            }
        }
    }
    # Deletes a folder tree without entering a link or junction (links are removed as links).
    $removeTree = { param([string]$d)
        foreach ($e in [IO.Directory]::GetFileSystemEntries($d)) {
            $a = [IO.File]::GetAttributes($e)
            if ($a -band [IO.FileAttributes]::ReparsePoint) { if ($a -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($e, $false) } else { [IO.File]::Delete($e) } }
            elseif ($a -band [IO.FileAttributes]::Directory) { & $removeTree $e }
            else { if ($a -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($e, ($a -band -bnot [IO.FileAttributes]::ReadOnly)) }; [IO.File]::Delete($e) }
        }
        [IO.Directory]::Delete($d, $false)
    }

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

        # Where it goes: no links on the way; if it will run elevated, only administrators can change the folder above it.
        $link = & $linkIn $Destination
        if ($link) { throw "$link is a link or junction; nothing was changed. Pass -Destination with another folder." }
        $parent = Split-Path -Parent $Destination
        if (-not (& $exists $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        if (-not $DownloadOnly) {
            # A folder this elevated user created (now or by an earlier run) can be owned by their own
            # account, depending on Windows policy: hand it to Administrators, then check its access list.
            $pa = Get-Acl -LiteralPath $parent
            if ($pa.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq $me.User.Value) { $pa.SetOwner($adminsSid); Set-Acl -LiteralPath $parent -AclObject $pa }
            $why = & $aclProblem $parent $writeRights
            $a = Split-Path -Parent $parent
            while (-not $why -and $a) { if (& $exists $a) { $why = & $aclProblem $a $replaceRights }; $next = Split-Path -Parent $a; if ($next -eq $a) { break }; $a = $next }
            if ($why) { throw "Not installing into ${Destination}: $why. Code run as administrator must be changeable only by administrators. Use the default folder, or one under C:\Program Files." }
        }

        # Hash and extract from the same handle, which nobody can write to meanwhile: the bytes checked are the bytes extracted.
        $fs = [IO.File]::Open($zip, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $got = -join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
            if ($got -ne "$want".ToLower()) { throw "Checksum mismatch for ${zipName}: got $got, expected $("$want".ToLower()). Nothing was installed; try again later." }
            Write-Host "    SHA-256 verified ($got)"
            $fs.Position = 0
            Add-Type -AssemblyName System.IO.Compression
            # Extract next to the destination (same volume, same protection), then swap it in.
            $stage = "$Destination.new-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
            [void][IO.Directory]::CreateDirectory($stage)
            $root = [IO.Path]::GetFullPath($stage).TrimEnd('\') + '\'
            $za = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Read, $true)
            try {
                foreach ($e in $za.Entries) {
                    $target = [IO.Path]::GetFullPath((Join-Path $root $e.FullName))
                    if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "$zipName has an entry outside its folder ($($e.FullName)); nothing was installed." }
                    if (-not $e.Name) { [void][IO.Directory]::CreateDirectory($target); continue }
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                    $in = $e.Open()
                    try { $out = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None); try { $in.CopyTo($out) } finally { $out.Dispose() } } finally { $in.Dispose() }
                }
                if (-not $DownloadOnly) {
                    # Owned by Administrators, not by this user (who would own them under some Windows policies).
                    foreach ($x in @(Get-ChildItem -LiteralPath $stage -Recurse -Force) + @(Get-Item -LiteralPath $stage -Force)) {
                        $s = Get-Acl -LiteralPath $x.FullName; $s.SetOwner($adminsSid); Set-Acl -LiteralPath $x.FullName -AclObject $s
                    }
                }
            } finally { $za.Dispose() }
        } finally { $fs.Dispose() }
        $new = Join-Path $stage 'wintelefluxana'
        if (-not (Test-Path -LiteralPath (Join-Path $new 'install.ps1'))) { throw "$zipName does not contain wintelefluxana\install.ps1." }

        if (& $exists $Destination) {
            # Only an earlier copy of ours is replaced, and never through a link. It is moved aside, not
            # deleted, until the new one is in place.
            $ours = (Test-Path -LiteralPath (Join-Path $Destination 'install.ps1')) -and (Test-Path -LiteralPath (Join-Path $Destination 'VERSION'))
            $links = @(Get-ChildItem -LiteralPath $Destination -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue)
            if ((& $isLink $Destination) -or $links.Count -or -not $ours) {
                throw "$Destination exists but is not an earlier wintelefluxana setup folder (or contains links); nothing was changed. Pass -Destination with another folder."
            }
            $previous = "$Destination.old-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
            try { [IO.Directory]::Move($Destination, $previous) }
            catch { throw "Could not move the earlier setup folder $Destination aside; nothing was changed. A program that runs from it, such as an open wintelefluxana setup window, may have it open: close it and try again. $($_.Exception.Message)" }
            try { [IO.Directory]::Move($new, $Destination) }
            catch { [IO.Directory]::Move($previous, $Destination); throw "Could not put the new setup folder in place; the previous one is unchanged. $($_.Exception.Message)" }
            try { & $removeTree $previous } catch { Write-Warning "The previous setup folder could not be removed: $previous ($($_.Exception.Message))" }
        } else {
            [IO.Directory]::Move($new, $Destination)
        }
        Write-Host "    Extracted to $Destination"
        if ($DownloadOnly) { Write-Host "Ready: cd '$Destination', then .\install.ps1" -ForegroundColor Green; return }

        # What is about to run as administrator: no links, and only administrators can change any of it.
        $todo = New-Object System.Collections.Generic.Stack[string]; $todo.Push($Destination)
        while ($todo.Count) {
            $p = $todo.Pop()
            if (& $isLink $p) { throw "Not running the installer: $p is a link or junction." }
            $why = & $aclProblem $p $writeRights
            if ($why) { throw "Not running the installer: $why." }
            if ([IO.Directory]::Exists($p)) { foreach ($c in [IO.Directory]::GetFileSystemEntries($p)) { $todo.Push($c) } }
        }

        # Every option name must be one of the script's own parameters (or a unique start of one, as
        # PowerShell allows), checked before it runs: a typo stops here with its name and the closest
        # match, instead of failing inside the installer or being taken as a value.
        $entryName = $(if ($Uninstall) { 'uninstall.ps1' } else { 'install.ps1' })
        $known = @([Management.Automation.Language.Parser]::ParseFile((Join-Path $Destination $entryName), [ref]$null, [ref]$null).ParamBlock.Parameters |
            ForEach-Object { $_.Name.VariablePath.UserPath })
        $known += 'Verbose', 'Debug', 'ErrorAction', 'WarningAction', 'InformationAction', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutVariable', 'OutBuffer', 'PipelineVariable', 'WhatIf', 'Confirm'
        $distance = { param([string]$a, [string]$b)
            $a = $a.ToLowerInvariant(); $b = $b.ToLowerInvariant()
            $prev = 0..$b.Length
            for ($i = 1; $i -le $a.Length; $i++) {
                $cur = @($i) + @(0) * $b.Length
                for ($j = 1; $j -le $b.Length; $j++) { $cur[$j] = [math]::Min([math]::Min($cur[$j - 1] + 1, $prev[$j] + 1), $prev[$j - 1] + [int]($a[$i - 1] -ne $b[$j - 1])) }
                $prev = $cur
            }
            $prev[$b.Length]
        }
        foreach ($a in $InstallerArguments) {
            if ($a -isnot [string] -or $a -notmatch '^-{1,}([A-Za-z][A-Za-z0-9]*):?$') { continue }
            $n = $Matches[1]; $dashes = $a -match '^--'
            if (-not $dashes -and @($known | Where-Object { $_ -like "$n*" }).Count) { continue }
            $best = $known | Sort-Object { & $distance $n $_ } | Select-Object -First 1
            $hint = if ((& $distance $n $best) -le [math]::Max(2, [math]::Floor($n.Length / 3))) { " Did you mean -${best}?" } else { '' }
            throw "Unknown option '$a' for $entryName$(if ($dashes) { ' (options start with one dash)' }).$hint Nothing was installed. Its options: Get-Help '$(Join-Path $Destination $entryName)' -Detailed"
        }

        # Rebuild the options as PowerShell source: names as given, every value single-quoted, and
        # -Switch:$false (which arrives as '-Switch:' and 'False') as a real boolean. A SecureString (-Password,
        # -GrafanaToken) or a credential cannot cross to another process as text: it goes encrypted with DPAPI for
        # this Windows account (ConvertFrom-SecureString), and the installer's process, the same account, decrypts it.
        $literal = {
            param($v)
            if ($v -is [securestring]) { return "(ConvertTo-SecureString '$(ConvertFrom-SecureString $v)')" }
            if ($v -is [pscredential]) { return "(New-Object pscredential '$($v.UserName.Replace("'", "''"))', (ConvertTo-SecureString '$(ConvertFrom-SecureString $v.Password)'))" }
            if ($v -is [bool] -or "$v" -in 'True', 'False') { return "`$$("$v".ToLower())" }
            "'" + "$v".Replace("'", "''") + "'"
        }
        $parts = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $InstallerArguments.Count; $i++) {
            $a = $InstallerArguments[$i]
            if ($a -is [string] -and $a -match '^-[A-Za-z][A-Za-z0-9]*:$' -and $i + 1 -lt $InstallerArguments.Count) { $parts.Add($a + (& $literal $InstallerArguments[++$i])) }
            elseif ($a -is [string] -and $a -match '^-[A-Za-z][A-Za-z0-9]*$') { $parts.Add($a) }
            elseif ($a -is [securestring] -or $a -is [pscredential]) { $parts.Add((& $literal $a)) }
            else { $parts.Add("'" + "$a".Replace("'", "''") + "'") }
        }
        $entry = Join-Path $Destination $(if ($Uninstall) { 'uninstall.ps1' } else { 'install.ps1' })
        # An error before the script runs (an option it cannot take) ends with exit code 1, not 0.
        $cmd = "trap { Write-Host (`$_ | Out-String) -ForegroundColor Red; exit 1 }; `$ErrorActionPreference = 'Stop'; Set-Location -LiteralPath '$($Destination.Replace("'", "''"))'; & '$($entry.Replace("'", "''"))' $($parts -join ' '); exit `$LASTEXITCODE"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        # Nothing chosen, and somebody at the screen: the setup window of a release that has the app asks the questions.
        # Its files came in the checked ZIP and were checked above like the installer's.
        $app = Join-Path $Destination 'app\wintelefluxana.exe'; $window = $null
        if (-not $Uninstall -and -not $InstallerArguments.Count -and [Environment]::UserInteractive -and [IO.File]::Exists($app)) {
            try { $window = Start-Process -FilePath $app -ArgumentList 'setup' -WorkingDirectory ([Environment]::GetFolderPath('System')) -PassThru }
            catch { Write-Warning "The setup window did not open ($($_.Exception.Message)): setup asks its questions here instead." }
        }
        if ($window) {
            Write-Host 'Setup goes on in its own window.' -ForegroundColor Green
            # Not Start-Process -Wait: that also waits for HWiNFO, or anything else setup starts and leaves running.
            $null = $window.Handle; $window.WaitForExit()
            $code = $window.ExitCode; $global:LASTEXITCODE = $code; $entry = $app
        } else {
            # Windows PowerShell from the Windows folder (not whatever powershell.exe PATH finds first).
            $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
            & $winPs -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
            $code = $LASTEXITCODE
        }
        if ($Uninstall -and $code -eq 3) {
            Write-Host "Cancelled: nothing was removed. The uninstaller is in $Destination." -ForegroundColor DarkGray
        } elseif ($Uninstall -and $code -eq 0 -and (Test-Path -LiteralPath $manifestFile)) {
            # -WhatIf (also chosen in the menu) or -KeepFiles: the install is still there, and so is its installer.
            Write-Host "The installer and its scripts are still in $Destination." -ForegroundColor DarkGray
        } elseif ($Uninstall -and $code -eq 0) {
            if (-not (& $isLink $Destination)) { try { & $removeTree $Destination } catch { Write-Warning "Could not remove ${Destination}: $($_.Exception.Message)" } }
            $p = Split-Path -Parent $Destination
            if ((Test-Path -LiteralPath $p) -and -not (& $isLink $p) -and -not @(Get-ChildItem -LiteralPath $p -Force).Count) { [IO.Directory]::Delete($p, $false) }
        } elseif ($code) {
            Write-Warning "$(Split-Path -Leaf $entry) exited with code $code. The files are in $Destination (cd there to run it again)."
        } else {
            Write-Host "The installer and its scripts are in $Destination (e.g. .\install.ps1 -Upgrade, .\uninstall.ps1)." -ForegroundColor DarkGray
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { try { & $removeTree $tmp } catch { Write-Verbose "Temporary folder left: $tmp" } }
        if ($stage -and (Test-Path -LiteralPath $stage)) { try { & $removeTree $stage } catch { Write-Verbose "Staging folder left: $stage" } }
    }
} @args
