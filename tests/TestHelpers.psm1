# Helpers shared by the Pester tests. Tests run on Windows PowerShell 5.1 (and PowerShell 7 where noted)
# without gaming hardware: hardware comes from fixtures, Telegraf from WTF_TELEGRAF or a copy of a local install.

$script:Repo = Split-Path -Parent $PSScriptRoot

function Get-RepoRoot { $script:Repo }

function Get-TestTelegraf {
    <# Path to a telegraf.exe for tests that run the real binary, or $null (those tests are skipped). #>
    foreach ($c in @($env:WTF_TELEGRAF, (Join-Path $env:ProgramFiles 'wintelefluxana\telegraf\telegraf.exe'), (Join-Path $env:ProgramFiles 'Telegraf\telegraf.exe'))) {
        # A protected install (the product's normal state) denies a non-elevated run's Test-Path: that is "not here", not a failure.
        if ($c -and (Test-Path -LiteralPath $c -ErrorAction SilentlyContinue)) {
            if ($c -eq $env:WTF_TELEGRAF) { return $c }
            # Never the installed one itself: while a test runs it, an upgrade on this PC cannot replace it.
            $i = Get-Item -LiteralPath $c
            $copy = Join-Path ([IO.Path]::GetTempPath()) "wtf-test-telegraf\$($i.Length)-$($i.LastWriteTimeUtc.Ticks)\telegraf.exe"
            if (-not (Test-Path -LiteralPath $copy)) {
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $copy))
                $new = "$copy.$PID"; Copy-Item -LiteralPath $c $new
                try { [IO.File]::Move($new, $copy) } catch { Remove-Item -LiteralPath $new -Force }      # another run made it meanwhile
            }
            return $copy
        }
    }
    $null
}

function New-TestDirectory([string]$name = 'wtf') {
    $d = Join-Path ([IO.Path]::GetTempPath()) ("$name-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($d); $d
}

function Invoke-WithStandInProgramData {
    <#
    Runs -Script (its argument: the folder) while $env:ProgramData is a new, empty folder, so nothing it starts finds the
    WTFA installed on this PC, its settings or its sign-ins: the scripts take the data folder from that variable. Afterwards
    the variable is as before and the folder is gone. Elevated, administrators only can change the folder, as some of the
    scripts demand; it is then made next to the real data folder (-Parent: somewhere else, and an ordinary folder).
    #>
    param([Parameter(Mandatory)][scriptblock]$Script, [string]$Parent)
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')
    $protect = -not $Parent -and (Test-WtfElevated)
    if (-not $Parent) { $Parent = if ($protect) { $env:ProgramData } else { [IO.Path]::GetTempPath() } }
    $dir = Join-Path $Parent ('wtf-it-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    if ($protect) { $why = New-ProtectedInstallDirectory -Path $dir; if ($why) { throw "Cannot make a data folder for the tests: $why." } }
    else { [void][IO.Directory]::CreateDirectory($dir) }
    # The second one: Benchmark.psm1 asks Windows for ProgramData, not the variable.
    $set = @{ ProgramData = $dir; WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $dir 'wintelefluxana\benchmarks' }
    $before = @{}; foreach ($name in $set.Keys) { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $set[$name]) }
        & $Script $dir
    } finally {
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $before[$name]) }
        try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } catch { Write-Warning "Could not remove ${dir}: $($_.Exception.Message)" }
    }
}

