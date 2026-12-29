# The 2.0 program packages, collector and app (-Kind): what tools/Build-Collector.ps1, tools/Build-App.ps1 (build)
# and tools/Complete-SignedCollector.ps1 (after signing) share, and the checks on a signed single-file build. Reads
# files; signs nothing. Whether a package may be installed is decided by Confirm-CollectorPackage, and what each kind
# is called by Get-ProgramKind (both src/scripts/Wtf.Common.psm1).
Set-StrictMode -Version 2
$script:Src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
Import-Module (Join-Path $script:Src 'scripts\Wtf.Common.psm1')

function Get-BuildSource {
    <# What a package built from this checkout is called: Version (-Version, or src\VERSION) and Commit ('unknown' without git). #>
    param([string]$Version)
    if (-not $Version) { $Version = [IO.File]::ReadAllText((Join-Path $script:Src 'VERSION')).Trim() }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "The version must be semver MAJOR.MINOR.PATCH, got '$Version'" }
    $commit = 'unknown'
    try {
        $gitCommit = (& git -C $script:Src rev-parse --short HEAD 2>$null | Select-Object -First 1)
        if ($gitCommit) { $commit = "$gitCommit".Trim() }
    } catch {
        # No git (an export, not a checkout): the package still builds; its commit stays unknown.
        Write-Verbose "git is unavailable ($($_.Exception.Message)); the package builds with commit 'unknown'."
    }
    [pscustomobject]@{ Version = $Version; Commit = $commit }
}

function Get-SingleFileOption {
    <# The publish options of a single-file package. Each is .NET's default today; said here because signed trust and
    the unmodified libraries rest on them: nothing is trimmed, precompiled, compressed or unpacked to a folder. #>
    '-p:PublishSingleFile=true', '-p:IncludeNativeLibrariesForSelfExtract=false', '-p:IncludeAllContentForSelfExtract=false'
    '-p:EnableCompressionInSingleFile=false', '-p:PublishTrimmed=false', '-p:PublishReadyToRun=false', '-p:DebugType=embedded'
}

function Get-PublishedPackageProblem {
    <#
    Whether a publish left a package that may be made ($null when it may): its executable and the licences of what it
    contains; and, for a single file, no other program or configuration file next to the executable (the package's own
    manifest, once it is written, is neither).
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][ValidateSet('collector', 'app')][string]$Kind, [switch]$SingleFile)
    $k = Get-ProgramKind -Kind $Kind
    if (-not (Test-Path -LiteralPath (Join-Path $Package $k.Executable))) { return "publish produced no $($k.Executable)" }
    foreach ($f in 'THIRD-PARTY-NOTICES.txt', 'licenses\MPL-2.0.txt', 'licenses\dotnet-LICENSE.txt', 'licenses\dotnet-THIRD-PARTY-NOTICES.txt') {
        if (-not (Test-Path -LiteralPath (Join-Path $Package $f))) { return "publish produced no $f (the package must carry the licenses of what it contains)" }
    }
    if (-not $SingleFile) { return $null }
    $loose = @(Get-ChildItem -LiteralPath $Package -Recurse -File | Where-Object { $_.Extension -ne '.txt' -and $_.Name -notin $k.Executable, $k.Manifest } | ForEach-Object Name)
    if ($loose.Count) { return "single-file publish left files next to the executable: $($loose -join ', ')" }
    $null
}

$script:Latin1 = [Text.Encoding]::GetEncoding(28591)      # one character per byte: fast searches in large files
$script:BundleMarker = [byte[]](0x8b, 0x12, 0x02, 0xb9, 0x6a, 0x61, 0x20, 0x38, 0x72, 0x7b, 0x93, 0x02, 0x14, 0xd7, 0xa0, 0x32,
    0x13, 0xf5, 0xb9, 0xe6, 0xef, 0xae, 0x33, 0x18, 0xee, 0x3b, 0x2d, 0xce, 0x24, 0xb3, 0x6a, 0xae)

