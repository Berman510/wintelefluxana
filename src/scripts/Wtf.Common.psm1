# Shared helpers for wintelefluxana: secrets, TOML escaping, restricted files, safe paths,
# the installation manifest, pinned dependency downloads and native-process handling.
# Windows PowerShell 5.1 compatible; no external modules.

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:AdminSids = @('S-1-5-18', 'S-1-5-32-544')     # LocalSystem, BUILTIN\Administrators
$script:TrustedInstallerSid = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
# Where a Windows Installer package records the folder it owns (64-bit view). Constants on purpose, not parameters or
# environment variables: what runs elevated must not be told by its caller where the package is.
$script:PackageRegistryHive = 'LocalMachine'
$script:PackageRegistryKey = 'SOFTWARE\wintelefluxana\Package'
$script:ReleasesUrl = 'https://github.com/Berman510/wintelefluxana/releases'
# The top level of a release (tools/Build-Release.ps1; a test compares them): what the setup folder is made of.
$script:PackageEntries = @('install.ps1', 'uninstall.ps1', 'setup-influxdb.ps1', 'import-dashboard.ps1', 'rescan-hardware.ps1', 'dependencies.json', 'VERSION',
    'README.md', 'LICENSE', 'SECURITY.md', 'CONTRIBUTING.md', 'scripts', 'docs', 'examples', 'deploy')
# Functions of a module read preference variables from the module and the global scope, not from the
# script that calls them: a script started with & (as get.ps1 starts install.ps1) gets a progress bar
# here, which makes Invoke-WebRequest and Expand-Archive in Windows PowerShell 5.1 many times slower
# (Grafana: 3 min instead of 4 s to download, 2 min instead of 27 s to extract).
$ProgressPreference = 'SilentlyContinue'

function Get-WindowsPowerShellModulePath {
    <#
    $Path without PowerShell 7's module folders (and with Windows PowerShell's own). Windows PowerShell started
    through another process (cmd, a terminal, a shortcut) from PowerShell 7 inherits PowerShell 7's module path,
    and then cannot load its own Microsoft.PowerShell.Security: Get-AuthenticodeSignature fails and every
    signature check with it. PowerShell 7 corrects this only when it starts powershell.exe itself.
    #>
    param([string]$Path, [string]$PowerShellHome = $PSHOME)
    $keep = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @("$Path" -split ';') + (Join-Path $PowerShellHome 'Modules')) {
        if (-not $p.Trim()) { continue }
        if (($p -match '\\PowerShell\\' -and $p -notmatch '\\WindowsPowerShell\\') -or $p -match '\\microsoft\.powershell_') { continue }
        if ($seen.Add($p.TrimEnd('\\'))) { $keep.Add($p) }
    }
    $keep -join ';'
}
if ($PSVersionTable.PSEdition -ne 'Core') { $env:PSModulePath = Get-WindowsPowerShellModulePath -Path $env:PSModulePath }

# ------------------------------------------------------------------ version
function Get-WtfVersion {
    <# The release version (VERSION file written by the release build), else "dev". #>
    $f = Join-Path $script:RepoRoot 'VERSION'
    if (Test-Path $f) { $v = (Get-Content $f -TotalCount 1).Trim(); if ($v) { return $v } }
    'dev'
}

# ------------------------------------------------------------------ the Windows Installer package
function Get-WtfPackageRegistration {
    <# What a Windows Installer package recorded about itself (HKLM, 64-bit view), or $null. Not checked here. #>
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$script:PackageRegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey($script:PackageRegistryKey)
        if (-not $key) { return $null }
        try {
            $value = { param([string]$n) "$($key.GetValue($n, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames))" }
            [pscustomobject]@{ InstallFolder = (& $value 'InstallFolder'); Version = (& $value 'Version'); ProductCode = (& $value 'ProductCode') }
        } finally { $key.Dispose() }
    } finally { $base.Dispose() }
}