function Invoke-TelegrafOnce {
    <# Runs telegraf --once with the given config text; returns the JSON metrics written by outputs.file. #>
    param([Parameter(Mandatory)][string]$Telegraf, [Parameter(Mandatory)][string]$ConfigBody, [string]$Dir = (New-TestDirectory 'tg'))
    $out = Join-Path $Dir 'out.json'
    $conf = Join-Path $Dir 'telegraf.conf'
    $text = $ConfigBody + "`n[[outputs.file]]`n  files = [""$($out.Replace('\', '/'))""]`n  data_format = ""json""`n  json_timestamp_units = ""1ns""`n"
    [IO.File]::WriteAllText($conf, $text, (New-Object Text.UTF8Encoding $false))
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $log = & $Telegraf --config $conf --once 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $eap }
    if ($code -ne 0) { throw "telegraf --once failed ($code):`n$($log -join "`n")" }
    if (-not (Test-Path $out)) { return @() }
    @(Get-Content $out -Encoding UTF8 | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Invoke-PcieScenario {
    <# Feeds a line-protocol fixture through the real pcie_health.star processor; returns gpu_pcie_health metrics. #>
    param([Parameter(Mandatory)][string]$Telegraf, [Parameter(Mandatory)][string]$LineProtocolFile, [double]$LoadThreshold = 50)
    $star = Get-Content (Join-Path $script:Repo 'src\scripts\pcie_health.star') -Raw
    $body = @"
[agent]
  omit_hostname = true
  metric_batch_size = 100000
  metric_buffer_limit = 100000
[[inputs.file]]
  files = ["$($LineProtocolFile.Replace('\', '/'))"]
  data_format = "influx"
[[processors.starlark]]
  namepass = ["hwinfo"]
  source = '''
$star
'''
  [processors.starlark.constants]
    LOAD_THRESHOLD = $LoadThreshold
    WINDOW_NS = 3000000000
    MAX_GAP_NS = 120000000000
    MIN_LINK_SAMPLES = 30
"@
    @(Invoke-TelegrafOnce -Telegraf $Telegraf -ConfigBody $body | Where-Object { $_.name -eq 'gpu_pcie_health' })
}

function Invoke-AsStandardUser {
    <#
    Runs a script block in this process as a standard user would run it: the thread gets a copy of this token with
    Administrators disabled (used for denials only) and no privileges but bypass-traverse, as UAC gives a program that
    is not elevated. Real access checks, no account needed. Modules the block uses must be imported before.
    #>
    param([Parameter(Mandatory)][scriptblock]$Body)
    if (-not ('WtfTest.StandardUser' -as [type])) {
        Add-Type -TypeDefinition @"
using System; using System.ComponentModel; using System.Runtime.InteropServices; using System.Security.Principal;
namespace WtfTest {
    public static class StandardUser {
        [StructLayout(LayoutKind.Sequential)] struct SidAndAttributes { public IntPtr Sid; public uint Attributes; }
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool CreateRestrictedToken(IntPtr token, uint flags, uint disableCount, SidAndAttributes[] disable, uint deleteCount, IntPtr delete, uint restrictCount, IntPtr restrict, out IntPtr result);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool DuplicateTokenEx(IntPtr token, uint access, IntPtr attributes, int level, int type, out IntPtr result);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetThreadToken(IntPtr thread, IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool RevertToSelf();
        static void Check(bool ok) { if (!ok) throw new Win32Exception(Marshal.GetLastWin32Error()); }
        public static void Begin() {
            IntPtr process = IntPtr.Zero, restricted = IntPtr.Zero, thread = IntPtr.Zero;
            var sid = new SecurityIdentifier("S-1-5-32-544"); var bytes = new byte[sid.BinaryLength]; sid.GetBinaryForm(bytes, 0);
            var pin = GCHandle.Alloc(bytes, GCHandleType.Pinned);
            try {
                Check(OpenProcessToken(GetCurrentProcess(), 0x000F01FF, out process));
                Check(CreateRestrictedToken(process, 1, 1, new[] { new SidAndAttributes { Sid = pin.AddrOfPinnedObject() } }, 0, IntPtr.Zero, 0, IntPtr.Zero, out restricted));
                Check(DuplicateTokenEx(restricted, 0x000F01FF, IntPtr.Zero, 2, 2, out thread));
                Check(SetThreadToken(IntPtr.Zero, thread));
            } finally {
                pin.Free();
                foreach (var h in new[] { thread, restricted, process }) if (h != IntPtr.Zero) CloseHandle(h);
            }
        }
        public static void End() { if (!RevertToSelf()) Environment.FailFast("The test thread could not get its own token back."); }
    }
}
"@
    }
    [WtfTest.StandardUser]::Begin()
    try {
        if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'The block would still run as an administrator.' }
        & $Body
    } finally { [WtfTest.StandardUser]::End() }
}

function Get-FixtureProfilePaths { Get-ChildItem (Join-Path $script:Repo 'tests\fixtures\profiles') -Filter *.json | Sort-Object Name }

function Find-Secret {
    <# Lines in Text that contain any of the given secret strings (case-sensitive). #>
    param([string]$Text, [string[]]$Secrets)
    @($Text -split "`n" | Where-Object { $l = $_; @($Secrets | Where-Object { $_ -and $l.Contains($_) }).Count })
}