function Write-CollectorManifest {
    <#
    Writes the package's manifest (the install contract) for the files in -Package as they are now, so
    it is always written last: signing changes the executable. Returns the number of files listed.
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$Runtime, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = Get-ProgramKind -Kind $Kind
    $root = [IO.Path]::GetFullPath($Package).TrimEnd('\')
    $target = Join-Path $root $k.Manifest
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File | ForEach-Object {
        [pscustomobject]@{
            path   = $_.FullName.Substring($root.Length + 1).Replace('\', '/')
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower()
            bytes  = $_.Length
        }
    } | Sort-Object path)
    if ($files.Count -lt 2) { throw "The package holds only $($files.Count) file(s)" }
    # Fixed text, sorted entries. Paths use / separators and are simple names, so no JSON escaping is
    # needed; the manifest is written with LF and no BOM.
    $m = New-Object System.Collections.Generic.List[string]
    $m.Add('{')
    $m.Add('  "schemaVersion": 1,')
    $m.Add(('  "name": "{0}",' -f $k.Name))
    $m.Add(('  "version": "{0}",' -f $Version))
    $m.Add(('  "commit": "{0}",' -f $Commit))
    $m.Add(('  "builtUtc": "{0}",' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')))
    $m.Add(('  "runtime": "{0}",' -f $Runtime))
    $m.Add(('  "executable": "{0}",' -f $k.Executable))
    $m.Add('  "files": [')
    for ($i = 0; $i -lt $files.Count; $i++) {
        $comma = if ($i -lt $files.Count - 1) { ',' } else { '' }
        $m.Add(('    {{ "path": "{0}", "sha256": "{1}", "bytes": {2} }}{3}' -f $files[$i].path, $files[$i].sha256, $files[$i].bytes, $comma))
    }
    $m.Add('  ]')
    $m.Add('}')
    [IO.File]::WriteAllText($target, ($m -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
    $files.Count
}

function Invoke-CollectorSmokeTest {
    <#
    Runs the packaged collector the way Telegraf will (execd, signal = "STDIN", one newline per gather)
    and throws unless it exits 0 with one health line per gather and only its own measurements. Then
    runs the sensor scan an install starts with (Test-CollectorScan). Its output goes to -LogDirectory,
    never into the package.
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$LogDirectory)
    $exe = Join-Path $Package 'Wtf.Collector.exe'
    $smokeOut = Join-Path $LogDirectory 'smoke-out.txt'
    $smokeErr = Join-Path $LogDirectory 'smoke-err.txt'
    # The exit code decides, not a line on stderr (which Windows PowerShell turns into an error under 'Stop').
    $ErrorActionPreference = 'Continue'
    "`n`n" | & $exe run --source lhm 1>$smokeOut 2>$smokeErr
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $out = Get-Content -LiteralPath $smokeOut -Raw
    if ($code -ne 0) { throw "smoke test: collector exited $code; stderr: $(Get-Content -LiteralPath $smokeErr -Raw)" }
    $outLines = @($out -split "`r?`n" | Where-Object { $_ })
    $health = @($outLines | Where-Object { $_ -like 'wtf_collector_health,source=lhm*' })
    if ($health.Count -lt 2) { throw "smoke test: expected 2 health lines, got $($health.Count)" }
    $bad = @($outLines | Where-Object { $_ -notmatch '^(wtf_sensor|wtf_collector_health),' })
    if ($bad.Count) { throw "smoke test: unexpected stdout line: $($bad[0])" }
    "smoke ok: $($health.Count) health lines, $(@($outLines | Where-Object { $_ -like 'wtf_sensor,*' }).Count) sensor lines; $(Test-CollectorScan -Package $Package -LogDirectory $LogDirectory)"
}

function Invoke-AppSmokeTest {
    <#
    Starts the packaged app with --version and throws unless it exits 0 and prints exactly -Version ("1.2.3+commit"),
    also with a .NET startup hook in its environment, which it must ignore: setup runs as administrator.
    It opens no window; that the tray and setup start is for the tests of each.
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$Version, [int]$TimeoutSec = 60)
    Import-Module (Join-Path $script:Src 'scripts\CollectorInstall.psm1')
    $exe = Join-Path ([IO.Path]::GetFullPath($Package)) (Get-ProgramKind -Kind app).Executable
    $r = Invoke-BoundedProcess -Exe $exe -Arguments @('--version') -TimeoutSec $TimeoutSec
    if ($r.TimedOut) { throw "smoke test: the app did not end within $TimeoutSec s" }
    if ($r.ExitCode -ne 0) { throw "smoke test: the app exited $($r.ExitCode); stderr: $($r.Errors -join '; ')" }
    if (($r.Output -join '|') -cne $Version) { throw "smoke test: the app says it is '$($r.Output -join '|')', not '$Version'" }
    # Again with a startup hook, which Invoke-BoundedProcess would remove. A program that takes hooks fails on the missing file.
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, '--version'
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
    $psi.EnvironmentVariables['DOTNET_STARTUP_HOOKS'] = Join-Path ([IO.Path]::GetFullPath($Package)) 'no-such-hook.dll'
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $out = $p.StandardOutput.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) { $p.Kill(); throw "smoke test: the app did not end within $TimeoutSec s with a startup hook set" }
        if ($p.ExitCode -ne 0 -or $out.Result.Trim() -cne $Version) { throw 'smoke test: the app loads code named by DOTNET_STARTUP_HOOKS (Wtf.App.csproj: StartupHookSupport must be false)' }
    } finally { $p.Dispose() }
    "smoke ok: the app starts and is $Version"
}

function Test-CollectorScan {
    <#
    Runs the packaged collector's one-shot sensor scan (Wtf.Collector profile --source lhm) as install.ps1 does,
    with a time limit. Passes when it exits 0 and wrote a scan a 2.0 hardware profile can be made from, or when it
    exits 1 with its documented "no readings" message and wrote nothing (a PC or runner without sensors).
    Anything else throws. Returns one line saying which it was.
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$LogDirectory, [int]$TimeoutSec = 120)
    $scripts = Join-Path $script:Src 'scripts'
    Import-Module (Join-Path $scripts 'SensorProfile.psm1'); Import-Module (Join-Path $scripts 'CollectorInstall.psm1')
    # Elevated, the collector writes only into an administrators-only folder: one is made for it, and deleted after.
    $own = if (Test-WtfElevated) { New-RestrictedDirectory -Path (Join-Path $env:ProgramData ('wtf-collector-smoke-' + [guid]::NewGuid().ToString('N'))) }
    $dir = if ($own) { $own.FullName } else { [IO.Path]::GetFullPath($LogDirectory) }
    $file = Join-Path $dir ('smoke-scan-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $r = Invoke-BoundedProcess -Exe (Join-Path ([IO.Path]::GetFullPath($Package)) 'Wtf.Collector.exe') -Arguments @('profile', '--source', 'lhm', '--out', $file, '--seconds', '3') -TimeoutSec $TimeoutSec
        $wrote = Test-Path -LiteralPath $file
        $said = $r.Errors -join '; '
        if ($r.TimedOut) { throw "smoke test: the sensor scan did not end within $TimeoutSec s; stderr: $said" }
        if ($r.ExitCode -eq 1 -and -not $wrote -and @($r.Errors | Where-Object { $_ -match '^no readings from lhm; nothing was written' }).Count) { return 'scan ok: no sensors here, and it said so' }
        if ($r.ExitCode -ne 0) { throw "smoke test: the sensor scan exited $($r.ExitCode)$(if ($wrote) { ' and left a file' }); stderr: $said" }
        if (-not $wrote) { throw "smoke test: the sensor scan exited 0 and wrote no file; stderr: $said" }
        try { $p = New-SensorProfile -ScanPath $file -HostFacts (Get-SensorProfileHostFact -NvidiaSmiAvailable $false) } catch { throw "smoke test: the sensor scan is not usable: $($_.Exception.Message)" }
        "scan ok: a hardware profile with $(@($p.Readings).Count) readings"
    } finally {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        if ($own) { Remove-Item -LiteralPath $own.FullName -Recurse -Force }
    }
}

