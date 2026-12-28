# Helpers shared by the Pester tests. Tests run on Windows PowerShell 5.1 (and PowerShell 7 where noted)
# without gaming hardware: hardware comes from fixtures, Telegraf from WTF_TELEGRAF or a local install.

$script:Repo = Split-Path -Parent $PSScriptRoot

function Get-RepoRoot { $script:Repo }

function Get-TestTelegraf {
    <# Path to a telegraf.exe for tests that run the real binary, or $null (those tests are skipped). #>
    foreach ($c in @($env:WTF_TELEGRAF, (Join-Path $env:ProgramFiles 'wintelefluxana\telegraf\telegraf.exe'), (Join-Path $env:ProgramFiles 'Telegraf\telegraf.exe'))) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $null
}

function New-TestDirectory([string]$name = 'wtf') {
    $d = Join-Path ([IO.Path]::GetTempPath()) ("$name-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($d); $d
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

Export-ModuleMember -Function Get-RepoRoot, Get-TestTelegraf, New-TestDirectory, Invoke-TelegrafOnce, Invoke-PcieScenario, Get-FixtureProfilePaths, Find-Secret, Invoke-AsStandardUser
