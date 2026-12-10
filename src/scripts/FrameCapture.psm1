# Exact frame capture for benchmarks: Intel PresentMon's console app (MIT, signed by Intel).
#
# Optional (install.ps1 -FrameCapture, or the wizard; off by default). The installer keeps one copy
# in an admin-only folder (<install root>\presentmon\PresentMon.exe): Start-Benchmark.ps1, run
# elevated by the tray or from an elevated PowerShell, captures with it. A copy that is already on
# this PC (WinGet's Intel.PresentMon.Console, or one on PATH) is used instead of downloading, but
# only if it carries Intel's valid signature; it is copied into that folder, because the elevated
# benchmark must never run a program that a non-administrator can replace.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')

$script:Publisher = 'Intel Corporation'
# The console app's file names: PresentMon-<version>-x64.exe on GitHub, presentmon.exe as WinGet's command.
$script:NamePattern = '^PresentMon(-\d+(\.\d+)*-x64)?\.exe$'

function Get-FrameCaptureDirectory {
    <# The admin-only folder of the installed copy, next to the Telegraf folder. #>
    param([Parameter(Mandatory)][string]$InstallRoot)
    Join-Path $InstallRoot 'presentmon'
}

function Test-PresentMonConsole {
    <#
    True for Intel's PresentMon console app: its file name, at most 16 MB (the GUI application is a
    different, much larger install), and a valid Authenticode signature by Intel. Never runs the file.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $f = Get-Item -LiteralPath $Path
    if ($f.Name -notmatch $script:NamePattern -or $f.Length -gt 16MB) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
    [bool]($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match [regex]::Escape($script:Publisher))
}

function Find-PresentMonConsole {
    <#
    The PresentMon console app already on this PC: the installed copy first, then WinGet's package
    (machine and user installs), then PATH. Returns the first that passes Test-PresentMonConsole as
    @{ Path; Source = 'installed' | 'existing' }, or $null.
    -Candidate replaces the places searched (tests).
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [string[]]$Candidate)
    $own = Join-Path (Get-FrameCaptureDirectory -InstallRoot $InstallRoot) 'PresentMon.exe'
    if (Test-PresentMonConsole -Path $own) { return [pscustomobject]@{ Path = $own; Source = 'installed' } }
    $paths = if ($PSBoundParameters.ContainsKey('Candidate')) { $Candidate } else {
        $pkgRoots = @((Join-Path $env:ProgramFiles 'WinGet\Packages'), (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'))
        @(foreach ($r in $pkgRoots) {
            if (Test-Path -LiteralPath $r) {
                Get-ChildItem -LiteralPath $r -Directory -Filter 'Intel.PresentMon.Console_*' -ErrorAction SilentlyContinue |
                    ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Filter 'PresentMon*.exe' -ErrorAction SilentlyContinue } |
                    Sort-Object LastWriteTime -Descending | ForEach-Object FullName
            }
        }) + @(Get-Command -Name 'presentmon*.exe' -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object Source)
    }
    foreach ($p in $paths) {
        if (-not $p) { continue }
        # WinGet's command is a link: check and copy the file it points to.
        $item = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType -and $item.Target) {
            $t = @($item.Target)[0]
            $p = if ([IO.Path]::IsPathRooted($t)) { $t } else { Join-Path (Split-Path -Parent $item.FullName) $t }
        }
        if (Test-PresentMonConsole -Path $p) { return [pscustomobject]@{ Path = [IO.Path]::GetFullPath($p); Source = 'existing' } }
    }
    $null
}

function Install-PresentMonConsole {
    <#
    Puts the console app in the admin-only folder as PresentMon.exe: from -SourcePath (a copy found on
    this PC, checked again here), or else the pinned download (SHA-256 and Intel's signature verified
    by Save-WtfDependency) through -DownloadDirectory. Returns @{ Path; Version; From }.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [string]$SourcePath, [string]$DownloadDirectory)
    if ($SourcePath) {
        if (-not (Test-PresentMonConsole -Path $SourcePath)) { throw "$SourcePath is not Intel's signed PresentMon console app." }
        $src = $SourcePath; $ver = $null; $from = $SourcePath
    } else {
        if (-not $DownloadDirectory) { throw 'Install-PresentMonConsole needs -SourcePath or -DownloadDirectory.' }
        $d = Save-WtfDependency -Name 'presentmon' -Directory $DownloadDirectory
        $src = $d.Executable; $ver = $d.Version; $from = 'download'
    }
    $dir = Get-FrameCaptureDirectory -InstallRoot $InstallRoot
    $why = New-ProtectedInstallDirectory -Path $dir -Repair
    if ($why) { throw "Cannot prepare ${dir}: $why" }
    $dest = Join-Path $dir 'PresentMon.exe'
    if ([IO.Path]::GetFullPath($src) -ne [IO.Path]::GetFullPath($dest)) { Copy-Item -LiteralPath $src -Destination $dest -Force }
    Protect-ServiceFile -Path $dest
    if (-not (Test-PresentMonConsole -Path $dest)) { throw "The copy at $dest failed the signature check." }
    [pscustomobject]@{ Path = $dest; Version = $ver; From = $from }
}

Export-ModuleMember -Function Get-FrameCaptureDirectory, Test-PresentMonConsole, Find-PresentMonConsole, Install-PresentMonConsole