function Wait-PackageFree {
    <#
    Waits until no other program has a file of -Folder open, at most -TimeoutSec, then throws. A program that just ran is still
    held for a moment, by Windows or a virus scanner, and Compress-Archive of Windows PowerShell fails on such a file.
    #>
    param([Parameter(Mandatory)][string]$Folder, [int]$TimeoutSec = 60)
    $until = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    foreach ($f in Get-ChildItem -LiteralPath $Folder -Recurse -File -Force) {
        while ($true) {
            try { [IO.File]::Open($f.FullName, 'Open', 'Read', 'None').Dispose(); break }
            catch {
                if ([DateTime]::UtcNow -ge $until) { throw "$($f.FullName) is still in use after $TimeoutSec s: $($_.Exception.Message)" }
                Start-Sleep -Milliseconds 250
            }
        }
    }
}

function Compress-CollectorPackage {
    <# Zips the package folder's content to -Zip, with a .sha256 next to it. Returns the ZIP's SHA-256. #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$Zip)
    Wait-PackageFree -Folder $Package
    if (Test-Path -LiteralPath $Zip) { Remove-Item -LiteralPath $Zip -Force }
    # Compress-Archive writes backslash entry names on Windows PowerShell; the package is consumed on
    # Windows only (install.ps1), so this is fine.
    $ProgressPreference = 'SilentlyContinue'
    Compress-Archive -Path (Join-Path $Package '*') -DestinationPath $Zip -CompressionLevel Optimal
    $hash = (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash.ToLower()
    [IO.File]::WriteAllText("$Zip.sha256", "$hash  $(Split-Path -Leaf $Zip)`n", (New-Object Text.UTF8Encoding $false))
    $hash
}

function Get-Sha256Hex([byte[]]$Bytes, [long]$Offset, [long]$Count) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash($Bytes, [int]$Offset, [int]$Count)) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}