function Get-WtfPackage {
    <#
    Whether these scripts run from the folder of an installed Windows Installer package, and whether this PC has one.
      IsPackage   they do, and everything agrees: the running folder is the registered one, it holds the registered
                  version, it is not a link or reached through one, and only administrators can change it.
      InFolder    the running folder is the registered one, whether or not the rest agrees (never write into it).
      Managed     a package is installed: the registered folder is there with an installer in it. A record left without
                  its folder does not count, so it cannot block other installs for good.
      Problem     why the record is not usable or the folder is not accepted as the package ('' when nothing is wrong).
    -Registration: for tests (default: the registry).
    #>
    param([string]$Folder = $script:RepoRoot, $Registration = (Get-WtfPackageRegistration))
    $r = [pscustomobject]@{ IsPackage = $false; InFolder = $false; Managed = $false; Folder = $null; Version = $null; ProductCode = $null; Problem = '' }
    if (-not $Registration) { return $r }
    $where = "the package record in the registry (HKLM\$script:PackageRegistryKey)"
    $named = "$($Registration.InstallFolder)"
    if ($named -notmatch '^[A-Za-z]:\\[^\\]' -or $named.Substring(2) -match '[:*?"<>|%]') { $r.Problem = "$where names no usable folder ('$named')"; return $r }
    $r.Folder = [IO.Path]::GetFullPath($named).TrimEnd('\')
    $r.Version = "$($Registration.Version)"; $r.ProductCode = "$($Registration.ProductCode)"
    $r.InFolder = [IO.Path]::GetFullPath($Folder).TrimEnd('\') -ieq $r.Folder
    if (-not (Test-Path -LiteralPath (Join-Path $r.Folder 'install.ps1') -PathType Leaf)) { $r.Problem = "$where names $($r.Folder), which holds no wintelefluxana installer"; return $r }
    $r.Managed = $true
    if (-not $r.InFolder) { return $r }
    $versionFile = Join-Path $r.Folder 'VERSION'
    $have = if (Test-Path -LiteralPath $versionFile -PathType Leaf) { "$(Get-Content -LiteralPath $versionFile -TotalCount 1)".Trim() } else { '' }
    if ($r.Version -notmatch '^\d+\.\d+\.\d+$' -or $have -ne $r.Version) { $r.Problem = "$where says version '$($r.Version)', but $($r.Folder) holds '$have'"; return $r }
    if ($r.ProductCode -notmatch '^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$') { $r.Problem = "$where has no valid product code ('$($r.ProductCode)')"; return $r }
    $link = Find-ReparsePointInPath -Path $r.Folder
    if ($link) { $r.Problem = "$link is a link or junction"; return $r }
    # The signed-in user does not count as an administrator, even when this runs elevated: their other programs do not.
    $strict = New-Object System.Collections.Generic.HashSet[string]
    foreach ($sid in $script:AdminSids + $script:TrustedInstallerSid) { [void]$strict.Add($sid) }
    $bad = @(Find-ServiceTrustProblem -Path $r.Folder -Ancestors -AdminSid $strict) | Select-Object -First 1
    if ($bad) { $r.Problem = "non-administrators can change $($bad.Path) ($($bad.Problem))"; return $r }
    $r.IsPackage = $true
    $r
}

function Get-InstallConflict {
    <#
    Why this copy of the installer must not install on this PC, before anything is changed: Code (install.ps1's exit code)
    and Message, or nothing.
      6  a Windows Installer package is installed and this copy is not it: two copies would each think they are the install.
      7  the install is newer than this copy. Files a newer version wrote (settings, databases) are not made for an older one.
    Versions that are not MAJOR.MINOR.PATCH ("dev") are not compared.
    #>
    param([Parameter(Mandatory)]$Package, [AllowEmptyString()][AllowNull()][string]$InstalledVersion, [string]$Version = (Get-WtfVersion))
    if ($Package.Managed -and $Package.InFolder -and -not $Package.IsPackage) {
        return [pscustomobject]@{ Code = 6; Message = "$($Package.Folder) is registered as the installed wintelefluxana package, but cannot be used: $($Package.Problem). Nothing was changed. Repair or reinstall the package: $script:ReleasesUrl" }
    }
    if ($Package.Managed -and -not $Package.InFolder) {
        return [pscustomobject]@{ Code = 6; Message = "wintelefluxana $($Package.Version) is installed on this PC as a Windows Installer package, in $($Package.Folder); this copy is not part of it. Nothing was changed. " +
            "To change that install, run $(Join-Path $Package.Folder 'install.ps1'); for a newer version, get its package: $script:ReleasesUrl" }
    }
    $x = '^\d+\.\d+\.\d+$'
    if ("$InstalledVersion" -match $x -and $Version -match $x -and [version]$Version -lt [version]$InstalledVersion) {
        return [pscustomobject]@{ Code = 7; Message = "wintelefluxana $InstalledVersion is installed, and this is the older $Version. Nothing was changed. Use $InstalledVersion or newer ($script:ReleasesUrl). " +
            "To go back to $Version, uninstall first (uninstall.ps1 keeps the local history), then install $Version." }
    }
}

function Get-DefaultOutputDirectory {
    <#
    Where generated files go without -OutputDir: 'output' next to the scripts, but never in a package's folder, which
    only Windows Installer changes: there, <DataRoot>\output (Initialize-OutputDirectory protects it).
    #>
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][string]$ScriptRoot, [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'))
    if ($Package.InFolder) { Join-Path $DataRoot 'output' } else { Join-Path $ScriptRoot 'output' }
}

function Get-DefaultReportDirectory {
    <#
    Where incident reports go without -OutDir. An installed copy (under the install root, or an installed package's folder,
    also when the manifest cannot be read) uses the administrators-only <data root>\incidents: the setup folder's output is
    readable by every user, and the package's folder belongs to Windows Installer. Any other copy: output\incidents next to it.
    Returns Path and Protected (whether the folder has to be administrators-only).
    #>
    param([Parameter(Mandatory)]$Package, $Manifest, [Parameter(Mandatory)][string]$ScriptRoot)
    $paths = if ($Manifest) { $Manifest.paths } else { $null }
    $installRoot = if ($paths -and $paths.installRoot) { [IO.Path]::GetFullPath("$($paths.installRoot)").TrimEnd('\') + '\' } else { $null }
    $installed = $installRoot -and ([IO.Path]::GetFullPath($ScriptRoot).TrimEnd('\') + '\').StartsWith($installRoot, [StringComparison]::OrdinalIgnoreCase)
    if (-not $installed -and -not $Package.InFolder) { return [pscustomobject]@{ Path = (Join-Path $ScriptRoot 'output\incidents'); Protected = $false } }
    $dataRoot = if ($paths -and $paths.dataRoot) { "$($paths.dataRoot)" } else { Join-Path $env:ProgramData 'wintelefluxana' }
    [pscustomobject]@{ Path = (Join-Path $dataRoot 'incidents'); Protected = $true }
}

# ------------------------------------------------------------------ secrets
function ConvertFrom-SecureStringPlain {
    <# SecureString -> plain string. Frees (and zeroes) the unmanaged BSTR copy immediately. #>
    param([securestring]$SecureString)
    if (-not $SecureString -or $SecureString.Length -eq 0) { return '' }
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function ConvertTo-TomlString {
    <#
    Quotes a value as a TOML basic string that Telegraf reads back unchanged:
    TOML escapes for \ " and control characters, and "$" doubled because Telegraf expands
    $VAR / ${VAR} in its config and turns "$$" into "$" (verified with Telegraf 1.40).
    #>
    param([AllowEmptyString()][string]$Value)
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $Value.ToCharArray()) {
        switch ([int]$ch) {
            0x5C { [void]$sb.Append('\\'); continue }
            0x22 { [void]$sb.Append('\"'); continue }
            0x24 { [void]$sb.Append('$$'); continue }
            0x08 { [void]$sb.Append('\b'); continue }
            0x09 { [void]$sb.Append('\t'); continue }
            0x0A { [void]$sb.Append('\n'); continue }
            0x0C { [void]$sb.Append('\f'); continue }
            0x0D { [void]$sb.Append('\r'); continue }
            default {
                if ([int]$ch -lt 0x20 -or [int]$ch -eq 0x7F) { [void]$sb.AppendFormat('\u{0:X4}', [int]$ch) } else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    $sb.ToString()
}

function ConvertFrom-TomlString {
    <# Inverse of ConvertTo-TomlString (used to reuse the secret of an existing managed config). #>
    param([Parameter(Mandatory)][string]$Quoted)
    if ($Quoted.Length -lt 2 -or $Quoted[0] -ne '"' -or $Quoted[-1] -ne '"') { throw 'Not a TOML basic string.' }
    $s = $Quoted.Substring(1, $Quoted.Length - 2)
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $s.Length; $i++) {
        $c = $s[$i]
        if ($c -eq '$' -and $i + 1 -lt $s.Length -and $s[$i + 1] -eq '$') { [void]$sb.Append('$'); $i++; continue }
        if ($c -ne '\') { [void]$sb.Append($c); continue }
        $i++; if ($i -ge $s.Length) { throw 'Dangling escape in TOML string.' }
        switch -CaseSensitive ($s[$i]) {
            '\' { [void]$sb.Append('\') } '"' { [void]$sb.Append('"') } 'b' { [void]$sb.Append([char]8) }
            't' { [void]$sb.Append("`t") } 'n' { [void]$sb.Append("`n") } 'f' { [void]$sb.Append([char]12) } 'r' { [void]$sb.Append("`r") }
            'u' { [void]$sb.Append([char][Convert]::ToInt32($s.Substring($i + 1, 4), 16)); $i += 4 }
            default { throw "Unsupported TOML escape \$($s[$i])." }
        }
    }
    $sb.ToString()
}

function Get-TelegrafSecret {
    <# Reads the password/token wintelefluxana wrote into an installed telegraf.conf (or $null). #>
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($ConfigPath)) {
        if ($line -match '^\s*(password|token)\s*=\s*("(?:[^"\\]|\\.)*")') {
            $v = ConvertFrom-TomlString $Matches[2]
            if ($v -and $v -notmatch '^\$\{INFLUX_') { return [pscustomobject]@{ Kind = $Matches[1]; Value = $v } }
        }
    }
    $null
}

function Protect-Url {
    <# Rejects URLs that embed credentials (user:pass@host) so they never reach logs or manifests. #>
    param([Parameter(Mandatory)][string]$Url)
    $u = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https') { throw "Not an http(s) URL: '$Url'." }
    if ($u.UserInfo) { throw 'Do not put credentials in the URL; pass -Username/-Password or -Token instead.' }
    $Url.TrimEnd('/')
}

function Resolve-GrafanaRoot {
    <#
    .SYNOPSIS
    The address Grafana's own links start from, found from the address a user gives: Grafana behind a
    proxy that moves it to a sub-path (such as the Home Assistant add-on, which redirects every path to
    /api/hassio_ingress/<token>/) answers <root>/api/health, and <given>/d/<uid> would only land on its
    home page. Follows at most 5 redirects, without signing in; TLS is validated as usual.
    Returns the root without a trailing slash, or $null when no Grafana answers.
    -Get: tests only, instead of HTTP (param($Url) -> @{ Status; Location; Body }).
    #>
    param([Parameter(Mandatory)][string]$Url, [scriptblock]$Get, [int]$TimeoutSec = 10)
    if (-not $Get) {
        Add-Type -AssemblyName System.Net.Http
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.AllowAutoRedirect = $false
        $client = New-Object System.Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $Get = {
            param($u)
            $resp = $client.GetAsync($u).GetAwaiter().GetResult()
            $loc = if ($resp.Headers.Location) { "$($resp.Headers.Location)" } else { $null }
            @{ Status = [int]$resp.StatusCode; Location = $loc; Body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
        }.GetNewClosure()
    }
    # A pasted dashboard or page link is fine too: start from its site, without /d/..., a query or a fragment.
    $root = ([uri](Protect-Url $Url)).GetLeftPart([UriPartial]::Path) -replace '/(d|d-solo|dashboards|login)(/.*)?$', ''
    $root = $root.TrimEnd('/')
    try {
        for ($hop = 0; $hop -le 5; $hop++) {
            $health = "$root/api/health"
            $res = & $Get $health
            if ($res.Status -eq 200) {
                $ok = try { $null -ne ($res.Body | ConvertFrom-Json).database } catch { $false }
                if ($ok) { return $root } else { return $null }
            }
            if ($res.Status -lt 300 -or $res.Status -ge 400 -or -not $res.Location) { return $null }
            # Where it sends us: the new root, without what Grafana adds (api/health, login, a query).
            $next = [uri]::new([uri]$health, $res.Location)
            if ($next.Scheme -notin 'http', 'https') { return $null }
            $path = $next.AbsolutePath -replace '/(api/health|login)/?$', '/'
            $root = ($next.GetLeftPart([UriPartial]::Authority) + $path).TrimEnd('/')
        }
        $null
    } catch { $null }
    finally { if ($client) { $client.Dispose() } }
}

function Test-InsecureTransport {
    <# True when credentials would cross the network unencrypted (http:// to a non-loopback host). #>
    param([Parameter(Mandatory)][string]$Url)
    $u = [uri]$Url
    $u.Scheme -eq 'http' -and -not ($u.IsLoopback -or $u.Host -eq 'localhost')
}

# ------------------------------------------------------------------ files and ACLs
function Test-WtfElevated {
    # Administrators enabled in the token (WindowsPrincipal.IsInRole also counts the deny-only group of a UAC-filtered token).
    @([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544'
}

function New-AdminOnlySecurity([switch]$Directory) {
    $sec = if ($Directory) { New-Object Security.AccessControl.DirectorySecurity } else { New-Object Security.AccessControl.FileSecurity }
    $sec.SetAccessRuleProtection($true, $false)
    # Owner = Administrators when elevated: some systems (CI runners, "object creator" owner policy)
    # otherwise make the admin *user* the owner, and an owner can always rewrite the ACL.
    if (Test-WtfElevated) { $sec.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544')) }
    $inherit = if ($Directory) { [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    foreach ($sid in $script:AdminSids) {
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
            (New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', $inherit, 'None', 'Allow')))
    }
    $sec
}

function New-PublicReadSecurity([switch]$Directory) {
    # Like New-AdminOnlySecurity, plus read and execute for Users: for the tray's files and the
    # collector status, which the signed-in user reads but only administrators (and SYSTEM) may change.
    $sec = New-AdminOnlySecurity -Directory:$Directory
    $inherit = if ($Directory) { [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
        (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', $inherit, 'None', 'Allow')))
    $sec
}

function New-PublicReadDirectory {
    <#
    Creates $Path (and missing parents) readable by Users and changeable only by SYSTEM and
    Administrators, owned by Administrators, with the ACL applied at creation. An existing folder
    (and everything in it) gets the same ACL; a link or junction on the way or inside is refused.
    Returns $null on success, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    $missing = New-Object System.Collections.Generic.List[string]
    $p = $full
    while ($p -and -not (Test-Path -LiteralPath $p)) { $missing.Insert(0, $p); $p = Split-Path -Parent $p }
    foreach ($m in $missing) { New-DirectoryWithSecurity $m (New-PublicReadSecurity -Directory) }
    if ($missing.Count) { return $null }
    foreach ($c in Get-ChildItem -LiteralPath $full -Recurse -Force) { if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$($c.FullName) is a link or junction" } }
    Set-Acl -LiteralPath $full -AclObject (New-PublicReadSecurity -Directory)
    foreach ($c in Get-ChildItem -LiteralPath $full -Recurse -Force) { Set-Acl -LiteralPath $c.FullName -AclObject (New-PublicReadSecurity -Directory:$c.PSIsContainer) }
    $null
}

function Add-UsersFolderRead($Security) {
    # Users may list this one folder and read its permissions; nothing in it inherits that.
    $Security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
        (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', 'None', 'None', 'Allow')))
    $Security
}

function Test-UsersCanRead([string]$Path) {
    # An Allow entry with read and execute, on this item itself, for a group every signed-in user is in.
    $need = [int][Security.AccessControl.FileSystemRights]::ReadAndExecute
    foreach ($r in (Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow' -or ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
        if ($r.IdentityReference.Value -in 'S-1-5-32-545', 'S-1-5-11', 'S-1-1-0' -and ([int]$r.FileSystemRights -band $need) -eq $need) { return $true }
    }
    $false
}

function Initialize-InstallRoot {
    <#
    The folder above the program folders (C:\Program Files\wintelefluxana). Created readable by Users, like everything in
    Program Files: the tray, which is not elevated, checks the folders above its own and above the setup folder, and
    cannot when they are closed to it. The folders in it that must stay closed (telegraf, presentmon) have their own
    permissions. An existing one is only touched when it has exactly the permissions the installer gave it up to 1.13.1
    (SYSTEM and Administrators, nothing inherited): Users may then read the folder itself, and nothing in it is opened,
    as -InstallDir can put it next to files that are not ours. Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $full)) { return (New-PublicReadDirectory -Path $full) }
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    $acl = Get-Acl -LiteralPath $full
    $others = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -notin $script:AdminSids })
    if ($acl.AreAccessRulesProtected -and -not $others.Count) { Set-Acl -LiteralPath $full -AclObject (Add-UsersFolderRead (New-AdminOnlySecurity -Directory)) }
    $null
}

function Write-PublicReadFile {
    <# UTF-8 (no BOM) text, readable by Users, changeable only by administrators; replaced atomically. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Content)
    Write-AtomicBytes -Path $Path -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($Content)) -Security (New-PublicReadSecurity)
}

function Stop-TrayProcess {
    <#
    Ends running copies of the tray started from $TrayDir (any user's session), so an upgrade or
    removal does not leave old code running. Matches the exact script path in the command line.
    The tray holds nothing that needs a clean exit; its icon disappears when the pointer passes over it.
    #>
    param([Parameter(Mandatory)][string]$TrayDir)
    $script = [IO.Path]::GetFullPath((Join-Path $TrayDir 'Start-Tray.ps1'))
    $ended = @()
    foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue)) {
        if ("$($proc.CommandLine)".IndexOf($script, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
            $ended += $proc.ProcessId
        }
    }
    # Stop-Process does not wait: a tray started right after could still find the old one's
    # single-instance lock held, and exit.
    foreach ($id in $ended) { Wait-Process -Id $id -Timeout 10 -ErrorAction SilentlyContinue }
}

function New-RestrictedDirectory {
    <#
    Creates a directory readable only by SYSTEM and Administrators (ACL applied at creation, so
    nothing is ever written into it with a broader ACL). An existing directory gets the same ACL.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$SkipAcl)
    if ($SkipAcl) { [void][IO.Directory]::CreateDirectory($Path); return (Get-Item -LiteralPath $Path) }
    if (Test-Path -LiteralPath $Path) { Set-Acl -LiteralPath $Path -AclObject (New-AdminOnlySecurity -Directory) }
    else { New-DirectoryWithSecurity $Path (New-AdminOnlySecurity -Directory) }
    Get-Item -LiteralPath $Path
}

function New-DirectoryWithSecurity([string]$Path, $Security) {
    # The ACL is applied as the folder is created. .NET Framework (Windows PowerShell) has the
    # CreateDirectory overload; .NET (PowerShell 7) has the same as an extension method.
    if ($PSVersionTable.PSEdition -eq 'Core') { [void][IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]$Path, $Security) }
    else { [void][IO.Directory]::CreateDirectory($Path, $Security) }
}

if (-not ('Wtf.NativeFile' -as [type])) {
    Add-Type -Namespace Wtf -Name NativeFile -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool MoveFileEx(string existing, string replacement, int flags);'
}

function Get-TelegrafLogError {
    <#
    Error lines ("<RFC3339 time> E! [plugin] ...") logged at or after -Since (UTC), optionally only
    for plugins starting with -Plugin (e.g. 'outputs.'). Lines without a parsable timestamp are
    ignored rather than guessed. Reads only the current log file: Telegraf rotates at 10 MB, and a
    rotation during the few minutes of verification would at worst hide errors, never invent them.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][DateTime]$Since, [string]$Plugin)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $sinceUtc = $Since.ToUniversalTime()
    # Shared read: Telegraf keeps the file open.
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $sr = New-Object IO.StreamReader($fs)
    try {
        while ($null -ne ($line = $sr.ReadLine())) {
            if ($line -notmatch '^(\S+)\s+E!\s+(?:\[([^\]]+)\])?') { continue }
            $p = $Matches[2]
            $t = [DateTimeOffset]::MinValue
            if (-not [DateTimeOffset]::TryParse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { continue }
            if ($t.UtcDateTime -lt $sinceUtc) { continue }
            if ($Plugin -and -not ("$p".StartsWith($Plugin, [StringComparison]::OrdinalIgnoreCase))) { continue }
            $line
        }
    } finally { $sr.Dispose() }
}

function Write-AtomicBytes {
    <#
    Writes a file so that readers (and a crash or power loss) see either the old or the complete
    new content, never a missing or partial file: the bytes go to a temporary file in the same
    folder (created with $Security, if given, before any byte is written), are flushed to disk,
    then renamed over the destination (MoveFileEx REPLACE_EXISTING | WRITE_THROUGH). The new file
    keeps the temporary file's ACL. -BackupPath keeps a copy of the previous version.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,
        [Security.AccessControl.FileSecurity]$Security, [string]$BackupPath)
    $full = [IO.Path]::GetFullPath($Path)
    $dir = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $tmp = Join-Path $dir ('.' + (Split-Path -Leaf $full) + '.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp')
    try {
        # The ACL at creation: File.Create with a FileSecurity in Windows PowerShell (.NET Framework); PowerShell 7
        # (.NET) has it only as FileSystemAclExtensions.Create.
        $fs = if ($Security -and $PSVersionTable.PSEdition -eq 'Core') {
                  [IO.FileSystemAclExtensions]::Create([IO.FileInfo]$tmp, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough, $Security) }
              elseif ($Security) { [IO.File]::Create($tmp, 4096, [IO.FileOptions]::WriteThrough, $Security) }
              else { New-Object IO.FileStream($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough) }
        try { $fs.Write($Bytes, 0, $Bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
        if ($BackupPath -and (Test-Path -LiteralPath $full)) { Copy-Item -LiteralPath $full -Destination $BackupPath -Force }
        if (-not [Wtf.NativeFile]::MoveFileEx($tmp, $full, 0x1 -bor 0x8)) {
            throw (New-Object ComponentModel.Win32Exception ([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Write-RestrictedFile {
    <#
    Writes UTF-8 (no BOM) text to a file that is SYSTEM/Administrators-only before any byte is
    written, replacing an existing file atomically (see Write-AtomicBytes).
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Content, [switch]$SkipAcl, [string]$BackupPath)
    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($Content)
    $sec = if ($SkipAcl) { $null } else { New-AdminOnlySecurity }
    Write-AtomicBytes -Path $Path -Bytes $bytes -Security $sec -BackupPath $BackupPath
}

function Write-Utf8File {
    <# UTF-8 (no BOM), replaced atomically; the file gets the folder's inherited ACL. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Content)
    Write-AtomicBytes -Path $Path -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($Content))
}

function Get-WriteTypeRight {
    <#
    The rights that let a principal change a file or folder, or what is in it: write data, append, write
    attributes, delete, delete children, change permissions, take ownership. Read-only rights (which Modify and
    FullControl also contain) are left out, so an entry that only lets someone read is not a problem.
    #>
    $all = [Security.AccessControl.FileSystemRights]'Write, Modify, FullControl, ChangePermissions, TakeOwnership, Delete, CreateFiles, AppendData, DeleteSubdirectoriesAndFiles'
    [Security.AccessControl.FileSystemRights]([int]$all -band -bnot [int][Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize')
}

function Test-AdminOnlyAcl {
    <#
    True when only SYSTEM/Administrators (and TrustedInstaller) can write the path or change its ACL:
    no other principal has a write-type Allow entry, and the owner (who can always rewrite the ACL)
    is one of them too. Returns $false with -Reason set (via -Explain) for diagnostics.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Explain)
    $allowed = $script:AdminSids + 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $writeRights = Get-WriteTypeRight
    $acl = Get-Acl -LiteralPath $Path
    $owner = try { (New-Object Security.Principal.NTAccount $acl.Owner).Translate([Security.Principal.SecurityIdentifier]).Value } catch { "$($acl.Owner)" }
    if ($owner -notin $allowed) { if ($Explain) { return "owned by $($acl.Owner)" }; return $false }
    foreach ($r in $acl.Access) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        $sid = try { $r.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { "$($r.IdentityReference)" }
        if ($sid -in $allowed -or $sid -eq 'S-1-3-0') { continue }   # CREATOR OWNER only applies to new children
        if (($r.FileSystemRights -band $writeRights) -ne 0) { if ($Explain) { return "$($r.IdentityReference) has $($r.FileSystemRights)" }; return $false }
    }
    if ($Explain) { return '' }
    $true
}

function Get-AdminEquivalentSid {
    <# SIDs that are effectively administrators here: SYSTEM, Administrators, TrustedInstaller, direct members of the local Administrators group, and the current user when elevated. #>
    $s = New-Object System.Collections.Generic.HashSet[string]
    foreach ($x in @($script:AdminSids) + 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464') { [void]$s.Add($x) }
    try { foreach ($m in @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)) { [void]$s.Add($m.SID.Value) } } catch { Write-Verbose "Local Administrators members not listed: $_" }
    if (Test-WtfElevated) { [void]$s.Add([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) }
    $s
}

function Find-ServiceTrustProblem {
    <#
    Everything a SYSTEM service runs or reads must be changeable by administrators only, or a user
    could get code run as SYSTEM (replace a script, edit telegraf.conf's exec commands...).
    -Path: folders checked with every file and folder in them (owner and write-type entries; links
    are reported, never followed). -Ancestors: also the folders above them, where only rights that
    allow replacing what is below count (delete, delete-child, change permissions, take ownership,
    owner): creating new files in C:\ProgramData, say, is normal and harmless.
    Returns @{ Path; Problem; Scope = 'tree' | 'ancestor' } objects; none means OK.
    #>
    param([Parameter(Mandatory)][string[]]$Path, [switch]$Ancestors, $AdminSid = (Get-AdminEquivalentSid))
    $admins = $AdminSid
    $sidOf = { param($id) try { $id.Translate([Security.Principal.SecurityIdentifier]).Value } catch { "$id" } }
    $treeRights = Get-WriteTypeRight
    $ancRights = [Security.AccessControl.FileSystemRights]'Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership'
    $check = {
        param([string]$p, $rights, [string]$scope)
        $acl = Get-Acl -LiteralPath $p
        $owner = & $sidOf (New-Object Security.Principal.NTAccount $acl.Owner)
        if (-not $admins.Contains($owner)) { [pscustomobject]@{ Path = $p; Problem = "owned by $($acl.Owner)"; Scope = $scope } }
        foreach ($r in $acl.Access) {
            if ($r.AccessControlType -ne 'Allow' -or ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
            $sid = & $sidOf $r.IdentityReference
            if ($admins.Contains($sid) -or $sid -eq 'S-1-3-0') { continue }        # CREATOR OWNER: new children only
            if (($r.FileSystemRights -band $rights) -ne 0) { [pscustomobject]@{ Path = $p; Problem = "$($r.IdentityReference) has $($r.FileSystemRights)"; Scope = $scope } }
        }
    }
    $seen = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($root in $Path) {
        $full = [IO.Path]::GetFullPath($root).TrimEnd('\')
        if (Test-Path -LiteralPath $full) {
            $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push($full)
            while ($stack.Count) {
                $p = $stack.Pop()
                if (-not $seen.Add($p)) { continue }
                $item = Get-Item -LiteralPath $p -Force
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { [pscustomobject]@{ Path = $p; Problem = 'is a link or junction'; Scope = 'tree' }; continue }
                & $check $p $treeRights 'tree'
                if ($item.PSIsContainer) { foreach ($c in [IO.Directory]::EnumerateFileSystemEntries($p)) { $stack.Push($c) } }
            }
        }
        if ($Ancestors) {
            $a = Split-Path -Parent $full
            while ($a) {
                if ($seen.Add($a) -and (Test-Path -LiteralPath $a)) { & $check $a $ancRights 'ancestor' }
                $next = Split-Path -Parent $a; if ($next -eq $a) { break }; $a = $next
            }
        }
    }
}

function Protect-ServiceFile {
    <# Gives files the admin-only ACL with Administrators as owner (a copied file is owned by whoever copied it). #>
    param([Parameter(Mandatory)][string[]]$Path)
    foreach ($p in $Path) { if (Test-Path -LiteralPath $p -PathType Leaf) { Set-Acl -LiteralPath $p -AclObject (New-AdminOnlySecurity) } }
}

function New-ProtectedInstallDirectory {
    <#
    Creates $Path and any missing parents with the admin-only ACL (never inheriting, e.g. the
    CREATOR OWNER entry of Program Files). An existing directory is accepted only if it is already
    admin-only, or -Repair is given (it is recorded as ours, e.g. made by an older version), in which
    case it and its children get the admin-only ACL. Returns $null on success, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Repair)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $missing = New-Object System.Collections.Generic.List[string]
    $p = $full
    while ($p -and -not (Test-Path -LiteralPath $p)) { $missing.Insert(0, $p); $p = Split-Path -Parent $p }
    foreach ($m in $missing) { New-DirectoryWithSecurity $m (New-AdminOnlySecurity -Directory) }
    if ($missing.Count) { return $null }
    $why = Test-AdminOnlyAcl -Path $full -Explain
    if (-not $why) { return $null }
    if (-not $Repair) { return $why }
    Set-Acl -LiteralPath $full -AclObject (New-AdminOnlySecurity -Directory)
    foreach ($c in Get-ChildItem -LiteralPath $full -Recurse -Force) {
        if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$($c.FullName) is a link or junction" }
        Set-Acl -LiteralPath $c.FullName -AclObject (New-AdminOnlySecurity -Directory:$c.PSIsContainer)
    }
    Test-AdminOnlyAcl -Path $full -Explain
}

function Move-SetupReport {
    <#
    Incident reports that earlier versions wrote to the setup folder (<Output>\incidents) go to the admin-only
    <DataRoot>\incidents: that folder is readable by Users, and is replaced or removed by an install.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Output, [Parameter(Mandatory)][string]$DataRoot)
    $full = [IO.Path]::GetFullPath($Output).TrimEnd('\')
    $reports = Join-Path $full 'incidents'
    if (-not [IO.Directory]::Exists($reports)) { return $null }
    if (Find-ReparsePointInPath -Path $reports) { return "$reports is a link or junction" }
    $to = Join-Path $DataRoot 'incidents'
    $why = New-ProtectedInstallDirectory -Path $to
    if ($why) { return "Cannot prepare ${to}: $why" }
    $dest = Join-Path $to ('from-setup-folder-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
    if ([IO.Path]::GetPathRoot($reports) -eq [IO.Path]::GetPathRoot($to)) { [IO.Directory]::Move($reports, $dest) }
    else { Copy-Item -LiteralPath $reports -Destination $dest -Recurse; Remove-SafePath -Path $reports -Under @($full) }
    # They keep the permissions they had. New-ProtectedInstallDirectory -Repair is not enough: it leaves a folder alone
    # that only administrators can change, also when every user can read it (as get.ps1 leaves the setup folder).
    foreach ($e in @(Get-Item -LiteralPath $dest -Force) + @(Get-ChildItem -LiteralPath $dest -Recurse -Force)) {
        if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "Cannot protect ${dest}: $($e.FullName) is a link or junction" }
        Set-Acl -LiteralPath $e.FullName -AclObject (New-AdminOnlySecurity -Directory:$e.PSIsContainer)
    }
    $null
}

function Initialize-OutputDirectory {
    <#
    The folder install.ps1 and rescan-hardware.ps1 write generated files to (-OutputDir; default:
    Get-DefaultOutputDirectory). Call it before writing and again after the last write (a new file is owned by its
    creator). By place:
    - inside the install's tree (the setup folder the tray runs elevated), it and every file in it get the setup
      folder's own permissions: readable by Users, changeable only by SYSTEM and Administrators, owned by
      Administrators (New-PublicReadDirectory). Program Files' CREATOR OWNER entry would otherwise give the account
      that ran the installer full control, and the tray refuses that setup folder; with no read access at all, the
      tray (which runs as the user) cannot check it and fails. With -DataRoot, old incident reports in it are moved
      out first (Move-SetupReport);
    - <DataRoot>\output (an install from a Windows Installer package): Initialize-DataOutputDirectory;
    - elsewhere it only creates the folder.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$InstallRoot, [string]$DataRoot)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($DataRoot -and $full -ieq (Join-Path ([IO.Path]::GetFullPath($DataRoot).TrimEnd('\')) 'output')) { return (Initialize-DataOutputDirectory -Path $full) }
    $root = if ($InstallRoot) { [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\') + '\' } else { $null }
    if (-not $root -or -not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        New-Item -ItemType Directory -Force -Path $full | Out-Null; return $null
    }
    if ($DataRoot) { $why = Move-SetupReport -Output $full -DataRoot $DataRoot; if ($why) { return $why } }
    New-PublicReadDirectory -Path $full
}

function Initialize-DataOutputDirectory {
    <#
    <DataRoot>\output: administrators only (telegraf.conf names the InfluxDB address and account, hardware-profile.json
    every device), except the three dashboard files, which Users may read, and the folder, which they may list: importing
    a dashboard by hand is an upload from a browser, which is not elevated. They hold panel definitions with the PC's
    name and device names, no address or credential.
    Everyone may create folders in C:\ProgramData. So a data folder that others could change is taken over first, and an
    'output' already in such a folder is refused: install.ps1 builds the service's configuration from these files.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-WtfElevated)) { return 'only administrators can write there' }
    $link = Find-ReparsePointInPath -Path $Path
    if ($link) { return "$link is a link or junction" }
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent) -or -not (Test-AdminOnlyAcl -Path $parent)) {
        if (Test-Path -LiteralPath $Path) { return "$parent could be changed by non-administrators, so the files in $Path cannot be trusted; delete that folder and run this again" }
        $null = New-RestrictedDirectory -Path $parent
    }
    $folder = Add-UsersFolderRead (New-AdminOnlySecurity -Directory)
    if (-not (Test-Path -LiteralPath $Path)) { New-DirectoryWithSecurity $Path $folder; return $null }
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -Force)
    $link = $items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
    if ($link) { return "$($link.FullName) is a link or junction" }
    Set-Acl -LiteralPath $Path -AclObject $folder
    foreach ($i in $items) {
        $readable = -not $i.PSIsContainer -and $i.DirectoryName -ieq $Path -and $i.Name -in 'dashboard.json', 'overview.json', 'case-display.json'
        Set-Acl -LiteralPath $i.FullName -AclObject $(if ($readable) { New-PublicReadSecurity } else { New-AdminOnlySecurity -Directory:$i.PSIsContainer })
    }
    $null
}

# ------------------------------------------------------------------ the installed setup folder (the tray's installer)
function Test-PackageEntry([string]$RelativePath) {
    # Part of a release: under one of its top-level names, and not a deploy\...\.env (the file people make from .env.example, with passwords).
    $parts = $RelativePath.Split('\')
    if ($parts[0] -notin $script:PackageEntries) { return $false }
    -not @($parts | Where-Object { $_ -like '.env*' -and $_ -ne '.env.example' }).Count
}

function Set-SetupFolderAccess {
    <#
    Gives a setup folder its permissions: Users read and execute (the tray, which is not elevated, checks every file in it
    before it starts anything from it), only SYSTEM and Administrators change, owned by Administrators.
    A file that is not part of a release (one someone added, or a deploy\...\.env with passwords) stays closed: Users may
    see that it is there and who can change it, which is what the tray checks, but not read it.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    $items = @(Get-ChildItem -LiteralPath $full -Recurse -Force)
    $link = $items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
    if ($link) { return "$($link.FullName) is a link or junction" }
    # The deepest first, the folder itself last: a folder's new entries reach what still inherits in it, and by then nothing does.
    foreach ($i in $items | Sort-Object { $_.FullName.Length } -Descending) {
        $rel = $i.FullName.Substring($full.Length + 1)
        $public = $rel -match '^output(\\|$)' -or (Test-PackageEntry $rel)
        $sec = if ($public) { New-PublicReadSecurity -Directory:$i.PSIsContainer }
            elseif ($i.PSIsContainer) { Add-UsersFolderRead (New-AdminOnlySecurity -Directory) }
            else {
                $f = New-AdminOnlySecurity
                $f.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadPermissions, ReadAttributes', 'Allow')))
                $f
            }
        Set-Acl -LiteralPath $i.FullName -AclObject $sec
    }
    Set-Acl -LiteralPath $full -AclObject (New-PublicReadSecurity -Directory)
    $null
}

function Restore-InterruptedSetupFolder {
    <#
    What a killed run left in the install root: a setup folder that was moved aside is put back when none took its place;
    then what is left of setup.new-* and setup.old-* is deleted (get.ps1's have 6 digits, the installer's 8).
    #>
    param([Parameter(Mandatory)][string]$InstallRoot)
    $root = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\'); $dest = Join-Path $root 'setup'
    $left = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^setup\.(new|old)-[0-9a-f]{6,8}$' })
    if (-not (Test-Path -LiteralPath $dest)) {
        $back = $left | Where-Object { $_.Name -like 'setup.old-*' } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if ($back) { [IO.Directory]::Move($back.FullName, $dest); $left = @($left | Where-Object { $_.FullName -ne $back.FullName }) }
    }
    foreach ($l in $left) { Remove-SafePath -Path $l.FullName -Under @($InstallRoot) }
}

function New-SetupFolderStep([string]$Directory) {
    # Directory: what the tray runs from. Old: the setup folder moved aside, put back at Home on a rollback. Created: the
    # folder this step made, the only one a rollback may delete. Kept: why a folder at setup was left alone.
    [pscustomobject]@{ Directory = $Directory; Old = $null; Home = $null; Created = $null; Changed = $false; Kept = $null }
}

function Test-SetupFolderOurs([string]$Path) {
    (Test-Path -LiteralPath (Join-Path $Path 'install.ps1')) -and (Test-Path -LiteralPath (Join-Path $Path 'VERSION'))
}

function Update-SetupFolder {
    <#
    The tray runs the installer elevated (Settings, Pause, benchmarks), so it records a setup folder only
    administrators can change: <InstallRoot>\setup, where get.ps1 extracts a release. An install or upgrade
    run from another folder (a download, a repository checkout) copies the package it runs from there, so
    the tray never points at a folder its user can change, and never at an older installer. Only files of a
    release are copied: Users may read the copy (Set-SetupFolderAccess). Run from the setup folder itself,
    nothing is copied, but a folder closed to Users (as installs up to 1.13.1 left it) is opened for reading.
    Part of the install transaction: the folder it replaces is moved aside and put back by
    Undo-SetupFolderUpdate, deleted by Complete-SetupFolderUpdate. Recovers what a killed run left first.
    -DataRoot: old incident reports in the folder are moved there before it is opened or replaced.
    Returns a step object (New-SetupFolderStep); throws when the folder cannot be prepared.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$InstallRoot, [string]$DataRoot)
    $parent = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $dest = Join-Path $parent 'setup'
    $src = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    Restore-InterruptedSetupFolder -InstallRoot $InstallRoot
    $step = New-SetupFolderStep $dest
    if ($src -eq $dest) {
        if (-not (Test-UsersCanRead $dest)) {
            if ($DataRoot) { $why = Move-SetupReport -Output (Join-Path $dest 'output') -DataRoot $DataRoot; if ($why) { throw $why } }
            $why = Set-SetupFolderAccess -Path $dest
            if ($why) { throw "Cannot make $dest readable for the tray: $why" }
        }
        return $step
    }
    $items = @(Get-ChildItem -LiteralPath $src -Recurse -Force)
    foreach ($e in $items) {
        if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Cannot copy the installer to ${dest}: $($e.FullName) is a link or junction." }
    }
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $new = Join-Path $parent "setup.new-$id"
    $why = New-ProtectedInstallDirectory -Path $new
    if ($why) { throw "Cannot prepare ${new}: $why" }
    try {
        # The package as it runs, without what it generated (output), hidden folders (.git) or files someone added.
        foreach ($e in $items | Where-Object { -not $_.PSIsContainer }) {
            $rel = $e.FullName.Substring($src.Length + 1)
            if (-not (Test-PackageEntry $rel)) { continue }
            $to = Join-Path $new $rel
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            [IO.File]::Copy($e.FullName, $to)
        }
        $why = Set-SetupFolderAccess -Path $new                         # owned by Administrators, whoever copied them
        if ($why) { throw "Cannot protect ${new}: $why" }
        if (Test-Path -LiteralPath $dest) {
            if (Find-ReparsePointInPath -Path $dest) { throw "$dest is a link or junction." }
            if (-not (Test-SetupFolderOurs $dest)) { throw "$dest is not an earlier wintelefluxana setup folder: not replaced." }
            if ($DataRoot) { $why = Move-SetupReport -Output (Join-Path $dest 'output') -DataRoot $DataRoot; if ($why) { throw $why } }
            $step.Old = Join-Path $parent "setup.old-$id"; $step.Home = $dest
            [IO.Directory]::Move($dest, $step.Old)
        }
        [IO.Directory]::Move($new, $dest)
    } catch {
        if (Test-Path -LiteralPath $new) { Remove-SafePath -Path $new -Under @($InstallRoot) }
        if ($step.Old -and -not (Test-Path -LiteralPath $dest) -and (Test-Path -LiteralPath $step.Old)) { [IO.Directory]::Move($step.Old, $dest) }
        throw
    }
    $step.Created = $dest
    $step.Changed = $true
    $step
}

function Switch-SetupFolderToPackage {
    <#
    An install run from a Windows Installer package: the tray runs the package's own folder, and an <InstallRoot>\setup
    from an earlier install (get.ps1, the ZIP) is retired, so no second, older installer stays on the PC. Same
    transaction as Update-SetupFolder: moved aside here, put back by Undo-SetupFolderUpdate, deleted by
    Complete-SetupFolderUpdate. Nothing here writes to, moves or deletes the package's folder: Windows Installer owns it.
    A folder at setup that is not ours, or a link, is left alone and named in Kept.
    #>
    param([Parameter(Mandatory)][string]$PackageFolder, [Parameter(Mandatory)][string]$InstallRoot, [string]$DataRoot)
    $root = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $setup = Join-Path $root 'setup'
    $step = New-SetupFolderStep ([IO.Path]::GetFullPath($PackageFolder).TrimEnd('\'))
    if (Test-PathOverlap $step.Directory $setup) { throw "The package's folder $($step.Directory) and $setup overlap; nothing was moved." }
    Restore-InterruptedSetupFolder -InstallRoot $InstallRoot
    if (-not (Test-Path -LiteralPath $setup)) { return $step }
    if (Find-ReparsePointInPath -Path $setup) { $step.Kept = "$setup is a link or junction"; return $step }
    if (-not (Test-SetupFolderOurs $setup)) { $step.Kept = "$setup is not an earlier wintelefluxana setup folder"; return $step }
    if ($DataRoot) { $why = Move-SetupReport -Output (Join-Path $setup 'output') -DataRoot $DataRoot; if ($why) { throw $why } }
    $old = Join-Path $root "setup.old-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try { [IO.Directory]::Move($setup, $old) } catch { throw "Could not move the earlier setup folder $setup aside (a program or window may have it open: close it and try again): $($_.Exception.Message)" }
    $step.Old = $old; $step.Home = $setup; $step.Changed = $true
    $step
}

function Test-PathOverlap([string]$A, [string]$B) {
    # The same folder, or one inside the other.
    $x = [IO.Path]::GetFullPath($A).TrimEnd('\') + '\'; $y = [IO.Path]::GetFullPath($B).TrimEnd('\') + '\'
    $x.StartsWith($y, [StringComparison]::OrdinalIgnoreCase) -or $y.StartsWith($x, [StringComparison]::OrdinalIgnoreCase)
}

function Undo-SetupFolderUpdate {
    <# Puts back the setup folder that was moved aside, after removing the one this step created (and only that one). #>
    param([Parameter(Mandatory)]$Step, [Parameter(Mandatory)][string]$InstallRoot)
    if ($Step.Created -and (Test-Path -LiteralPath $Step.Created)) { Remove-SafePath -Path $Step.Created -Under @($InstallRoot) }
    if ($Step.Old -and (Test-Path -LiteralPath $Step.Old)) { [IO.Directory]::Move($Step.Old, $Step.Home) }
}

function Complete-SetupFolderUpdate {
    <# After the commit: deletes the setup folder that was moved aside. #>
    param([Parameter(Mandatory)]$Step, [Parameter(Mandatory)][string]$InstallRoot)
    if ($Step.Old -and (Test-Path -LiteralPath $Step.Old)) { Remove-SafePath -Path $Step.Old -Under @($InstallRoot) }
}

# ------------------------------------------------------------------ path safety
function Test-SafeRemovalPath {
    <#
    True only for paths that are safe to delete recursively: absolute, local, not a drive root,
    not a system or profile directory (or a parent of one), and at least two levels deep.
    Pass -Under to also require the path to sit inside one of the given roots.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path, [string[]]$Under)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path -match '[*?]' -or $Path -notmatch '^[A-Za-z]:\\') { return $false }   # fully qualified local paths only (not UNC, not drive-relative 'C:x')
    if ($Path.Substring(2).Contains(':')) { return $false }                           # alternate data stream syntax (file:stream)
    if ($Path -match '^\\\\[?.]\\') { return $false }                                 # device / long-path prefixes
    if (Find-ReparsePointInPath -Path $Path) { return $false }                        # reached through a junction or link
    try { $full = [IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $false }
    if (-not [IO.Path]::IsPathRooted($Path) -or $full -notmatch '^[A-Za-z]:\\') { return $false }
    if (($full.Substring(3).Split('\') | Where-Object { $_ }).Count -lt 2) { return $false }
    $protected = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:ProgramW6432,
        $env:USERPROFILE, $env:PUBLIC, $env:APPDATA, $env:LOCALAPPDATA, (Split-Path -Parent $env:USERPROFILE),
        (Join-Path $env:SystemDrive 'Users'), (Join-Path $env:SystemDrive 'Windows'), (Join-Path $env:SystemDrive 'Program Files'),
        (Join-Path $env:SystemDrive 'Program Files (x86)'), (Join-Path $env:SystemDrive 'ProgramData')) |
        Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }
    foreach ($p in $protected) {
        if ($full -ieq $p) { return $false }
        if ($p.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }   # parent of a protected dir
    }
    if ($full.StartsWith([IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if ($Under) {
        $inside = $false
        foreach ($root in $Under) {
            $r = [IO.Path]::GetFullPath($root).TrimEnd('\')
            if ($full -ieq $r -or $full.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)) { $inside = $true }
        }
        if (-not $inside) { return $false }
    }
    $true
}

function Get-WingetPath {
    <#
    The full path of Windows' own winget.exe, or $null. Never the one PATH finds: that is an alias in a folder the
    user can write to, and this is run elevated. Only the one in the App Installer package's folder, inside
    Program Files\WindowsApps (which only Windows changes), validly signed by Microsoft.
    #>
    param([object[]]$Package = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue), [string]$AppsRoot = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsApps'))
    foreach ($p in $Package | Sort-Object { [version]"$($_.Version)" } -Descending) {
        if ("$($p.PackageFamilyName)" -cne 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -or -not $p.InstallLocation) { continue }
        $dir = [IO.Path]::GetFullPath("$($p.InstallLocation)")
        if ((Split-Path -Parent $dir) -ine $AppsRoot) { continue }
        $exe = Join-Path $dir 'winget.exe'
        if (-not [IO.File]::Exists($exe)) { continue }
        $s = Get-AuthenticodeSignature -LiteralPath $exe
        if ("$($s.Status)" -eq 'Valid' -and $s.SignerCertificate.Subject -cmatch '(^|, )O=Microsoft Corporation(,|$)') { return $exe }
    }
    $null
}

function Invoke-Winget {
    <# Runs Windows' own winget (Get-WingetPath) with its output on screen; returns the exit code. #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    $exe = Get-WingetPath
    if (-not $exe) { throw 'WinGet (App Installer) is not available on this PC.' }
    $ErrorActionPreference = 'Continue'
    & $exe @Arguments | Out-Host
    [int]$LASTEXITCODE
}

function Find-ReparsePointInPath {
    <#
    The first existing component of $Path (itself or an ancestor, below the drive root) that is a
    junction, symbolic link or other reparse point; $null if none. Through one of those, a path that
    looks like it is inside a project folder can really be somewhere else.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    while ($p -and $p.Length -gt 3) {
        if ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) {
            if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) { return $p }
        }
        $p = [IO.Path]::GetDirectoryName($p)
    }
    $null
}

function Remove-TreeNoFollow {
    # Deletes a folder tree without ever entering a junction or symbolic link: links are removed
    # as links. (Remove-Item -Recurse in Windows PowerShell 5.1 can delete through a junction.)
    param([Parameter(Mandatory)][string]$Directory)
    foreach ($e in [IO.Directory]::GetFileSystemEntries($Directory)) {
        $a = [IO.File]::GetAttributes($e)
        if ($a -band [IO.FileAttributes]::ReparsePoint) {
            if ($a -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($e, $false) } else { [IO.File]::Delete($e) }
        } elseif ($a -band [IO.FileAttributes]::Directory) {
            Remove-TreeNoFollow -Directory $e
        } else {
            if ($a -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($e, ($a -band -bnot [IO.FileAttributes]::ReadOnly)) }
            [IO.File]::Delete($e)
        }
    }
    [IO.Directory]::Delete($Directory, $false)
}

# Names wintelefluxana creates in its folders. Anything else there is not ours to delete.
$script:OwnedNames = @{
    InstallDir = '^(telegraf\.exe|hwinfo-telegraf-plugin\.exe|Watch-ConfigChanges\.ps1|ConfigSnapshot\.psm1|Sync-EventLog\.ps1|EventLog\.psm1|Get-CollectionEvent\.ps1|Get-DowntimeEvent\.ps1|\..+\.tmp)$'
    DataDir    = '^(telegraf\.conf|influxdb-ca\.pem|hardware-profile\.json|config-state\.json(\.tmp)?|eventlog-state\.json(\.tmp)?|downtime-state\.json|logs|backups|buffer|\..+\.tmp)$'
}

function Get-UnownedEntry {
    <# Names in an install or data folder that wintelefluxana did not create (empty if none or missing). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][ValidateSet('InstallDir', 'DataDir')][string]$Kind)
    if (-not [IO.Directory]::Exists($Path)) { return }
    @(Get-ChildItem -LiteralPath $Path -Force | Where-Object { $_.Name -notmatch $script:OwnedNames[$Kind] } | ForEach-Object { $_.Name })
}

function Remove-SafePath {
    <#
    Recursive delete guarded by Test-SafeRemovalPath (which also refuses paths reached through a
    junction or link); never follows links inside the tree. Throws instead of deleting an unsafe path.
    #>
    param([Parameter(Mandatory)][string]$Path, [string[]]$Under)
    if (-not (Test-SafeRemovalPath -Path $Path -Under $Under)) { throw "Refusing to delete '$Path': not a safe, project-owned path." }
    $full = [IO.Path]::GetFullPath($Path)
    if ([IO.Directory]::Exists($full)) { Remove-TreeNoFollow -Directory $full }
    elseif ([IO.File]::Exists($full)) { [IO.File]::Delete($full) }
}

function Invoke-BackupPrune {
    <#
    Upgrade backups (<BackupsDir>\yyyyMMdd-HHmmss): keeps the newest -Keep folders, and the program
    files (*.exe, ~350 MB with Telegraf) only in the newest -KeepPrograms of them. Only the newest
    backup can still be needed to roll back the programs (the version just replaced; older versions
    are pinned downloads); older ones keep the small files (config, profile, scripts). Never follows
    links; other folders (legacy-*) are left alone. Returns the paths removed.
    #>
    param([Parameter(Mandatory)][string]$BackupsDir, [int]$Keep = 3, [int]$KeepPrograms = 1)
    if (-not (Test-Path -LiteralPath $BackupsDir -PathType Container)) { return }
    $dirs = @(Get-ChildItem -LiteralPath $BackupsDir -Directory -Force | Where-Object { $_.Name -match '^\d{8}-\d{6}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Sort-Object Name -Descending)
    foreach ($d in @($dirs | Select-Object -Skip $Keep)) { Remove-SafePath -Path $d.FullName -Under $BackupsDir; $d.FullName }
    foreach ($d in @($dirs | Select-Object -First $Keep | Select-Object -Skip $KeepPrograms)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -Force -Filter '*.exe' | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })) {
            [IO.File]::Delete($f.FullName); $f.FullName
        }
    }
}

# ------------------------------------------------------------------ native processes
function ConvertTo-WindowsArgument {
    <#
    Quotes one argument so that the program's standard argv parsing (CommandLineToArgvW / the MSVC
    runtime) gets it back unchanged: quotes become \", backslashes before a quote or the closing
    quote are doubled, and the whole is wrapped in quotes if it has spaces, tabs or quotes.
    #>
    param([AllowEmptyString()][string]$Value)
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object Text.StringBuilder; [void]$sb.Append('"'); $bs = 0
    foreach ($c in $Value.ToCharArray()) {
        if ($c -eq '\') { $bs++; continue }
        if ($c -eq '"') { [void]$sb.Append([char]'\', 2 * $bs + 1).Append([char]'"') } else { [void]$sb.Append([char]'\', $bs).Append($c) }
        $bs = 0
    }
    [void]$sb.Append([char]'\', 2 * $bs).Append([char]'"')
    $sb.ToString()
}

function Invoke-Native {
    <#
    Runs a native program. Windows PowerShell 5.1 turns anything a program writes to stderr into an
    error record, which $ErrorActionPreference = 'Stop' makes fatal - and Telegraf writes normal
    warnings ("W! ...") to stderr. So run with 'Continue', capture everything, and judge by exit code.
    #>
    param([Parameter(Mandatory)][string]$Exe, [string[]]$Arguments, [string]$What = $Exe, [switch]$Quiet)
    # The command line is built here (ConvertTo-WindowsArgument), not by PowerShell: Windows
    # PowerShell 5.1 does not escape quotes inside arguments, so a value like a service binPath
    # ("C:\Program Files\...\telegraf.exe" --config "...") would reach the program split apart.
    $file = if ([IO.Path]::IsPathRooted($Exe)) { $Exe } else { (Get-Command $Exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $file
    $psi.Arguments = (@($Arguments) | Where-Object { $null -ne $_ } | ForEach-Object { ConvertTo-WindowsArgument "$_" }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()   # both at once: no pipe deadlock
        $p.WaitForExit(); $code = $p.ExitCode
        $out = @(($so.Result + $se.Result) -split '\r?\n' | Where-Object { $_ -ne '' })
    } finally { $p.Dispose() }
    if ($code -ne 0) {
        if (-not $Quiet) { $out | Where-Object { $_ -match '\S' } | Select-Object -Last 15 | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow } }
        throw "$What failed (exit code $code)."
    }
    $out
}

function Get-TelegrafInputName {
    <# Input plugin names in a Telegraf config ([[inputs.x]] tables), each once, in order. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Config)
    @([regex]::Matches($Config, '(?m)^\s*\[\[inputs\.([A-Za-z0-9_]+)\]\]') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
}

function Get-TelegrafTestError {
    <#
    Per-input errors from "telegraf --test" output. --test exits 0 even when inputs fail, so the
    E! lines are the only signal: "[inputs.x] ..." from a gather and "[agent] Starting input
    inputs.x: ..." from a service input that could not start. Returns @{ Input; Message } objects.
    #>
    param([AllowEmptyCollection()][string[]]$Lines = @())
    foreach ($l in $Lines) {
        if ($l -cmatch '\sE!\s+\[inputs\.([A-Za-z0-9_]+)(?:::[^\]]+)?\]\s*(.*)$') { [pscustomobject]@{ Input = $Matches[1]; Message = $Matches[2].Trim() } }
        elseif ($l -cmatch '\sE!\s+\[agent\]\s+Starting input inputs\.([A-Za-z0-9_]+):\s*(.*)$') { [pscustomobject]@{ Input = $Matches[1]; Message = $Matches[2].Trim() } }
    }
}

function Get-DeliveryCheckQuery {
    <#
    InfluxQL for install verification. Data alone could come from another collector on the same PC
    (an existing Telegraf), so delivery counts only when THIS collector's internal statistics -
    tagged wtf_collector by the generated config - show its HWiNFO plugin gathering, and arrived
    through the same output. Returns @{ Marker; Data } queries for the last -Seconds.
    #>
    param([Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][int]$Seconds, [string]$Collector = 'wintelefluxana')
    $hostRx = ('^' + [regex]::Escape($HostName) + '$') -replace '/', '\/'
    $w = """host"" =~ /(?i)$hostRx/ AND time > now() - ${Seconds}s"
    @{
        Marker = "SELECT max(""metrics_gathered"") FROM ""internal_gather"" WHERE $w AND ""wtf_collector"" = '$($Collector.Replace("'", "\'"))' AND ""alias"" = 'hwinfo'"
        Data   = "SELECT count(*) FROM ""hwinfo"" WHERE $w"
    }
}

# ------------------------------------------------------------------ dependencies
function Get-WtfDependency {
    <# Pinned metadata for one dependency from dependencies.json. #>
    param([Parameter(Mandatory)][string]$Name, [string]$ManifestPath = (Join-Path $script:RepoRoot 'dependencies.json'))
    $all = (Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json).dependencies
    $d = $all.$Name
    if (-not $d) { throw "Unknown dependency '$Name' in $ManifestPath." }
    $d
}

function Test-CertificateSubjectName {
    <# True when a certificate subject's CN or O is exactly $Name: the same characters, case included (not merely a subject containing it). #>
    param([AllowEmptyString()][string]$Subject, [Parameter(Mandatory)][string]$Name)
    if (-not $Subject) { return $false }
    $lines = try { (New-Object Security.Cryptography.X509Certificates.X500DistinguishedName $Subject).Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines) -split "`r?`n" } catch { @() }
    foreach ($l in $lines) {
        if ($l -match '^\s*(CN|O)=(.*)$') {
            $v = $Matches[2].Trim()
            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }
            if ($v -ceq $Name) { return $true }
        }
    }
    $false
}

function Test-CollectorSigner {
    <#
    True when a certificate is the project's own: its subject's CN or O is exactly -Publisher, and it carries -Eku,
    the ID Azure Artifact Signing puts in every certificate of one certificate profile and in no other. The name
    alone would not do: someone else with the same name can get a valid certificate too. The certificates
    themselves change daily, so there is no thumbprint to compare.
    #>
    param($Certificate, [Parameter(Mandatory)][string]$Publisher, [Parameter(Mandatory)][string]$Eku)
    if (-not $Certificate -or -not (Test-CertificateSubjectName -Subject "$($Certificate.Subject)" -Name $Publisher)) { return $false }
    foreach ($x in $Certificate.Extensions) {
        if ($x -isnot [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]) { continue }
        foreach ($o in $x.EnhancedKeyUsages) { if ($o.Value -ceq $Eku) { return $true } }
    }
    $false
}

function Test-FileSignature {
    <# Fails closed: the file must carry a valid Authenticode signature whose subject contains Publisher. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Publisher)
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notmatch [regex]::Escape($Publisher)) {
        throw "Signature check failed for $(Split-Path -Leaf $Path): status $($sig.Status), signer '$($sig.SignerCertificate.Subject)', expected '$Publisher'."
    }
    $sig.SignerCertificate.Subject
}

function Expand-WtfZip {
    <#
    Unpacks a ZIP with .NET's ZipFile, about twice as fast as Expand-Archive on Windows PowerShell
    5.1 (Grafana, 15,000 files: 14 s instead of 27 s). Every entry is checked to land inside
    Destination first (no "..\" or rooted names), whatever the .NET version does itself.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Destination) { Remove-SafePath -Path $Destination }
    $root = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($e in $zip.Entries) {
            $target = [IO.Path]::GetFullPath([IO.Path]::Combine($root, $e.FullName))
            if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Archive entry '$($e.FullName)' would be written outside $Destination." }
        }
    } finally { $zip.Dispose() }
    [IO.Compression.ZipFile]::ExtractToDirectory($Path, $Destination)
}

function Save-WtfDependency {
    <#
    Downloads a pinned dependency into Directory and verifies it (fail-closed): SHA-256 of the
    download, and the Authenticode publisher of the executable when the entry requires one.
    Returns the path of the executable. -Version other than the pinned one is refused unless
    -AllowUnpinned (then only the signature is checked, and only for signed dependencies).
    #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Directory, [string]$Version, [switch]$AllowUnpinned, [string]$CachePath)
    $d = Get-WtfDependency $Name
    $url = $d.url; $sha = $d.sha256
    if ($Version -and $Version -ne $d.version) {
        if (-not $AllowUnpinned) { throw "$Name $Version is not the pinned version ($($d.version)); pass -AllowUnpinnedTelegraf to use it (signature still verified)." }
        if (-not $d.signature.required) { throw "$Name has no code signature, so only the pinned version ($($d.version)) can be installed." }
        $url = $url.Replace($d.version, $Version); $sha = $null
        Write-Warning "$Name $Version is not pinned: only its code signature will be verified."
    }
    [void][IO.Directory]::CreateDirectory($Directory)
    $file = Join-Path $Directory ([IO.Path]::GetFileName(([uri]$url).AbsolutePath))
    # Optional local cache (tests/CI/offline re-installs): a cached file goes through exactly the same checks.
    if (-not $CachePath -and $env:WTF_DOWNLOAD_CACHE) { $CachePath = Join-Path $env:WTF_DOWNLOAD_CACHE ([IO.Path]::GetFileName($file)) }
    if ($CachePath -and (Test-Path -LiteralPath $CachePath)) { Copy-Item -LiteralPath $CachePath $file -Force }
    else { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file }
    if ($sha) {
        $got = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        if ($got -ne $sha) { throw "$Name download SHA-256 mismatch (got $got, expected $sha). Aborting." }
    }
    $exe = $file
    if ($d.archive -eq 'zip') {
        $x = Join-Path $Directory "$Name-x"
        Expand-WtfZip -Path $file -Destination $x
        $leaf = Split-Path -Leaf $d.executable
        $exe = Get-ChildItem -LiteralPath $x -Recurse -Filter $leaf | Select-Object -First 1 -ExpandProperty FullName
        if (-not $exe) { throw "$leaf not found in the $Name archive." }
    }
    if ($d.signature.required) { $null = Test-FileSignature -Path $exe -Publisher $d.signature.publisher }
    [pscustomobject]@{ Name = $Name; Version = $(if ($Version) { $Version } else { $d.version }); Executable = $exe; Download = $file; Pinned = [bool]$sha }
}

# ------------------------------------------------------------------ benchmark sessions
function Test-BenchmarkSessionId {
    <#
    A benchmark session id as New-BenchmarkSessionId makes it (yyyyMMdd-HHmmss-slug). The elevated
    benchmark scripts build folder names from it, so anything else (a path, "..") is refused.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Id)
    [bool]($Id -and $Id.Length -le 56 -and $Id -cmatch '^\d{8}-\d{6}-[a-z0-9]+(-[a-z0-9]+)*$')
}

# ------------------------------------------------------------------ installation manifest
$script:ManifestSchema = 1
function Get-WtfManifestPath { param([string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana')) Join-Path $DataRoot 'install-manifest.json' }

function Read-WtfManifest {
    param([string]$Path = (Get-WtfManifestPath))
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $m = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($m.product -ne 'wintelefluxana') { throw "$Path is not a wintelefluxana manifest." }
    if ([int]$m.schemaVersion -gt $script:ManifestSchema) { throw "$Path was written by a newer wintelefluxana (manifest schema $($m.schemaVersion)); use that version's uninstall.ps1." }
    $m
}

function New-WtfManifest {
    <# Builds the manifest object. Never pass secrets: only paths, names, versions and settings. #>
    param([string]$Mode = 'remote', [hashtable]$Paths, [object[]]$Services = @(), [object[]]$ScheduledTasks = @(), [string[]]$FirewallRules = @(),
          [hashtable]$Dependencies = @{}, [string[]]$ManagedFiles = @(), [string]$DashboardUid, [hashtable]$Settings = @{}, $Previous,
          [bool]$InstalledFromPackage)      # run from the Windows Installer package's folder: removing the package uninstalls it (msi/scripts)
    $now = [DateTime]::UtcNow.ToString('o')
    [ordered]@{
        schemaVersion  = $script:ManifestSchema
        product        = 'wintelefluxana'
        version        = Get-WtfVersion
        installedAt    = $(if ($Previous -and $Previous.installedAt) { $Previous.installedAt } else { $now })
        updatedAt      = $now
        mode           = $Mode
        paths          = $Paths
        services       = @($Services)
        scheduledTasks = @($ScheduledTasks)
        firewallRules  = @($FirewallRules)
        dependencies   = $Dependencies
        managedFiles   = @($ManagedFiles)
        dashboardUid   = $DashboardUid
        settings       = $Settings
        installedFromPackage = $InstalledFromPackage
    }
}

function Write-WtfManifest {
    param([Parameter(Mandatory)]$Manifest, [string]$Path = (Get-WtfManifestPath), [switch]$SkipAcl, [string]$BackupPath)
    $json = $Manifest | ConvertTo-Json -Depth 10
    if ($json -match '(?i)"(password|token|secret)"\s*:') { throw 'Refusing to write a manifest that contains a credential field.' }
    Write-RestrictedFile -Path $Path -Content $json -SkipAcl:$SkipAcl -BackupPath $BackupPath
}

# ------------------------------------------------------------------ Windows services
function ConvertFrom-ServiceFailureAction {
    <#
    Decodes a service's FailureActions registry value (SERVICE_FAILURE_ACTIONS as stored by the SCM:
    reset period at byte 0, action count at byte 12, then 8 bytes per action from byte 20: type
    0 none / 1 restart / 2 reboot / 3 run command, delay in ms). Trailing "none" actions are dropped,
    as `sc qfailure` does. Returns ResetSeconds and Actions like 'restart/10000'.
    #>
    param([AllowNull()][byte[]]$Bytes)
    if (-not $Bytes -or $Bytes.Length -lt 20) { return [pscustomobject]@{ ResetSeconds = 0; Actions = @() } }
    $count = [BitConverter]::ToInt32($Bytes, 12)
    $names = @{ 0 = ''; 1 = 'restart'; 2 = 'reboot'; 3 = 'run' }
    $actions = @(for ($i = 0; $i -lt $count -and 20 + 8 * $i + 8 -le $Bytes.Length; $i++) {
        $type = [BitConverter]::ToInt32($Bytes, 20 + 8 * $i); $delay = [BitConverter]::ToInt32($Bytes, 24 + 8 * $i)
        $name = if ($names.ContainsKey($type)) { $names[$type] } else { "type$type" }
        if ($name) { "$name/$delay" } else { '/0' }
    })
    $last = $actions.Count - 1; while ($last -ge 0 -and $actions[$last] -eq '/0') { $last-- }
    [pscustomobject]@{ ResetSeconds = [BitConverter]::ToInt32($Bytes, 0); Actions = @(if ($last -ge 0) { $actions[0..$last] }) }
}

function Get-ServiceInfo {
    <#
    Everything about a service that an install changes and a rollback must put back: state, start
    mode (and delayed start), binary path, account, description and recovery actions. $null if absent.
    #>
    param([Parameter(Mandatory)][string]$Name)
    $s = Get-CimInstance Win32_Service -Filter "Name='$($Name -replace "'", "''")'" -ErrorAction SilentlyContinue
    if (-not $s) { return $null }
    $reg = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)" -ErrorAction SilentlyContinue
    $fa = ConvertFrom-ServiceFailureAction $(if ($reg -and $reg.PSObject.Properties['FailureActions']) { [byte[]]$reg.FailureActions })
    [pscustomobject]@{ Name = $s.Name; State = $s.State; StartMode = $s.StartMode; PathName = $s.PathName; Account = $s.StartName
        DelayedAutoStart = [bool]$(if ($reg -and $reg.PSObject.Properties['DelayedAutostart']) { $reg.DelayedAutostart })
        Description = "$($s.Description)"; FailureReset = $fa.ResetSeconds; FailureActions = @($fa.Actions) }
}

function Test-RestorableServiceAccount {
    # Built-in accounts can be set back without a password; a custom account cannot.
    param([string]$Account)
    -not $Account -or $Account -match '^(LocalSystem|NT AUTHORITY\\(LocalService|NetworkService|SYSTEM)|\.\\LocalSystem)$'
}

function Compare-ServiceInfo {
    <# Differences between two Get-ServiceInfo results, in the settings a rollback restores (not State). #>
    param([Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Actual)
    foreach ($p in 'PathName', 'StartMode', 'DelayedAutoStart', 'Account', 'Description', 'FailureReset') {
        if ("$($Expected.$p)" -ne "$($Actual.$p)") { "$p is '$($Actual.$p)', was '$($Expected.$p)'" }
    }
    if ((@($Expected.FailureActions) -join ' ') -ne (@($Actual.FailureActions) -join ' ')) { "recovery actions are '$(@($Actual.FailureActions) -join ' ')', were '$(@($Expected.FailureActions) -join ' ')'" }
}

function Restore-ServiceConfig {
    <#
    Puts back the configuration captured by Get-ServiceInfo (binary, start mode, account, description,
    recovery actions), then re-reads it. Returns the differences that remain (none = fully restored).
    #>
    param([Parameter(Mandatory)]$Previous)
    $name = $Previous.Name
    $start = switch ($Previous.StartMode) { 'Auto' { if ($Previous.DelayedAutoStart) { 'delayed-auto' } else { 'auto' } } 'Manual' { 'demand' } 'Disabled' { 'disabled' } default { 'demand' } }
    $cfg = @('config', $name, 'binPath=', $Previous.PathName, 'start=', $start)
    if ($Previous.Account) { $cfg += @('obj=', $Previous.Account) }
    $null = Invoke-Native 'sc.exe' $cfg 'Restoring the service settings' -Quiet
    $null = Invoke-Native 'sc.exe' @('description', $name, $Previous.Description) 'Restoring the service description' -Quiet
    $actions = if (@($Previous.FailureActions).Count) { @($Previous.FailureActions) -join '/' } else { '' }
    $null = Invoke-Native 'sc.exe' @('failure', $name, 'reset=', "$([int]$Previous.FailureReset)", 'actions=', $actions) 'Restoring the recovery actions' -Quiet
    $now = Get-ServiceInfo $name
    if (-not $now) { return @("service '$name' is gone") }
    @(Compare-ServiceInfo -Expected $Previous -Actual $now)
}

function Get-ServiceConfigPath {
    <# The --config path in a Telegraf service command line. #>
    param([string]$PathName)
    if ($PathName -match '--config\s+"([^"]+)"') { return $Matches[1] }
    if ($PathName -match '--config\s+(\S+)') { return $Matches[1] }
    $null
}

function Get-WtfCollectorService {
    <#
    The registered collector services (Name, PathName), whatever an install named its service or its folders: the
    default name, and any that runs a Telegraf config wintelefluxana generated.
    #>
    Get-CimInstance Win32_Service -ErrorAction Stop |
        Where-Object { $_.Name -eq 'wintelefluxana-telegraf' -or (Test-WintelefluxanaConfig (Get-ServiceConfigPath $_.PathName)) } |
        ForEach-Object { [pscustomobject]@{ Name = $_.Name; PathName = "$($_.PathName)" } }
}

function Test-WintelefluxanaConfig {
    <# True when a telegraf.conf was generated by wintelefluxana (header written by New-TelegrafConfig.ps1). #>
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    $head = Get-Content -LiteralPath $Path -TotalCount 3 -ErrorAction SilentlyContinue
    [bool]($head | Where-Object { $_ -match '^# telegraf\.conf generated by wintelefluxana' })
}

Export-ModuleMember -Function Get-WtfVersion, Get-WtfPackageRegistration, Get-WtfPackage, Get-InstallConflict, Get-DefaultOutputDirectory, Get-DefaultReportDirectory, Initialize-InstallRoot, Set-SetupFolderAccess, Switch-SetupFolderToPackage, Test-PathOverlap, New-DirectoryWithSecurity, Initialize-OutputDirectory, Get-WindowsPowerShellModulePath, Update-SetupFolder, Undo-SetupFolderUpdate, Complete-SetupFolderUpdate, Test-BenchmarkSessionId, Resolve-GrafanaRoot, Expand-WtfZip, Stop-TrayProcess, New-PublicReadSecurity, New-PublicReadDirectory, Write-PublicReadFile, ConvertFrom-SecureStringPlain, ConvertTo-TomlString, ConvertFrom-TomlString, Get-TelegrafSecret,
    Protect-Url, Test-InsecureTransport, New-RestrictedDirectory, Write-RestrictedFile, Write-Utf8File, Write-AtomicBytes, Get-TelegrafLogError, Test-AdminOnlyAcl, New-AdminOnlySecurity, New-ProtectedInstallDirectory, Test-WtfElevated,
    Test-SafeRemovalPath, Remove-SafePath, Invoke-BackupPrune, Get-WingetPath, Invoke-Winget, Find-ReparsePointInPath, Get-UnownedEntry, Invoke-Native, Get-WtfDependency, Test-FileSignature, Test-CertificateSubjectName, Test-CollectorSigner, Save-WtfDependency,
    Get-WtfManifestPath, Read-WtfManifest, New-WtfManifest, Write-WtfManifest, Get-ServiceInfo, ConvertTo-WindowsArgument, ConvertFrom-ServiceFailureAction, Test-RestorableServiceAccount, Compare-ServiceInfo, Restore-ServiceConfig, Get-ServiceConfigPath, Test-WintelefluxanaConfig, Get-WtfCollectorService, Restore-InterruptedSetupFolder,
    Get-TelegrafInputName, Get-TelegrafTestError, Get-DeliveryCheckQuery, Get-AdminEquivalentSid, Find-ServiceTrustProblem, Protect-ServiceFile