function New-TestCollectorPackage {
    <#
    A collector package shaped like what tools/Build-Collector.ps1 writes, with small stand-in files (no
    .NET build): Wtf.Collector.exe and lib\Helper.dll, and collector-manifest.json listing both. -Tag
    changes the bytes, so two packages differ (and so do their manifests' SHA-256). -Entries replaces the
    manifest's file list (for manifests that must be refused). -ExtraFile (relative path -> text) adds
    files to the package and its manifest, such as Wtf.Collector.runtimeconfig.json. -Kind app: an app package
    (wintelefluxana.exe, app-manifest.json). Returns the folder.
    #>
    param([Parameter(Mandatory)][string]$Dir, [string]$Tag = 'v1', [object[]]$Entries, [hashtable]$ExtraFile = @{}, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $exeName, $manifestName, $packageName = if ($Kind -eq 'app') { 'wintelefluxana.exe', 'app-manifest.json', 'wtf-app' } else { 'Wtf.Collector.exe', 'collector-manifest.json', 'wtf-collector' }
    [void][IO.Directory]::CreateDirectory((Join-Path $Dir 'lib'))
    $exe = Join-Path $Dir $exeName; [IO.File]::WriteAllText($exe, "exe $Tag")
    $dll = Join-Path $Dir 'lib\Helper.dll'; [IO.File]::WriteAllText($dll, "dll $Tag")
    if (-not $PSBoundParameters.ContainsKey('Entries')) {
        $Entries = @(foreach ($f in @(@($exeName, $exe), @('lib/Helper.dll', $dll))) {
            [pscustomobject]@{ path = $f[0]; sha256 = (Get-FileHash -LiteralPath $f[1] -Algorithm SHA256).Hash.ToLower(); bytes = (Get-Item -LiteralPath $f[1]).Length }
        })
    }
    foreach ($k in $ExtraFile.Keys) {
        $f = Join-Path $Dir $k.Replace('/', '\'); [void][IO.Directory]::CreateDirectory((Split-Path -Parent $f)); [IO.File]::WriteAllText($f, [string]$ExtraFile[$k])
        $Entries = @($Entries) + [pscustomobject]@{ path = $k; sha256 = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower(); bytes = (Get-Item -LiteralPath $f).Length }
    }
    $m = [ordered]@{ schemaVersion = 1; name = $packageName; version = '1.13.0'; commit = $Tag; executable = $exeName; files = @($Entries) }
    [IO.File]::WriteAllText((Join-Path $Dir $manifestName), (ConvertTo-Json -InputObject $m -Depth 5))
    $Dir
}

function New-CollectorDouble {
    <#
    A collector package whose Wtf.Collector.exe is tests/CollectorDouble.cs, compiled here with the C# compiler that
    comes with Windows: it can run, and does what -Behaviour says (listed there). It is unsigned, so only
    -AllowUntrustedCollector (install.ps1) installs it. Returns the package folder.
    #>
    param([Parameter(Mandatory)][string]$Dir, [ValidateSet('ok', 'none', 'crash', 'hang', 'garbage', 'nofile', 'old', 'silent', 'nochoices', 'nogames')][string]$Behaviour = 'ok')
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $scan = [IO.File]::ReadAllText((Join-Path $script:Repo 'tests\fixtures\scans\lhm-reference-scan.json'))
    $null = New-TestCollectorPackage -Dir $Dir -Tag "double-$Behaviour" -ExtraFile @{ 'behaviour.txt' = $Behaviour; 'scan.json' = $scan }
    $exe = Join-Path $Dir 'Wtf.Collector.exe'
    Remove-Item -LiteralPath $exe
    $said = & $csc /nologo /target:exe /platform:x64 "/out:$exe" (Join-Path $script:Repo 'tests\CollectorDouble.cs')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) { throw "Compiling the collector test double failed: $said" }
    $mf = Join-Path $Dir 'collector-manifest.json'
    $m = [IO.File]::ReadAllText($mf) | ConvertFrom-Json
    $entry = @($m.files | Where-Object path -eq 'Wtf.Collector.exe')[0]
    $entry.sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLower(); $entry.bytes = (Get-Item -LiteralPath $exe).Length
    [IO.File]::WriteAllText($mf, (ConvertTo-Json -InputObject $m -Depth 5))
    $Dir
}

function New-AppDouble {
    <# An app package whose wintelefluxana.exe is tests/AppDouble.cs, compiled as in New-CollectorDouble. -Tag makes packages differ. Unsigned. Returns the folder. #>
    param([Parameter(Mandatory)][string]$Dir, [string]$Tag = 'v1')
    $null = New-TestCollectorPackage -Dir $Dir -Tag $Tag -Kind app
    $exe = Join-Path $Dir 'wintelefluxana.exe'
    Remove-Item -LiteralPath $exe
    $said = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo /target:winexe /platform:x64 "/out:$exe" (Join-Path $script:Repo 'tests\AppDouble.cs')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) { throw "Compiling the app test double failed: $said" }
    $mf = Join-Path $Dir 'app-manifest.json'
    $m = [IO.File]::ReadAllText($mf) | ConvertFrom-Json
    $entry = @($m.files | Where-Object path -eq 'wintelefluxana.exe')[0]
    $entry.sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLower(); $entry.bytes = (Get-Item -LiteralPath $exe).Length
    [IO.File]::WriteAllText($mf, (ConvertTo-Json -InputObject $m -Depth 5))
    $Dir
}

function New-SingleFileDouble {
    <#
    An unsigned package as tools/Build-App.ps1 and Build-Collector.ps1 -SingleFile make it, with a small real program in place
    of the 100 MB one: one executable that carries -Version and -Commit, the notices and licences of src, and the manifest
    those tools write. Returns the folder.
    #>
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][ValidateSet('app', 'collector')][string]$Kind, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Commit)
    Import-Module (Join-Path $script:Repo 'tools\CollectorPackage.psm1')
    [void][IO.Directory]::CreateDirectory("$Dir\licenses")
    Copy-Item -Path (Join-Path $script:Repo 'src\licenses\*.txt') -Destination "$Dir\licenses"
    Copy-Item -LiteralPath (Join-Path $script:Repo 'src\THIRD-PARTY-NOTICES.txt') -Destination $Dir
    foreach ($n in 'LICENSE', 'THIRD-PARTY-NOTICES') { [IO.File]::WriteAllText("$Dir\licenses\dotnet-$n.txt", ".NET $n") }
    $exe = Join-Path $Dir $(if ($Kind -eq 'app') { 'wintelefluxana.exe' } else { 'Wtf.Collector.exe' })
    [IO.File]::WriteAllText("$Dir.cs", "[assembly: System.Reflection.AssemblyInformationalVersion(`"$Version+$Commit`")] static class P { static int Main() { return 0; } }")
    $said = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo /target:exe /platform:x64 "/out:$exe" "$Dir.cs"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) { throw "Compiling the $Kind double failed: $said" }
    [IO.File]::Delete("$Dir.cs")
    $null = Write-CollectorManifest -Package $Dir -Version $Version -Commit $Commit -Runtime 'double single-file' -Kind $Kind
    $Dir
}

function Get-TestManifestSha256([string]$Dir, [string]$Kind = 'collector') { (Get-FileHash -LiteralPath (Join-Path $Dir "$Kind-manifest.json") -Algorithm SHA256).Hash.ToLower() }

Export-ModuleMember -Function Get-RepoRoot, Get-TestTelegraf, New-TestDirectory, Invoke-WithStandInProgramData, Invoke-TelegrafOnce, Invoke-PcieScenario, Get-FixtureProfilePaths, Find-Secret, Invoke-AsStandardUser, New-TestCollectorPackage, New-CollectorDouble, New-AppDouble, New-SingleFileDouble, Get-TestManifestSha256