function Get-SingleFileBundleEntry {
    <#
    The files inside a .NET single-file executable: Path, Size, Compressed and Sha256 of each. The bundle
    header's offset is the 8 bytes before a fixed 32-byte marker in the .NET host, as dotnet/runtime's
    Microsoft.NET.HostModel writes it (header version 6, .NET 6 and later).
    #>
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $at = $script:Latin1.GetString($bytes).IndexOf($script:Latin1.GetString($script:BundleMarker), [StringComparison]::Ordinal)
    $header = if ($at -ge 8) { [BitConverter]::ToInt64($bytes, $at - 8) } else { 0 }
    if ($header -le 0 -or $header -ge $bytes.Length) { throw "$(Split-Path -Leaf $Path) is not a single-file bundle." }
    $r = New-Object IO.BinaryReader((New-Object IO.MemoryStream(, $bytes)), [Text.Encoding]::UTF8)
    try {
        $r.BaseStream.Position = $header
        $major = $r.ReadUInt32(); [void]$r.ReadUInt32()
        if ($major -ne 6) { throw "$(Split-Path -Leaf $Path) has bundle header version $major; only 6 is understood." }
        $count = $r.ReadInt32()
        [void]$r.ReadString()                                    # bundle id
        [void]$r.ReadBytes(40)                                   # where deps.json and runtimeconfig.json are, and flags
        for ($i = 0; $i -lt $count; $i++) {
            $offset = $r.ReadInt64(); $size = $r.ReadInt64(); $compressed = $r.ReadInt64(); [void]$r.ReadByte(); $name = $r.ReadString()
            $stored = if ($compressed) { $compressed } else { $size }
            if ($offset -lt 0 -or $stored -lt 0 -or $offset + $stored -gt $bytes.Length) { throw "Bundle entry '$name' lies outside the file." }
            [pscustomobject]@{ Path = $name; Size = $size; Compressed = [bool]$compressed; Sha256 = (Get-Sha256Hex $bytes $offset $stored) }
        }
    } finally { $r.Dispose() }
}

function Get-BundledLibraryProblem {
    <#
    Whether the third-party libraries went into the single-file executable exactly as their authors
    published them ($null when they did): each one's bundled bytes equal a file of that name in its
    NuGet package. Trimming, ReadyToRun or compression would each change them.
      -Library: name.dll -> folder of the NuGet package (id\version)
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$Library)
    $entries = @(Get-SingleFileBundleEntry -Path $Path)
    foreach ($name in $Library.Keys) {
        $e = @($entries | Where-Object { $_.Path -ieq $name })
        if ($e.Count -ne 1) { return "$name is not in the bundle" }
        $published = @(Get-ChildItem -LiteralPath $Library[$name] -Recurse -File -Filter $name | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower() })
        if (-not $published.Count) { return "$($Library[$name]) holds no $name to compare with" }
        if ($published -notcontains $e[0].Sha256) { return "$name in the bundle is not the file its NuGet package holds" }
    }
    $null
}

function Get-PeSignatureLayout([byte[]]$Bytes) {
    # Where a PE file keeps what signing changes: the checksum field, the certificate table's directory
    # entry, and the table itself (its "address" is a file offset; Size 0 = not signed).
    if ($Bytes.Length -lt 256 -or $Bytes[0] -ne 0x4D -or $Bytes[1] -ne 0x5A) { throw 'not a PE file' }
    $pe = [BitConverter]::ToInt32($Bytes, 0x3C)
    if ($pe -lt 0x40 -or $pe + 200 -gt $Bytes.Length -or [BitConverter]::ToUInt32($Bytes, $pe) -ne 0x4550) { throw 'not a PE file' }
    $opt = $pe + 24
    $dir = switch ([BitConverter]::ToUInt16($Bytes, $opt)) { 0x10B { $opt + 96 } 0x20B { $opt + 112 } default { throw 'not a PE file' } }
    [pscustomobject]@{
        Checksum = $opt + 64; Directory = $dir + 32
        Table = [long][BitConverter]::ToUInt32($Bytes, $dir + 32); Size = [long][BitConverter]::ToUInt32($Bytes, $dir + 36)
    }
}

function Get-SignedCopyProblem {
    <#
    Whether -Signed is -Unsigned plus one Authenticode signature and nothing else ($null when it is).
    Signing appends the certificate table (after zero padding to 8 bytes) and sets the checksum and the
    table's directory entry; every other byte must be the same, so whatever ran in the signing job
    cannot have changed the program.
    #>
    param([Parameter(Mandatory)][string]$Unsigned, [Parameter(Mandatory)][string]$Signed)
    $u = [IO.File]::ReadAllBytes($Unsigned); $s = [IO.File]::ReadAllBytes($Signed)
    try { $ul = Get-PeSignatureLayout $u; $sl = Get-PeSignatureLayout $s } catch { return "$_" }
    if ($ul.Size -or $ul.Table) { return 'the unsigned file already carries a signature' }
    if (-not $sl.Size) { return 'the signed file carries no signature' }
    $padded = [long]([math]::Ceiling($u.Length / 8) * 8)
    if ($sl.Table -ne $padded) { return "the signature starts at $($sl.Table), not right after the unsigned file's $($u.Length) bytes" }
    if ($sl.Table + $sl.Size -ne $s.Length) { return 'the signed file holds data after its signature' }
    for ($i = $u.Length; $i -lt $padded; $i++) { if ($s[$i]) { return 'the padding before the signature is not empty' } }
    foreach ($x in @(@($u, $ul), @($s, $sl))) {
        [Array]::Clear($x[0], $x[1].Checksum, 4); [Array]::Clear($x[0], $x[1].Directory, 8)
    }
    if ((Get-Sha256Hex $u 0 $u.Length) -ne (Get-Sha256Hex $s 0 $u.Length)) { return 'the signed file differs from the unsigned one in more than its signature' }
    $null
}

function Test-Rfc3161Timestamp {
    <#
    True when the file's signature carries an RFC 3161 timestamp: the attribute szOID_RFC3161_counterSign
    (1.3.6.1.4.1.311.3.3.1) in its certificate table. That it is a valid one is Windows' check
    (Get-AuthenticodeSignature); this tells it from the older, non-RFC 3161 kind.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $b = [IO.File]::ReadAllBytes($Path)
    $l = Get-PeSignatureLayout $b
    if (-not $l.Size -or $l.Table + $l.Size -gt $b.Length) { return $false }
    $oid = $script:Latin1.GetString([byte[]](0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x03, 0x03, 0x01))
    $script:Latin1.GetString($b, [int]$l.Table, [int]$l.Size).IndexOf($oid, [StringComparison]::Ordinal) -ge 0
}

Export-ModuleMember -Function Get-BuildSource, Get-SingleFileOption, Get-PublishedPackageProblem, Write-CollectorManifest, Invoke-CollectorSmokeTest, Invoke-AppSmokeTest, Test-CollectorScan, Wait-PackageFree, Compress-CollectorPackage, Get-SingleFileBundleEntry, Get-BundledLibraryProblem, Get-SignedCopyProblem, Test-Rfc3161Timestamp
