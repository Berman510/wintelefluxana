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
# The name chosen in setup for this PC's data, when it is not Windows' own: everybody may read it (benchmarks and reports
# run without elevation, and the install's settings are for administrators), only administrators can change it.
$script:PcRegistryHive = 'LocalMachine'
$script:PcRegistryKey = 'SOFTWARE\wintelefluxana\Pc'
$script:ReleasesUrl = 'https://github.com/Berman510/wintelefluxana/releases'
# The top level of a release (tools/Build-Release.ps1; a test compares them): what the setup folder is made of.
$script:PackageEntries = @('install.ps1', 'uninstall.ps1', 'setup-influxdb.ps1', 'import-dashboard.ps1', 'rescan-hardware.ps1', 'dependencies.json', 'VERSION',
    'README.md', 'LICENSE', 'THIRD-PARTY-NOTICES.txt', 'SECURITY.md', 'CONTRIBUTING.md', 'scripts', 'docs', 'examples', 'deploy', 'licenses',
    'app', 'collector')      # the 2.0 program packages, in a release that has them (-AppDir, -CollectorDir)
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
    $bad = @(Find-ServiceTrustProblem -Path $r.Folder -Ancestors) | Select-Object -First 1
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
    <#
    .SYNOPSIS
    The password/token wintelefluxana wrote into an installed telegraf.conf (or $null), with what it was given for,
    read from the same InfluxDB output: Urls, Major (1, 2 or 3; 0 = not said), Username, Organization ($null = not said).
    -AllowEmpty: an empty password counts too (an InfluxDB without signing in).
    #>
    param([Parameter(Mandatory)][string]$ConfigPath, [switch]$AllowEmpty)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    $text = '"(?:[^"\\]|\\.)*"'
    $out = $null; $said = 0; $inUrls = $false
    $outputs = @(foreach ($line in [IO.File]::ReadAllLines($ConfigPath)) {
        if ($line -match '^\s*#\s*InfluxDB ([123])\.x') { $said = [int]$Matches[1]; continue }      # New-TelegrafConfig.ps1 writes it above the output
        if ($line -match '^\s*\[') {
            $out = $null; $inUrls = $false
            if ($line -match '^\s*\[\[\s*outputs\.influxdb(_v2)?\s*\]\]') {
                $out = [pscustomobject]@{ Kind = ''; Value = ''; Urls = @(); Major = $(if (-not $Matches[1]) { 1 } elseif ($said -ge 2) { $said } else { 0 }); Username = $null; Organization = $null }
                $out
            }
            $said = 0; continue
        }
        if (-not $out) { continue }
        if ($line -match '^\s*urls\s*=\s*\[') { $inUrls = $true; $line = $line.Substring($Matches[0].Length) }
        if ($inUrls) {      # one line, or one address per line
            $out.Urls += @([regex]::Matches($line, $text) | ForEach-Object { ConvertFrom-TomlString $_.Value })
            if (($line -replace $text, '') -match '\]') { $inUrls = $false }
        }
        elseif ($line -match "^\s*(username|organization)\s*=\s*($text)") { $key = $Matches[1]; $out.$key = ConvertFrom-TomlString $Matches[2] }
        elseif ($line -match "^\s*(password|token)\s*=\s*($text)") { $out.Kind = $Matches[1]; $out.Value = ConvertFrom-TomlString $Matches[2] }
    })
    $outputs | Where-Object { $_.Value -notmatch '^\$\{INFLUX_' -and ($_.Value -or ($AllowEmpty -and $_.Kind -eq 'password')) } | Select-Object -First 1
}

function Get-ServerAddress {
    <#
    One spelling of an http(s) address, to compare two and to show one: scheme://host:port/path with a lower-case host,
    the port always there, and no trailing slash, query, fragment or credentials. '' when it is not such an address.
    localhost, 127.0.0.1 and [::1] stay different: another program can listen on one of them.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Url)
    $u = $null
    if (-not [uri]::TryCreate("$Url".Trim(), [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https') { return '' }
    '{0}://{1}:{2}{3}' -f $u.Scheme, $u.Host.ToLowerInvariant(), $u.Port, $u.AbsolutePath.TrimEnd('/')
}

function Test-SameServer {
    <# Whether a credential given for the one address may go to the other: only to the same scheme, host, port and path. #>
    param([AllowEmptyString()][AllowNull()][string]$Url, [AllowEmptyString()][AllowNull()][string]$Other)
    $a = Get-ServerAddress $Url
    $a -ne '' -and $a -ceq (Get-ServerAddress $Other)
}

function Protect-Url {
    <# Rejects URLs that embed credentials (user:pass@host) so they never reach logs or manifests. #>
    param([Parameter(Mandatory)][string]$Url)
    $u = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https') { throw "Not an http(s) URL$(if ($Url -notmatch '@') { ": '$Url'" })." }      # an @: it may hold a password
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
    The caller sends its token or password to the root, so only redirects to the same scheme, host and port are followed,
    and one from http to https on the same host: the certificate proves it is that host, and the credential would have gone
    to it unencrypted. The port must stay the same, or both be the default one: another port can be another program.
    Throws, naming both addresses, when it is sent anywhere else.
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
    $root = $given = $root.TrimEnd('/')
    $elsewhere = $null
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
            $from = [uri]$health; $next = [uri]::new($from, $res.Location)
            if ($next.Scheme -notin 'http', 'https') { return $null }
            $path = $next.AbsolutePath -replace '/(api/health|login)/?$', '/'
            $root = ($next.GetComponents([UriComponents]::SchemeAndServer, [UriFormat]::UriEscaped) + $path).TrimEnd('/')      # without a user name or password
            $followed = $next.Host -eq $from.Host -and $(
                if ($next.Scheme -eq $from.Scheme) { $next.Port -eq $from.Port }
                else { $next.Scheme -eq 'https' -and ($next.Port -eq $from.Port -or ($next.IsDefaultPort -and $from.IsDefaultPort)) })
            if (-not $followed) { $elsewhere = $root; break }
        }
    } catch { return $null }
    finally { if ($client) { $client.Dispose() } }
    if ($elsewhere) {
        throw "Grafana's address $given leads to another one: $elsewhere. No token or password was sent. If that is your Grafana, give $elsewhere as its address."
    }
    $null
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

function Get-AppProcess {
    <#
    Running copies of the app started from the folder -AppDir (any user's session): Id, SessionId, and Tray (false: a
    setup or settings window). By the program's full path, so nothing else of that name counts.
    #>
    param([Parameter(Mandatory)][string]$AppDir)
    $exe = Join-Path ([IO.Path]::GetFullPath($AppDir).TrimEnd('\')) $script:ProgramKind.app.Executable
    foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='$($script:ProgramKind.app.Executable)'" -ErrorAction SilentlyContinue)) {
        if ("$($proc.ExecutablePath)" -ine $exe) { continue }
        # Its first argument, after the program (quoted or not).
        $tray = "$($proc.CommandLine)" -match '^\s*("[^"]*"|\S+(\s\S+)*?\.exe)\s+tray(\s|$)'
        [pscustomobject]@{ Id = [int]$proc.ProcessId; SessionId = [int]$proc.SessionId; Tray = [bool]$tray }
    }
}

function Get-TrayProcess {
    <#
    Running copies of the tray (any user's session), Id and SessionId: the PowerShell tray started from -TrayDir, by the
    exact script path in its command line, and the app's tray started from -AppDir. -SetupToo: also a setup window of the app.
    #>
    param([string]$TrayDir, [string[]]$AppDir, [switch]$SetupToo)
    if ($TrayDir) {
        $script = [IO.Path]::GetFullPath((Join-Path $TrayDir 'Start-Tray.ps1'))
        foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue)) {
            if ("$($proc.CommandLine)".IndexOf($script, [StringComparison]::OrdinalIgnoreCase) -ge 0) { [pscustomobject]@{ Id = [int]$proc.ProcessId; SessionId = [int]$proc.SessionId } }
        }
    }
    foreach ($dir in @($AppDir | Where-Object { $_ })) { Get-AppProcess -AppDir $dir | Where-Object { $_.Tray -or $SetupToo } | Select-Object Id, SessionId }
}

function Stop-TrayProcess {
    <#
    Ends running copies of the tray (Get-TrayProcess), so an upgrade or removal does not leave old code running, or
    a program in use (Windows does not rename or delete a folder while the app in it runs). A setup window
    of the app is ended only with -SetupToo. The tray holds nothing that needs a clean exit; its icon disappears when
    the pointer passes over it. Returns how many were ended.
    #>
    param([string]$TrayDir, [string[]]$AppDir, [switch]$SetupToo)
    $running = @(Get-TrayProcess @PSBoundParameters | ForEach-Object Id)
    foreach ($id in $running) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    # Stop-Process does not wait: a tray started right after could still find the old one's
    # single-instance lock held, and exit.
    foreach ($id in $running) { Wait-Process -Id $id -Timeout 10 -ErrorAction SilentlyContinue }
    $running.Count
}

function New-RestrictedDirectory {
    <#
    Creates a directory readable only by SYSTEM and Administrators (ACL applied at creation, so
    nothing is ever written into it with a broader ACL). An existing directory gets the same ACL.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$SkipAcl)
    if ($SkipAcl) { [void][IO.Directory]::CreateDirectory($Path); return (Get-Item -LiteralPath $Path) }
    $link = Find-ReparsePointInPath -Path $Path
    if ($link) { throw "Cannot protect ${Path}: $link is a link or junction." }      # the permissions would go to the folder it leads to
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
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Wtf {
    public static class NativeFile {
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        struct Info { public uint Attributes; public long Created, Accessed, Written; public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow; }
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool MoveFileEx(string existing, string replacement, int flags);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle file, out Info info);
        /// <summary>How many names (hard links) the file has.</summary>
        public static int LinkCount(string path) {
            using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                Info i;
                if (!GetFileInformationByHandle(f.SafeFileHandle, out i)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return (int)i.Links;
            }
        }
    }
}
'@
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

function Wait-ServiceRunning {
    <#
    Whether a service that was just started stays up: $false as soon as it is not running. Telegraf writes "[agent] Config:"
    once it has loaded its config, and then starts its outputs and inputs; one that fails there ends the program within a
    moment. So the wait ends -SettleSec after that line, or after -TimeoutSec when the log does not have it.
    #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$LogPath, [Parameter(Mandatory)][DateTime]$Since, [int]$TimeoutSec = 10, [double]$SettleSec = 3)
    $clock = [Diagnostics.Stopwatch]::StartNew(); $loadedAt = $null
    # The log has whole seconds.
    $s = $Since.ToUniversalTime(); $sinceUtc = $s.AddTicks(-($s.Ticks % [TimeSpan]::TicksPerSecond))
    while ($true) {
        if ("$((Get-Service -Name $Name -ErrorAction SilentlyContinue).Status)" -ne 'Running') { return $false }
        $now = $clock.Elapsed.TotalSeconds
        if ($now -ge $TimeoutSec -or ($null -ne $loadedAt -and $now - $loadedAt -ge $SettleSec)) { return $true }
        if ($null -eq $loadedAt) {
            foreach ($line in @(Get-Content -LiteralPath $LogPath -Tail 60 -ErrorAction SilentlyContinue)) {
                $t = [DateTimeOffset]::MinValue
                if ($line -match '^(\S+)\s+I!\s+\[agent\] Config:' -and [DateTimeOffset]::TryParse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t) -and
                    $t.UtcDateTime -ge $sinceUtc) { $loadedAt = $now }
            }
        }
        Start-Sleep -Milliseconds 250
    }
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
        if ($BackupPath -and (Test-Path -LiteralPath $full)) {
            # With -Security the copy is made the same way: Copy-Item's would belong to the account that runs this.
            if ($Security) { Write-AtomicBytes -Path $BackupPath -Bytes ([IO.File]::ReadAllBytes($full)) -Security $Security }
            else { Copy-Item -LiteralPath $full -Destination $BackupPath -Force }
        }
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
    attributes, delete, delete children, change permissions, take ownership, and the generic all/write bits an entry
    can hold unmapped. Read-only rights (which Modify and FullControl also contain) are left out, so an entry that only
    lets someone read is not a problem. -Replace: only the rights that allow replacing what is below a folder.
    #>
    param([switch]$Replace)
    if ($Replace) { return [int][Security.AccessControl.FileSystemRights]'Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x10000000 }
    [int][Security.AccessControl.FileSystemRights]'CreateFiles, AppendData, WriteExtendedAttributes, WriteAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x50000000
}

function Get-AdminEquivalentSid {
    <#
    Who may own or change what runs with administrator rights: SYSTEM, the Administrators group, TrustedInstaller.
    Never an account, not even a member of Administrators or the one running this elevated: that account's own
    programs normally run without elevation, with the same SID, and could change the file too.
    #>
    $s = New-Object System.Collections.Generic.HashSet[string]
    foreach ($x in @($script:AdminSids) + $script:TrustedInstallerSid) { [void]$s.Add($x) }
    , $s
}

function Get-AclTrustProblem {
    <#
    THE rule for who may change a path, used by every trust check: why someone outside -AdminSid could, or nothing.
    One string per problem: the owner (who can always rewrite the permissions) and each Allow entry with a
    write-type right. -Scope:
      tree      the path itself. On a folder, entries that only apply to new children count too: the files a service
                adds later would get them. (CREATOR OWNER is not a principal: it stands for whoever creates the child.)
      ancestor  a folder above: only rights that allow replacing what is below. Creating new files in C:\ProgramData
                is normal and harmless, and a drive's root cannot itself be deleted or renamed.
    Deny entries are not weighed: they never make a path trusted.
    #>
    param([Parameter(Mandatory)][string]$Path, [ValidateSet('tree', 'ancestor')][string]$Scope = 'tree', $AdminSid = (Get-AdminEquivalentSid))
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier])
    if (-not $owner -or $AdminSid -notcontains $owner.Value) { "owned by $($acl.Owner)" }
    $rights = Get-WriteTypeRight -Replace:($Scope -eq 'ancestor')
    if ($Scope -eq 'ancestor' -and [IO.Path]::GetPathRoot($Path) -ieq $Path) { $rights = $rights -band -bnot [int][Security.AccessControl.FileSystemRights]::Delete }
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        if ($Scope -eq 'ancestor' -and ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
        $sid = $r.IdentityReference.Value
        if ($sid -eq 'S-1-3-0' -or $AdminSid -contains $sid) { continue }
        if (([int]$r.FileSystemRights -band $rights) -ne 0) {
            $who = try { $r.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { $sid }
            "$who has $($r.FileSystemRights)"
        }
    }
}

function Test-AdminOnlyAcl {
    <#
    True when only SYSTEM/Administrators (and TrustedInstaller) can write the path or change its permissions
    (Get-AclTrustProblem). With -Explain: the reason why not, or ''.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Explain)
    $why = @(Get-AclTrustProblem -Path $Path) | Select-Object -First 1
    if ($Explain) { return "$why" }
    -not $why
}

function Get-AncestorTrustProblem {
    <#
    Why someone other than an administrator could replace $Path by way of a folder above it, or nothing: a link or
    junction on the way, an owner or a right that allows it (Get-AclTrustProblem -Scope ancestor). Folders that do not
    exist yet are skipped. Check it before anything is created, staged or run there: a service's own folder can have
    the right permissions and still be renamed away with everything in it.
    #>
    param([Parameter(Mandatory)][string]$Path, $AdminSid = (Get-AdminEquivalentSid))
    $full = [IO.Path]::GetFullPath($Path)
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    $a = Split-Path -Parent $full.TrimEnd('\')
    while ($a) {
        if (Test-Path -LiteralPath $a) {
            $why = @(Get-AclTrustProblem -Path $a -Scope ancestor -AdminSid $AdminSid) | Select-Object -First 1
            if ($why) { return "$a can be changed by non-administrators ($why)" }
        }
        $next = Split-Path -Parent $a; if ($next -eq $a) { break }; $a = $next
    }
}

function Find-ServiceTrustProblem {
    <#
    Everything a SYSTEM service runs or reads must be changeable by administrators only, or a user
    could get code run as SYSTEM (replace a script, edit telegraf.conf's exec commands...).
    -Path: folders checked with every file and folder in them (Get-AclTrustProblem; links are reported, never
    followed). -Ancestors: also the folders above them.
    Returns @{ Path; Problem; Scope = 'tree' | 'ancestor' } objects; none means OK.
    #>
    param([Parameter(Mandatory)][string[]]$Path, [switch]$Ancestors, $AdminSid = (Get-AdminEquivalentSid))
    $admins = $AdminSid
    $check = { param([string]$p, [string]$scope) foreach ($why in @(Get-AclTrustProblem -Path $p -Scope $scope -AdminSid $admins)) { [pscustomobject]@{ Path = $p; Problem = $why; Scope = $scope } } }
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
                & $check $p 'tree'
                if ($item.PSIsContainer) { foreach ($c in [IO.Directory]::EnumerateFileSystemEntries($p)) { $stack.Push($c) } }
            }
        }
        if ($Ancestors) {
            $a = Split-Path -Parent $full
            while ($a) {
                if ($seen.Add($a) -and (Test-Path -LiteralPath $a)) {
                    if ($a.Length -gt 3 -and ([IO.File]::GetAttributes($a) -band [IO.FileAttributes]::ReparsePoint)) { [pscustomobject]@{ Path = $a; Problem = 'is a link or junction'; Scope = 'ancestor' } }
                    & $check $a 'ancestor'
                }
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

function Protect-ServiceTree {
    <#
    Gives a folder and everything in it (files and subfolders) the admin-only ACL with Administrators
    as owner: what a copied tree needs before the SYSTEM service runs from it (the 2.0 collector
    package). Refuses links, like the other protection functions. Returns $null on success, else the
    reason.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $full)) { return "no such folder: $full" }
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    # Everything is enumerated first: protecting a folder cuts a non-elevated caller out of listing
    # it, and a streamed enumeration would only get that far. Links are refused before anything is
    # protected, so a refused tree is left untouched. Protected deepest first: everything inside a
    # folder is protected before the folder itself, so no protected folder blocks a path below it.
    $items = @(Get-ChildItem -LiteralPath $full -Recurse -Force)
    foreach ($c in $items) {
        if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$($c.FullName) is a link or junction" }
    }
    foreach ($c in ($items | Sort-Object { $_.FullName.Split('\').Count } -Descending)) {
        Set-Acl -LiteralPath $c.FullName -AclObject (New-AdminOnlySecurity -Directory:$c.PSIsContainer)
    }
    Set-Acl -LiteralPath $full -AclObject (New-AdminOnlySecurity -Directory)
    $null
}

# ------------------------------------------------------------------ the 2.0 program packages: the collector and the app
# Both are built by this project and installed by install.ps1 under one set of rules (-Kind says which; the function
# names are the collector's, which came first). A package is a folder: its executable, the files it needs, and a
# manifest listing every file with its SHA-256 and size (tools/Build-Collector.ps1, tools/Build-App.ps1). The
# manifest proves the files belong together (integrity); it cannot prove who built them. Provenance comes from
# outside the package: the manifest's own SHA-256 pinned in dependencies.json ("collector", "app"), or Authenticode
# signatures by the publisher configured there, or the explicit opt-in for development builds.
$script:ProgramKind = @{
    collector = @{ Noun = 'collector'; Article = 'a'; Name = 'wtf-collector'; Executable = 'Wtf.Collector.exe'; Manifest = 'collector-manifest.json'
        OwnCode = '^Wtf\.Collector\.dll$'; Folder = 'collector'; From = '-CollectorDir'; OptIn = '-AllowUntrustedCollector' }
    app       = @{ Noun = 'app'; Article = 'an'; Name = 'wtf-app'; Executable = 'wintelefluxana.exe'; Manifest = 'app-manifest.json'
        OwnCode = '^(wintelefluxana|Wtf\..+)\.dll$'; Folder = 'app'; From = '-AppDir'; OptIn = '-AllowUntrustedApp' }
}

function Get-ProgramKind {
    <# What a package of -Kind is made of and called (the table above), for the installer and the build tools. #>
    param([Parameter(Mandatory)][ValidateSet('collector', 'app')][string]$Kind)
    [pscustomobject]$script:ProgramKind[$Kind]
}
$script:CollectorMaxFiles = 4096
$script:CollectorMaxManifestBytes = 4MB

function Read-BoundedFile {
    <# All bytes of a file of at most -MaxBytes (else throws), read through one handle. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][long]$MaxBytes)
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($fs.Length -gt $MaxBytes) { throw "$(Split-Path -Leaf $Path) is larger than $MaxBytes bytes." }
        $buf = New-Object byte[] ([int]$fs.Length)
        $n = 0
        while ($n -lt $buf.Length) { $r = $fs.Read($buf, $n, $buf.Length - $n); if ($r -le 0) { break }; $n += $r }
        if ($n -ne $buf.Length) { throw "$(Split-Path -Leaf $Path) changed while it was read." }
        , $buf
    } finally { $fs.Dispose() }
}

function ConvertFrom-CollectorManifestByte {
    <# Parses a package's manifest from its bytes (strict UTF-8; a BOM is tolerated). #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    if (-not $Bytes.Length) { throw "$($script:ProgramKind[$Kind].Manifest) is empty." }
    $text = (New-Object Text.UTF8Encoding($false, $true)).GetString($Bytes).TrimStart([char]0xFEFF)
    $text | ConvertFrom-Json
}

function Read-CollectorManifest {
    <# The manifest of a package folder ($null when the folder holds none). tools/Build-Collector.ps1 and
    Build-App.ps1 write it; install.ps1 accepts a package only through Confirm-CollectorPackage. #>
    param([Parameter(Mandatory)][string]$Path, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $file = Join-Path $Path $script:ProgramKind[$Kind].Manifest
    if (-not [IO.File]::Exists($file)) { return $null }
    ConvertFrom-CollectorManifestByte -Kind $Kind -Bytes (Read-BoundedFile -Path $file -MaxBytes $script:CollectorMaxManifestBytes)
}

function Get-CollectorPathProblem {
    <#
    Why a manifest entry's path cannot name a file inside the package ($null when it can): it must be
    relative, with no drive, colon (alternate data stream), "." or ".." segment, empty segment, device
    name (CON, NUL, COM1...), 8.3 short name, name ending in a dot or space (Windows would change it),
    or character Windows does not allow, and it must stay inside the package folder once normalized.
    #>
    param([AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return 'an empty path' }
    if ($Path.Length -gt 240) { return 'a path longer than 240 characters' }
    if ($Path -match '[\x00-\x1F"<>|*?]') { return 'a character Windows does not allow in file names' }
    if ($Path.Contains(':')) { return 'a drive or alternate data stream (":")' }
    $rel = $Path.Replace('/', '\')
    if ($rel.StartsWith('\')) { return 'an absolute path' }
    foreach ($seg in $rel.Split('\')) {
        if ($seg -eq '') { return 'an empty path segment' }
        if ($seg -eq '.' -or $seg -eq '..') { return 'a "." or ".." segment' }
        if ($seg.EndsWith('.') -or $seg.EndsWith(' ') -or $seg.StartsWith(' ')) { return "a name Windows would change ('$seg')" }
        if ($seg -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9\u00B9\u00B2\u00B3]|LPT[0-9\u00B9\u00B2\u00B3])(\..*)?$') { return "a device name ('$seg')" }
        if ($seg -match '~[0-9]') { return "a short (8.3) name ('$seg')" }
    }
    $root = 'C:\wtf-collector-package'
    $full = try { [IO.Path]::GetFullPath([IO.Path]::Combine($root, $rel)) } catch { $null }
    if (-not $full -or -not $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return 'a path outside the package folder' }
    $null
}

function Get-CollectorManifestProblem {
    <#
    Why a parsed manifest is not one install.ps1 accepts ($null when it is): schema 1, the kind's name
    (wtf-collector, wtf-app) and exactly its executable, which is listed, 1 to 4096 files, each with a
    safe relative path (Get-CollectorPathProblem), a 64-digit SHA-256 and a size, no path listed twice
    (ignoring case), none listed both as a file and as a folder, and not the manifest itself.
    #>
    param([AllowNull()]$Manifest, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]; $noun = $k.Noun
    if ($Manifest -isnot [Management.Automation.PSCustomObject]) { return "$($k.Manifest) is not a JSON object" }
    if ("$($Manifest.schemaVersion)" -ne '1') { return "unknown $noun manifest schemaVersion '$($Manifest.schemaVersion)' (expected 1)" }
    if ("$($Manifest.name)" -ne $k.Name) { return "$noun manifest name '$($Manifest.name)' (expected $($k.Name))" }
    $exe = "$($Manifest.executable)"
    if (-not $exe) { return "the $noun manifest lists no executable" }
    if ($exe -cne $k.Executable) { return "the $noun manifest names '$exe' as its executable; only $($k.Executable) is accepted" }
    $files = @($Manifest.files | Where-Object { $null -ne $_ })
    if (-not $files.Count) { return "the $noun manifest lists no files" }
    if ($files.Count -gt $script:CollectorMaxFiles) { return "the $noun manifest lists $($files.Count) files (at most $($script:CollectorMaxFiles))" }
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $folders = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $files) {
        if ($f -isnot [Management.Automation.PSCustomObject]) { return "$($k.Article) $noun manifest entry is not an object" }
        if (-not $f.path -or -not $f.sha256 -or $null -eq $f.bytes) { return "$($k.Article) $noun manifest entry has no path, SHA-256 or size" }
        if ($f.path -isnot [string]) { return "$($k.Article) $noun manifest entry has a path that is not text" }
        $why = Get-CollectorPathProblem -Path $f.path
        if ($why) { return "the $noun manifest entry '$($f.path)' has $why" }
        if ("$($f.sha256)" -notmatch '^[0-9a-fA-F]{64}$') { return "the $noun manifest entry '$($f.path)' has no valid SHA-256" }
        if (-not ($f.bytes -is [int] -or $f.bytes -is [long]) -or $f.bytes -lt 0) { return "the $noun manifest entry '$($f.path)' has no valid size" }
        $rel = $f.path.Replace('/', '\')
        if ($rel -ieq $k.Manifest) { return "the $noun manifest lists itself" }
        if (-not $seen.Add($rel)) { return "the $noun manifest lists '$($f.path)' more than once" }
        $p = Split-Path -Parent $rel
        while ($p) { [void]$folders.Add($p); $p = Split-Path -Parent $p }
    }
    foreach ($s in $seen) { if ($folders.Contains($s)) { return "the $noun manifest lists '$s' both as a file and as a folder" } }
    if (-not $seen.Contains($exe)) { return "the $noun executable '$exe' is not one of the listed files" }
    $null
}

function Get-TreeEntryNoFollow {
    <# Every file and folder below $Path without entering links or junctions: a link is returned (IsLink), never followed. #>
    param([Parameter(Mandatory)][string]$Path)
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $stack = New-Object 'Collections.Generic.Stack[string]'
    $stack.Push($root)
    while ($stack.Count) {
        $d = $stack.Pop()
        foreach ($e in [IO.Directory]::GetFileSystemEntries($d)) {
            $a = [IO.File]::GetAttributes($e)
            $isDir = [bool]($a -band [IO.FileAttributes]::Directory); $isLink = [bool]($a -band [IO.FileAttributes]::ReparsePoint)
            [pscustomobject]@{ FullName = $e; Relative = $e.Substring($root.Length + 1); IsDirectory = $isDir; IsLink = $isLink }
            if ($isDir -and -not $isLink) { $stack.Push($e) }
        }
    }
}

function Get-CollectorPackageState {
    <#
    A package folder checked against its own manifest, which is read once: the manifest checked
    (Get-CollectorManifestProblem), no link or junction in the folder's path or anywhere in it,
    nothing in it the manifest does not list, every listed file present with its recorded size and
    SHA-256. Returns @{ Problem ($null when the folder is intact); Manifest; ManifestSha256 (of the
    manifest bytes that were checked, lower case) }. Integrity only: Confirm-CollectorPackage adds
    where the package comes from.
    #>
    param([Parameter(Mandatory)][string]$Path, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]
    $r = [pscustomobject]@{ Problem = $null; Manifest = $null; ManifestSha256 = $null }
    if (-not [IO.Directory]::Exists($Path)) { $r.Problem = "no such folder: $Path"; return $r }
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $link = Find-ReparsePointInPath -Path $root
    if ($link) { $r.Problem = "$link is a link or junction"; return $r }
    $mf = Join-Path $root $k.Manifest
    if (-not [IO.File]::Exists($mf)) { $r.Problem = "$($k.Manifest) is missing (the folder is not $($k.Article) $($k.Noun) package)"; return $r }
    if ([IO.File]::GetAttributes($mf) -band [IO.FileAttributes]::ReparsePoint) { $r.Problem = "$mf is a link"; return $r }
    try {
        $bytes = Read-BoundedFile -Path $mf -MaxBytes $script:CollectorMaxManifestBytes
        $m = ConvertFrom-CollectorManifestByte -Kind $Kind -Bytes $bytes
    } catch { $r.Problem = "$($k.Manifest) cannot be read ($($_.Exception.Message))"; return $r }
    $why = Get-CollectorManifestProblem -Kind $Kind -Manifest $m
    if ($why) { $r.Problem = $why; return $r }
    if (-not [IO.File]::Exists((Join-Path $root $m.executable))) { $r.Problem = "the $($k.Noun) executable '$($m.executable)' is missing"; return $r }
    $listed = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in @($m.files)) { [void]$listed.Add($f.path.Replace('/', '\')) }
    $extra = @()
    foreach ($e in Get-TreeEntryNoFollow -Path $root) {
        if ($e.IsLink) { $r.Problem = "$($e.FullName) is a link or junction"; return $r }
        if (-not $e.IsDirectory -and -not $listed.Contains($e.Relative) -and $e.Relative -ine $k.Manifest) { $extra += $e.Relative }
    }
    if ($extra.Count) { $r.Problem = "the $($k.Noun) folder holds $($extra.Count) file(s) the manifest does not list ($(($extra | Select-Object -First 3) -join ', '))"; return $r }
    foreach ($f in @($m.files)) {
        $fp = Join-Path $root $f.path.Replace('/', '\')
        if (-not [IO.File]::Exists($fp)) { $r.Problem = "the listed file '$($f.path)' is missing"; return $r }
        if ((New-Object IO.FileInfo $fp).Length -ne [long]$f.bytes) { $r.Problem = "the listed file '$($f.path)' does not have its recorded size"; return $r }
        if ((Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash -ne "$($f.sha256)".ToUpperInvariant()) { $r.Problem = "the listed file '$($f.path)' does not match its SHA-256"; return $r }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $r.ManifestSha256 = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    $r.Manifest = $m
    $r
}

function Test-CollectorPackage {
    <#
    A package folder is intact (Get-CollectorPackageState): $null when it is, else the reason. This is
    integrity, not provenance: install.ps1 accepts a package only through Confirm-CollectorPackage.
    #>
    param([Parameter(Mandatory)][string]$Path, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    (Get-CollectorPackageState -Path $Path -Kind $Kind).Problem
}

function Get-CollectorTrustPolicy {
    <#
    What makes a package trusted, from dependencies.json ("collector", "app"): pinned releases (the
    SHA-256 of their manifest) and the Authenticode publisher of signed builds (with the
    publishers accepted for the other program files, such as Microsoft's runtime), with the ID of its signing
    identity (PublisherEku). The project signs both with one identity, so it is recorded once, under "collector".
    Empty when nothing is pinned or signed yet.
    Returns @{ Pinned; Publisher; PublisherEku; OtherPublishers }.
    #>
    param([string]$Path = (Join-Path $script:RepoRoot 'dependencies.json'), [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $all = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $c = if ($all.PSObject.Properties['collector']) { $all.collector } else { $null }
    $own = if ($all.PSObject.Properties[$Kind]) { $all.$Kind } else { $null }
    $pins = @(); $pub = $null; $eku = $null; $others = @()
    if ($own) {
        if ($own.PSObject.Properties['pinned']) {
            # A pin without a valid SHA-256 pins nothing: say which one, so a typo is not mistaken for a pin that works.
            $i = 0
            $pins = @(foreach ($e in @($own.pinned)) {
                $i++
                if ($e -and $e.PSObject.Properties['manifestSha256'] -and "$($e.manifestSha256)" -match '^[0-9a-fA-F]{64}$') { $e; continue }
                $label = if ($e -and $e.PSObject.Properties['version'] -and "$($e.version)") { "version $($e.version)" } elseif ($e -and $e.PSObject.Properties['commit'] -and "$($e.commit)") { "commit $($e.commit)" } else { 'no version or commit' }
                Write-Warning "dependencies.json: $Kind.pinned entry $i ($label) has no valid manifestSha256 (64 hexadecimal digits): it pins nothing and is ignored."
            })
        }
    }
    if ($c) {
        if ($c.PSObject.Properties['signature'] -and $c.signature) {
            if ("$($c.signature.publisher)") { $pub = "$($c.signature.publisher)" }
            if ($c.signature.PSObject.Properties['publisherEku'] -and "$($c.signature.publisherEku)") { $eku = "$($c.signature.publisherEku)" }
            if ($c.signature.PSObject.Properties['otherPublishers']) { $others = @(@($c.signature.otherPublishers) | Where-Object { "$_" } | ForEach-Object { "$_" }) }
        }
    }
    [pscustomobject]@{ Pinned = $pins; Publisher = $pub; PublisherEku = $eku; OtherPublishers = $others }
}

function Get-CollectorSignatureProblem {
    <#
    Why a package does not pass as a signed build ($null when it does): its executable carries a
    valid Authenticode signature by -Publisher (its exact name and -PublisherEku: Test-CollectorSigner),
    and so does every other program file (.exe, .dll) in it, by -Publisher or one of -OtherPublishers
    (the project's own code, Wtf.Collector.dll or the app's, by -Publisher only). A signed executable alone would
    not do: it loads the package's other program files, which a manifest written by anyone could swap.
    Signature covers program files only, and the .NET host also reads *.runtimeconfig.json and
    *.deps.json to decide what is loaded (the runtimeconfig's configProperties can name startup hooks:
    outside code, run as SYSTEM). Those cannot be signed, and the manifest that lists them is not tied to
    a release by anything outside the package, so a package that lists any is not accepted as signed:
    signed trust needs a single-file publish. Such a package needs a pin or the opt-in for development builds.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][string]$Publisher, [string]$PublisherEku, [string[]]$OtherPublishers = @(), [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]
    # The form of a certificate profile's ID; not 1.3.6.1.4.1.311.97.1.0, which every Artifact Signing certificate has.
    if ($PublisherEku -notmatch '^1\.3\.6\.1\.4\.1\.311\.97(\.\d+){4}\z') { return 'dependencies.json names no valid signing identity (collector.signature.publisherEku), so no signature can be accepted' }
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    foreach ($f in @($Manifest.files)) {
        if ((Split-Path -Leaf ($f.path.Replace('/', '\'))) -match '\.(runtimeconfig|runtimeconfig\.dev|deps)\.json$') {
            return "'$($f.path)' is listed: the .NET host reads it to decide what loads, and it cannot be signed (signed trust needs a single-file publish)"
        }
    }
    $exe = Join-Path $root $k.Executable
    $sig = Get-AuthenticodeSignature -LiteralPath $exe
    if ("$($sig.Status)" -ne 'Valid' -or -not $sig.SignerCertificate) { return "$($k.Executable) carries no valid signature (status $($sig.Status))" }
    $byUs = "$Publisher (signing identity $PublisherEku)"
    if (-not (Test-CollectorSigner -Certificate $sig.SignerCertificate -Publisher $Publisher -Eku $PublisherEku)) { return "$($k.Executable) is signed by '$($sig.SignerCertificate.Subject)', not by $byUs" }
    foreach ($f in @($Manifest.files)) {
        $rel = $f.path.Replace('/', '\')
        if ($rel -ieq $k.Executable -or [IO.Path]::GetExtension($rel) -notin '.exe', '.dll') { continue }
        # The project's own code is signed by the project's publisher, never by one of the others (Microsoft's runtime files).
        $ownCode = (Split-Path -Leaf $rel) -match $k.OwnCode
        $others = if ($ownCode) { @() } else { @($OtherPublishers | Where-Object { $_ }) }
        $sig = Get-AuthenticodeSignature -LiteralPath (Join-Path $root $rel)
        $subj = if ($sig.SignerCertificate) { "$($sig.SignerCertificate.Subject)" } else { '' }
        if ("$($sig.Status)" -ne 'Valid') { return "'$($f.path)' carries no valid signature (status $($sig.Status))" }
        if (Test-CollectorSigner -Certificate $sig.SignerCertificate -Publisher $Publisher -Eku $PublisherEku) { continue }
        if (-not @($others | Where-Object { Test-CertificateSubjectName -Subject $subj -Name $_ }).Count) { return "'$($f.path)' is signed by '$subj', not by $((@($byUs) + $others) -join ' or ')" }
    }
    $null
}

function Confirm-CollectorPackage {
    <#
    Whether install.ps1 may install (or keep) the package in -Path: intact
    (Get-CollectorPackageState), and from a trusted source, in this order:
     - -Recorded (the install manifest's settings.collector or settings.app, for the one already installed):
       the same package manifest (SHA-256) as recorded; it keeps the trust it was installed with;
     - pinned: the SHA-256 of its manifest is pinned in dependencies.json;
     - signed: Get-CollectorSignatureProblem passes for the publisher configured there;
     - untrusted: -AllowUntrusted (install.ps1 -AllowUntrustedCollector, -AllowUntrustedApp: development builds).
    Returns @{ Problem ($null: accepted); Trust ('pinned' | 'signed' | 'untrusted', or the recorded
    one); Detail; ManifestSha256; Manifest }.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$AllowUntrusted, $Recorded, $Policy, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]
    if (-not $Policy) { $Policy = Get-CollectorTrustPolicy -Kind $Kind }
    $s = Get-CollectorPackageState -Path $Path -Kind $Kind
    $r = [pscustomobject]@{ Problem = $s.Problem; Trust = $null; Detail = $null; ManifestSha256 = $s.ManifestSha256; Manifest = $s.Manifest }
    if ($r.Problem) { return $r }
    $sha = $s.ManifestSha256
    $recSha = if ($Recorded -and $Recorded.PSObject.Properties['manifestSha256']) { "$($Recorded.manifestSha256)" } else { '' }
    if ($recSha -and $recSha -ieq $sha) {
        $r.Trust = if ($Recorded.PSObject.Properties['trust'] -and "$($Recorded.trust)") { "$($Recorded.trust)" } else { 'recorded' }
        $r.Detail = "the $($k.Noun) this installation recorded"
        return $r
    }
    $pin = @($Policy.Pinned | Where-Object { "$($_.manifestSha256)" -ieq $sha }) | Select-Object -First 1
    if ($pin) { $r.Trust = 'pinned'; $r.Detail = "pinned in dependencies.json$(if ($pin.PSObject.Properties['version'] -and $pin.version) { " (version $($pin.version))" })"; return $r }
    $sigWhy = $null
    if ($Policy.Publisher) {
        $sigWhy = Get-CollectorSignatureProblem -Path $Path -Manifest $s.Manifest -Publisher $Policy.Publisher -PublisherEku "$($Policy.PublisherEku)" -OtherPublishers $Policy.OtherPublishers -Kind $Kind
        if (-not $sigWhy) { $r.Trust = 'signed'; $r.Detail = "signed by $($Policy.Publisher)"; return $r }
    }
    if ($AllowUntrusted) { $r.Trust = 'untrusted'; $r.Detail = "neither pinned nor signed; accepted because $($k.OptIn) was given"; return $r }
    $r.Problem = "it is not $($k.Article) $($k.Noun) release this installer trusts: the SHA-256 of its $($k.Manifest) ($sha) is not pinned in dependencies.json, and " +
        $(if ($sigWhy) { "it is not a signed build: $sigWhy" } else { "no signed $($k.Noun) builds exist yet" }) +
        ". A development build you made or downloaded yourself installs only with $($k.OptIn)."
    $r
}

function New-CollectorStagingDirectory {
    <#
    A new, empty folder for one package, <InstallRoot>\collector.staging-<random> (app.staging- for the app): created by
    this call (never one found there), administrators-only from creation (unless -SkipAcl, for tests),
    not reached through a link. A missing InstallRoot is made as install.ps1 makes it (Initialize-InstallRoot). The package is copied here, checked here and moved from here into
    place, so the bytes checked are the bytes installed. Returns its path.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [switch]$SkipAcl, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]
    $root = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    if (-not [IO.Directory]::Exists($root)) {
        if ($SkipAcl) { [void][IO.Directory]::CreateDirectory($root) }
        else { $why = Initialize-InstallRoot -Path $root; if ($why) { throw "Cannot prepare ${root}: $why" } }
    }
    $link = Find-ReparsePointInPath -Path $root
    if ($link) { throw "Cannot stage the $($k.Noun) in ${root}: $link is a link or junction." }
    $dir = Join-Path $root ("$($k.Folder).staging-" + [guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $dir) { throw "Cannot stage the $($k.Noun): $dir already exists." }
    if ($SkipAcl) { [void][IO.Directory]::CreateDirectory($dir) } else { New-DirectoryWithSecurity $dir (New-AdminOnlySecurity -Directory) }
    $why = if (Find-ReparsePointInPath -Path $dir) { 'it is a link or junction' } elseif (@([IO.Directory]::GetFileSystemEntries($dir)).Count) { 'it is not empty' }
           elseif (-not $SkipAcl) { Test-AdminOnlyAcl -Path $dir -Explain } else { '' }
    if ($why) { throw "Cannot stage the $($k.Noun) in ${dir}: $why." }
    $dir
}

function Remove-CollectorStagingLeftover {
    <#
    Staging folders an interrupted install left in <InstallRoot> (collector.staging-<32 hex>, or app.staging- for the app; not links):
    deleted. Returns the paths of those that were deleted. One that cannot be deleted (a file in it is
    locked) is reported with a warning and left: the new staging folder has a new random name, so it is
    in nobody's way, and the next run tries again.
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $rx = "^$($script:ProgramKind[$Kind].Folder)\.staging-[0-9a-f]{32}`$"
    if (-not [IO.Directory]::Exists($InstallRoot)) { return }
    foreach ($d in @(Get-ChildItem -LiteralPath $InstallRoot -Directory -Force | Where-Object { $_.Name -match $rx })) {
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-Warning "Left $($d.FullName) in place: it is a link or junction, not a folder the installer made."; continue }
        try { Remove-SafePath -Path $d.FullName -Under @($InstallRoot) }
        catch { Write-Warning "Could not delete $($d.FullName), left by an unfinished install ($($_.Exception.Message)): it was left in place and the install goes on; delete it yourself when nothing uses it."; continue }
        $d.FullName
    }
}

function Get-CollectorStagingFailureMessage {
    <#
    The message for a Copy-CollectorPackage failure in install.ps1, saying which kind it was: the package was
    refused (a link, an unlisted file, a bad manifest, a file larger than recorded: the exception is a plain
    error text), or copying failed (an I/O error: disk full, access denied, a locked file: the package was not
    judged). -LeftoversRemoved is how many staging folders of an unfinished install were deleted before:
    then "Nothing was changed" would not be true, and the message says what was.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)]$ErrorRecord, [int]$LeftoversRemoved = 0, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $noun = $script:ProgramKind[$Kind].Noun
    $base = $ErrorRecord.Exception.GetBaseException()
    $text = "$($ErrorRecord.Exception.Message)".TrimEnd('.')
    $io = $base -is [IO.IOException] -or $base -is [UnauthorizedAccessException] -or $base -is [Security.SecurityException]
    $changed = if ($LeftoversRemoved) { "Nothing else was changed (only $LeftoversRemoved $noun staging folder(s) left by an unfinished install were deleted)." } else { 'Nothing was changed.' }
    if ($io) { "The $noun package in '$Source' could not be copied for checking: $("$($base.Message)".TrimEnd('.')). This is a file system problem, not a verdict on the package: check disk space, permissions and that nothing locks the files, then run the installer again. $changed" }
    else { "The $noun package in '$Source' was not accepted: $text. $changed" }
}

function Copy-CollectorPackage {
    <#
    Copies a package from -Source (a folder the user names: anyone may have written it) into
    the empty staging folder -Destination: the manifest's bytes first, then exactly the files that
    manifest lists, one by one (no wildcard), each through a new file (never overwriting), stopping at
    the recorded size. Refuses a link or junction in the source's path or anywhere in it, a file the
    manifest does not list, and a manifest Get-CollectorManifestProblem refuses. Nothing is trusted
    yet: the caller checks the staged copy (Confirm-CollectorPackage) - what is checked there is what
    is installed. Returns the staged manifest; throws with the reason.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]
    $src = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    $dst = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    if (-not [IO.Directory]::Exists($src)) { throw "no such folder: $src" }
    $link = Find-ReparsePointInPath -Path $src
    if ($link) { throw "$link is a link or junction" }
    if (-not [IO.Directory]::Exists($dst) -or (Find-ReparsePointInPath -Path $dst) -or @([IO.Directory]::GetFileSystemEntries($dst)).Count) { throw "the staging folder $dst is not a new, empty folder" }
    $mfSrc = Join-Path $src $k.Manifest
    if (-not [IO.File]::Exists($mfSrc)) { throw "$($k.Manifest) is missing (the folder is not $($k.Article) $($k.Noun) package)" }
    if ([IO.File]::GetAttributes($mfSrc) -band [IO.FileAttributes]::ReparsePoint) { throw "$mfSrc is a link" }
    $bytes = Read-BoundedFile -Path $mfSrc -MaxBytes $script:CollectorMaxManifestBytes
    $mfDst = Join-Path $dst $k.Manifest
    $out = New-Object IO.FileStream($mfDst, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $out.Write($bytes, 0, $bytes.Length) } finally { $out.Dispose() }
    # From here on, only the staged copy of the manifest decides what is copied.
    $m = ConvertFrom-CollectorManifestByte -Kind $Kind -Bytes (Read-BoundedFile -Path $mfDst -MaxBytes $script:CollectorMaxManifestBytes)
    $why = Get-CollectorManifestProblem -Kind $Kind -Manifest $m
    if ($why) { throw $why }
    $listed = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in @($m.files)) { [void]$listed.Add($f.path.Replace('/', '\')) }
    $extra = @()
    foreach ($e in Get-TreeEntryNoFollow -Path $src) {
        if ($e.IsLink) { throw "$($e.FullName) is a link or junction" }
        if (-not $e.IsDirectory -and -not $listed.Contains($e.Relative) -and $e.Relative -ine $k.Manifest) { $extra += $e.Relative }
    }
    if ($extra.Count) { throw "the $($k.Noun) folder holds $($extra.Count) file(s) the manifest does not list ($(($extra | Select-Object -First 3) -join ', '))" }
    $buf = New-Object byte[] 81920
    foreach ($f in @($m.files)) {
        $rel = $f.path.Replace('/', '\')
        $from = Join-Path $src $rel; $to = Join-Path $dst $rel
        if (-not [IO.File]::Exists($from)) { throw "the listed file '$($f.path)' is missing" }
        $link = Find-ReparsePointInPath -Path $from
        if ($link) { throw "$link is a link or junction" }
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
        $in = New-Object IO.FileStream($from, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $o = New-Object IO.FileStream($to, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $total = [long]0
                while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                    $total += $n
                    if ($total -gt [long]$f.bytes) { throw "the listed file '$($f.path)' is larger than its recorded size" }
                    $o.Write($buf, 0, $n)
                }
            } finally { $o.Dispose() }
        } finally { $in.Dispose() }
    }
    $m
}

# ---- the collector folder as one step of the install transaction (like Update-FrameCaptureCopy)
# <InstallDir>\collector is the managed folder; <InstallDir>\collector.previous holds the one it replaces until
# the commit. The app's are app and app.previous, in the install root (which is then the -InstallDir here). Only
# those two exact paths are ever moved or deleted, never through a link or junction.
function Get-CollectorFolderPath {
    param([Parameter(Mandatory)][string]$InstallDir, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $dir = Join-Path ([IO.Path]::GetFullPath($InstallDir).TrimEnd('\')) $script:ProgramKind[$Kind].Folder
    [pscustomobject]@{ Directory = $dir; Previous = "$dir.previous" }
}

function Get-CollectorRecovery {
    <#
    What an install that was killed (power loss, closed window) after moving the collector aside left,
    and what Repair-CollectorFolder will do about it. Decided from the folders' contents and the
    committed install manifest (-RecordedSha256: settings.collector.manifestSha256), never by deleting
    first. Changes nothing. Action:
     - none: there is no collector.previous;
     - drop-previous: collector is intact and is the one the install records: collector.previous is
       only what that install kept for a rollback;
     - restore-previous: collector.previous is intact: it is put back (an unfinished copy in collector
       is removed first); it is the state before the unfinished install;
     - refuse: neither can be shown to be a working collector, or either is a link or not a folder:
       nothing is deleted, Message says what to do.
    #>
    param([Parameter(Mandatory)][string]$InstallDir, [string]$RecordedSha256, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $k = $script:ProgramKind[$Kind]; $noun = $k.Noun
    $p = Get-CollectorFolderPath -InstallDir $InstallDir -Kind $Kind
    $r = [pscustomobject]@{ Action = 'none'; Directory = $p.Directory; Previous = $p.Previous; Message = $null }
    if (-not (Test-Path -LiteralPath $p.Previous)) { return $r }
    foreach ($x in $p.Previous, $p.Directory) {
        if (-not (Test-Path -LiteralPath $x)) { continue }
        if ((Find-ReparsePointInPath -Path $x) -or -not [IO.Directory]::Exists($x)) {
            $r.Action = 'refuse'
            $r.Message = "An unfinished install left $($p.Previous), and $x is a link, a junction or a file, not a folder the installer made. Nothing was deleted: move it away and run the installer again."
            return $r
        }
    }
    $cur = if ([IO.Directory]::Exists($p.Directory)) { Get-CollectorPackageState -Kind $Kind -Path $p.Directory } else { $null }
    $prev = Get-CollectorPackageState -Kind $Kind -Path $p.Previous
    if ($cur -and -not $cur.Problem -and $RecordedSha256 -and $cur.ManifestSha256 -ieq $RecordedSha256) {
        $r.Action = 'drop-previous'
        $r.Message = "deleted $($p.Previous), which an unfinished install kept for a rollback (the $noun the install records is in place)"
    } elseif (-not $prev.Problem) {
        $r.Action = 'restore-previous'
        $r.Message = "put back the $noun an unfinished install had moved aside to $($p.Previous)$(if ($cur) { ' (its unfinished copy was removed)' })"
    } else {
        $r.Action = 'refuse'
        $r.Message = "An unfinished install left $($p.Previous), which is not a complete $noun ($($prev.Problem)), and $(if ($cur) { "$($p.Directory) is not the $noun the install records" } else { "there is no $($p.Directory)" }). " +
            "Nothing was deleted: move $($p.Previous) away and run the installer again with $($k.From)."
    }
    $r
}

function Repair-CollectorFolder {
    <#
    Does what Get-CollectorRecovery decides; safe to run again at any point (each step leaves a state
    the next run decides the same way). Returns what it did ($null: nothing was left over); throws,
    deleting nothing, when it refuses.
    #>
    param([Parameter(Mandatory)][string]$InstallDir, [string]$RecordedSha256, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $plan = Get-CollectorRecovery -Kind $Kind -InstallDir $InstallDir -RecordedSha256 $RecordedSha256
    switch ($plan.Action) {
        'refuse' { throw $plan.Message }
        'drop-previous' { Remove-SafePath -Path $plan.Previous -Under @($InstallDir) }
        'restore-previous' {
            if (Test-Path -LiteralPath $plan.Directory) { Remove-SafePath -Path $plan.Directory -Under @($InstallDir) }
            Move-FolderPatiently -From $plan.Previous -To $plan.Directory
        }
    }
    $plan.Message
}

function Move-FolderPatiently {
    <#
    One rename of a package folder, tried again for a few seconds: Windows refuses it while a file in the folder is
    open, and a virus scanner opens a new or just ended program for a moment.
    #>
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To, [int]$Tries = 10)
    for ($i = 1; ; $i++) {
        try { [IO.Directory]::Move($From, $To); return }
        catch { if ($i -ge $Tries -or -not (Test-Path -LiteralPath $From) -or (Test-Path -LiteralPath $To)) { throw } }
        Start-Sleep -Milliseconds 300
    }
}

function Move-CollectorFolder {
    <# One rename of a package folder while it is being replaced (a seam: the tests make a rename fail). #>
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    Move-FolderPatiently -From $From -To $To
}

function Update-CollectorFolder {
    <#
    Brings <InstallDir>\collector to what this install wants, as one step of the install transaction.
    First recovers what an unfinished install left (Repair-CollectorFolder). Then:
     - no -Staged: the installed collector is kept as it is (State 'reused'): a rollback leaves it;
     - -Staged (a folder from New-CollectorStagingDirectory, checked): the current folder, if any, is
       moved aside to collector.previous (State 'replaced'; else 'installed') and the staged folder is
       moved into place - a rename, so the checked bytes are the installed ones.
    Undo-CollectorUpdate restores exactly what was there; Complete-CollectorUpdate deletes what was
    kept for that after the commit. A failure inside this step undoes the step before it is reported;
    if that cannot be done either (the previous folder stays in collector.previous), the error keeps the
    original failure, adds the second, and carries the step (Exception.Data['CollectorStep'], State
    'replaced') so the caller's rollback can put the folder back; the next run recovers it otherwise.
    Returns the step: Directory, PreviousDirectory, InstallDir, State, Message, Kind.
    #>
    param([Parameter(Mandatory)][string]$InstallDir, [string]$Staged, [string]$RecordedSha256, [ValidateSet('collector', 'app')][string]$Kind = 'collector')
    $noun = $script:ProgramKind[$Kind].Noun
    $p = Get-CollectorFolderPath -InstallDir $InstallDir -Kind $Kind
    $repaired = Repair-CollectorFolder -Kind $Kind -InstallDir $InstallDir -RecordedSha256 $RecordedSha256
    $step = [pscustomobject]@{ Directory = $p.Directory; PreviousDirectory = $p.Previous; InstallDir = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\'); State = 'reused'; Message = $repaired; Kind = $Kind }
    if (-not $Staged) { return $step }
    if (-not [IO.Directory]::Exists($Staged) -or (Find-ReparsePointInPath -Path $Staged)) { throw "The staged $noun $Staged is missing or is a link." }
    if (Test-Path -LiteralPath $p.Previous) { throw "$($p.Previous) is still there: the $noun was not replaced (nothing was deleted)." }
    $existed = Test-Path -LiteralPath $p.Directory
    if ($existed -and ((Find-ReparsePointInPath -Path $p.Directory) -or -not [IO.Directory]::Exists($p.Directory))) { throw "$($p.Directory) is a link, a junction or a file, not a folder the installer made: not replaced." }
    $moved = $false
    try {
        if ($existed) { Move-CollectorFolder -From $p.Directory -To $p.Previous; $moved = $true }
        Move-CollectorFolder -From $Staged -To $p.Directory
    } catch {
        $first = $_
        if ($moved -and -not (Test-Path -LiteralPath $p.Directory)) {
            try { Move-CollectorFolder -From $p.Previous -To $p.Directory }
            catch {
                # Neither the new folder is in place nor the previous one is back. Report the original failure
                # (the second one is added to it, not instead of it), and hand the caller the step: the previous
                # folder is in collector.previous, which Undo-CollectorUpdate (a rollback) puts back; if that fails
                # too, the next run recovers it (Repair-CollectorFolder). The state is never reported as clean.
                $back = $_
                $step.State = 'replaced'
                $err = New-Object InvalidOperationException ("$($first.Exception.Message) The previous $noun folder could not be put back either ($($back.Exception.Message)): it is in $($p.Previous), and $($p.Directory) is missing. " +
                    'A rollback or the next install puts it back; if neither does, rename it to ' + $p.Directory + '.'), $first.Exception
                $err.Data['CollectorStep'] = $step
                throw $err
            }
        }
        throw
    }
    $step.State = if ($existed) { 'replaced' } else { 'installed' }
    $step
}

function Undo-CollectorUpdate {
    <# Puts the collector folder back as it was before Update-CollectorFolder: the replaced one returns, an installed one goes, a reused one stays. #>
    param([Parameter(Mandatory)]$Step)
    $k = $script:ProgramKind[$(if ($Step.PSObject.Properties['Kind']) { $Step.Kind } else { 'collector' })]
    switch ($Step.State) {
        'replaced' {
            # Nothing is deleted when there is nothing to put back: it is not 'undone', and the caller must say so.
            if (-not (Test-Path -LiteralPath $Step.PreviousDirectory)) {
                throw "Cannot restore the previous $($k.Noun) folder: $($Step.PreviousDirectory) is missing. $(if (Test-Path -LiteralPath $Step.Directory) { "$($Step.Directory) was left as it is (it is the new $($k.Noun))" } else { "There is no $($k.Noun) in $($Step.Directory)" }); run the installer again with $($k.From)."
            }
            if (Test-Path -LiteralPath $Step.Directory) { Remove-SafePath -Path $Step.Directory -Under @($Step.InstallDir) }
            Move-FolderPatiently -From $Step.PreviousDirectory -To $Step.Directory
        }
        'installed' { if (Test-Path -LiteralPath $Step.Directory) { Remove-SafePath -Path $Step.Directory -Under @($Step.InstallDir) } }
    }
    if ($Step.State -in 'replaced', 'installed') { $Step.State = 'undone' }
}

function Complete-CollectorUpdate {
    <# After the commit: deletes the collector folder kept for a rollback (the new one is in place and recorded). #>
    param([Parameter(Mandatory)]$Step)
    if ($Step.State -eq 'replaced' -and (Test-Path -LiteralPath $Step.PreviousDirectory)) { Remove-SafePath -Path $Step.PreviousDirectory -Under @($Step.InstallDir) }
    if ($Step.State -eq 'replaced') { $Step.State = 'committed' }
}

function New-ProtectedInstallDirectory {
    <#
    Creates $Path and any missing parents with the admin-only ACL (never inheriting, e.g. the
    CREATOR OWNER entry of Program Files). An existing directory is accepted only if it is already
    admin-only, or -Repair is given (it is recorded as ours, e.g. made by an older version), in which
    case it and every child that someone else could change get the admin-only ACL. A link on the way or inside, and in
    a repair a file with a second name (a hard link: the permissions belong to the file, not to the name), are refused.
    Returns $null on success, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Repair)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    $missing = New-Object System.Collections.Generic.List[string]
    $p = $full
    while ($p -and -not (Test-Path -LiteralPath $p)) { $missing.Insert(0, $p); $p = Split-Path -Parent $p }
    foreach ($m in $missing) { New-DirectoryWithSecurity $m (New-AdminOnlySecurity -Directory) }
    if ($missing.Count) {
        # Creating a folder that someone else made a moment earlier succeeds and leaves theirs: only what is there now counts.
        # (Not elevated, in tests, the owner is this account, which the check would refuse.)
        if (Test-WtfElevated) { foreach ($m in $missing) { $why = Test-AdminOnlyAcl -Path $m -Explain; if ($why) { return "$m is $why" } } }
        return $null
    }
    $why = Test-AdminOnlyAcl -Path $full -Explain
    if (-not $Repair) { return $(if ($why) { $why } else { $null }) }
    # The folder can be right and files in it not: a copied file belongs to the account that copied it.
    if ($why) { Set-Acl -LiteralPath $full -AclObject (New-AdminOnlySecurity -Directory) }
    foreach ($c in Get-ChildItem -LiteralPath $full -Recurse -Force) {
        if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$($c.FullName) is a link or junction" }
        if (Test-AdminOnlyAcl -Path $c.FullName) { continue }
        if (-not $c.PSIsContainer -and [Wtf.NativeFile]::LinkCount($c.FullName) -gt 1) { return "$($c.FullName) has a second name elsewhere (a hard link)" }
        Set-Acl -LiteralPath $c.FullName -AclObject (New-AdminOnlySecurity -Directory:$c.PSIsContainer)
    }
    $why = Test-AdminOnlyAcl -Path $full -Explain
    if ($why) { $why } else { $null }
}

function Test-AdminOnlyRead([string]$Path) {
    # Nobody but SYSTEM and Administrators has any access, reading included, and nothing is inherited from above.
    $acl = Get-Acl -LiteralPath $Path
    -not @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $script:AdminSids }).Count
}

function Initialize-ProtectedDataDirectory {
    <#
    The data folder (and the service's folder in it) before anything is read from or written to it: readable and
    changeable by SYSTEM and Administrators only, whatever it was. Everyone may create folders in C:\ProgramData, so
    one that is there is not necessarily ours. When someone else could change it:
    - empty and not -Recorded: it is deleted and made anew. New permissions on their folder would not do: whoever made it
      can still have it open with the rights they had;
    - -Recorded (a trusted manifest names it): repaired;
    - otherwise refused, as what is in it could have been put there for this installer to use.
    -Recurse: everything in it gets the admin-only permissions too where it has others (older versions left log folders
    and copies that belong to the account that ran them). Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Recorded, [switch]$Recurse)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $link = Find-ReparsePointInPath -Path $full
    if ($link) { return "$link is a link or junction" }
    if (-not (Test-Path -LiteralPath $full)) { return (New-ProtectedInstallDirectory -Path $full) }
    $why = Test-AdminOnlyAcl -Path $full -Explain
    if ($why -and -not $Recorded) {
        # Deletes only an empty folder, in one step: something added to it meanwhile makes it fail.
        try { [IO.Directory]::Delete($full, $false) }
        catch { return "non-administrators could change it ($why), and it is not empty or is in use, so what is in it cannot be trusted. Move it away, or make it and everything in it changeable by administrators only, and run this again" }
        return (New-ProtectedInstallDirectory -Path $full)
    }
    if ($why -or -not (Test-AdminOnlyRead $full)) { Set-Acl -LiteralPath $full -AclObject (New-AdminOnlySecurity -Directory) }
    if ($Recurse) {
        $why = New-ProtectedInstallDirectory -Path $full -Repair       # refuses links and hard links
        if ($why) { return $why }
        foreach ($c in Get-ChildItem -LiteralPath $full -Recurse -Force) {
            if (Test-AdminOnlyRead $c.FullName) { continue }
            # As in the repair: new permissions would go to what a link leads to, or to a file's other name.
            if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$($c.FullName) is a link or junction" }
            if (-not $c.PSIsContainer -and [Wtf.NativeFile]::LinkCount($c.FullName) -gt 1) { return "$($c.FullName) has a second name elsewhere (a hard link)" }
            Set-Acl -LiteralPath $c.FullName -AclObject (New-AdminOnlySecurity -Directory:$c.PSIsContainer)
        }
    }
    $why = Test-AdminOnlyAcl -Path $full -Explain
    if ($why) { $why } else { $null }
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
    -Preview (-GenerateOnly and -WhatIf, which change nothing of an install): what is there keeps its permissions and its
    place. Only a missing folder is made, and the files named in -Written, which the caller has just written, get theirs.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$InstallRoot, [string]$DataRoot, [switch]$Preview, [string[]]$Written = @())
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($DataRoot -and $full -ieq (Join-Path ([IO.Path]::GetFullPath($DataRoot).TrimEnd('\')) 'output')) { return (Initialize-DataOutputDirectory -Path $full -Preview:$Preview -Written $Written) }
    $root = if ($InstallRoot) { [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\') + '\' } else { $null }
    if (-not $root -or -not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        New-Item -ItemType Directory -Force -Path $full | Out-Null; return $null
    }
    if ($Preview -and (Test-Path -LiteralPath $full)) {
        $link = Find-ReparsePointInPath -Path $full
        if ($link) { return "$link is a link or junction" }
        foreach ($f in @($Written | ForEach-Object { Join-Path $full $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })) { Set-Acl -LiteralPath $f -AclObject (New-PublicReadSecurity) }
        return $null
    }
    if ($DataRoot -and -not $Preview) { $why = Move-SetupReport -Output $full -DataRoot $DataRoot; if ($why) { return $why } }
    New-PublicReadDirectory -Path $full
}

function Initialize-DataOutputDirectory {
    <#
    <DataRoot>\output: administrators only (telegraf.conf names the InfluxDB address and account, hardware-profile.json
    every device), except the dashboard files, which Users may read, and the folder, which they may list: importing
    a dashboard by hand is an upload from a browser, which is not elevated. They hold panel definitions with the PC's
    name and device names, no address or credential.
    Everyone may create folders in C:\ProgramData. So a data folder that others could change is taken over first, and an
    'output' already in such a folder is refused: the dashboards in it are imported into Grafana.
    -Preview, -Written: as Initialize-OutputDirectory; a data folder that others could change is refused then, not taken over.
    Returns $null, else the reason.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Preview, [string[]]$Written = @())
    if (-not (Test-WtfElevated)) { return 'only administrators can write there' }
    $link = Find-ReparsePointInPath -Path $Path
    if ($link) { return "$link is a link or junction" }
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent) -or -not (Test-AdminOnlyAcl -Path $parent)) {
        if (Test-Path -LiteralPath $Path) { return "$parent could be changed by non-administrators, so the files in $Path cannot be trusted; delete that folder and run this again" }
        if ($Preview -and (Test-Path -LiteralPath $parent)) { return "$parent could be changed by non-administrators, and this run does not change its permissions" }
        $null = New-RestrictedDirectory -Path $parent
    }
    $folder = Add-UsersFolderRead (New-AdminOnlySecurity -Directory)
    if (-not (Test-Path -LiteralPath $Path)) { New-DirectoryWithSecurity $Path $folder; return $null }
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -Force)
    $link = $items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
    if ($link) { return "$($link.FullName) is a link or junction" }
    if ($Preview) { $items = @($items | Where-Object { -not $_.PSIsContainer -and $_.DirectoryName -ieq $Path -and $_.Name -in $Written }) } else { Set-Acl -LiteralPath $Path -AclObject $folder }
    foreach ($i in $items) {
        $readable = -not $i.PSIsContainer -and $i.DirectoryName -ieq $Path -and $i.Name -in 'dashboard.json', 'dashboard-1.x.json', 'overview.json', 'case-display.json', 'canvas.json', 'phone.json'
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
    -App: the installed app, already checked (install.ps1). When -Source has an app package, the copy gets this one, not
    the package in -Source: Settings starts it with administrator rights, and -Source may be a folder its user can change,
    or hold a package nobody checked (-AppDir named another). Without -App the copy gets none.
    Returns a step object (New-SetupFolderStep); throws when the folder cannot be prepared.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$InstallRoot, [string]$DataRoot, [string]$App)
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
        # A repository checkout has the app's source code in src\app: only a compiled package is copied from app and collector.
        $noPackage = @(foreach ($k in $script:ProgramKind.Values) { if (-not (Test-Path -LiteralPath (Join-Path $src "$($k.Folder)\$($k.Manifest)") -PathType Leaf)) { $k.Folder } })
        foreach ($e in $items | Where-Object { -not $_.PSIsContainer }) {
            $rel = $e.FullName.Substring($src.Length + 1)
            if (-not (Test-PackageEntry $rel) -or $rel.Split('\')[0] -in (@($noPackage) + $script:ProgramKind.app.Folder)) { continue }
            $to = Join-Path $new $rel
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            [IO.File]::Copy($e.FullName, $to)
        }
        if ($App -and $script:ProgramKind.app.Folder -notin $noPackage) {
            $to = Join-Path $new $script:ProgramKind.app.Folder
            [void][IO.Directory]::CreateDirectory($to)
            $null = Copy-CollectorPackage -Source $App -Destination $to -Kind app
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
    InstallDir = '^(telegraf\.exe|hwinfo-telegraf-plugin\.exe|Watch-ConfigChanges\.ps1|ConfigSnapshot\.psm1|Sync-EventLog\.ps1|EventLog\.psm1|Get-CollectionEvent\.ps1|Get-DowntimeEvent\.ps1|collector|collector\.previous|\..+\.tmp)$'
    DataDir    = '^(telegraf\.conf|influxdb-ca\.pem|hardware-profile(-1\.x)?\.json|collector-profile\.json|sensor-choices\.json|dashboard-catalog\.json|config-state\.json(\.tmp)?|eventlog-state\.json(\.tmp)?|downtime-state\.json|pc-registration\.lp|logs|backups|buffer|\..+\.tmp)$'
}

function Get-UnownedEntry {
    <# Names in an install or data folder that wintelefluxana did not create (empty if none or missing). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][ValidateSet('InstallDir', 'DataDir')][string]$Kind)
    if (-not [IO.Directory]::Exists($Path)) { return }
    @(Get-ChildItem -LiteralPath $Path -Force | Where-Object { $_.Name -notmatch $script:OwnedNames[$Kind] } | ForEach-Object { $_.Name })
}

function Wait-FileFree {
    <#
    Waits until nothing has the file open or runs it, so that it can be replaced: a service that was just stopped may still
    be ending, and a virus scanner may be reading it. Returns $null when it is free (or not there), else what is in the way.
    #>
    param([Parameter(Mandatory)][string]$Path, [int]$TimeoutSec = 30)
    $until = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ($true) {
        try { [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None').Dispose(); return $null }
        catch {
            $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
            if ($e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException]) { return $null }
            # A program that runs can also answer with access denied, so both are waited for.
            if ($e -isnot [IO.IOException] -and $e -isnot [UnauthorizedAccessException]) { throw }
        }
        if ([DateTime]::UtcNow -ge $until) { break }
        Start-Sleep -Milliseconds 250
    }
    $who = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ieq $Path } | ForEach-Object { "$($_.Name) (process $($_.ProcessId))" })
    "$Path is in use$(if ($who.Count) { " by $($who -join ', ')" } else { ' by another program' }) ($($e.Message.TrimEnd('.')))"
}

function Remove-SafePath {
    <#
    Recursive delete guarded by Test-SafeRemovalPath (which also refuses paths reached through a
    junction or link); never follows links inside the tree. Throws instead of deleting an unsafe path.
    A file in use is tried again for a few seconds: a program that was just ended (the app's tray, on a rollback or an
    uninstall) can still be held for a moment, by Windows or by a virus scanner.
    #>
    param([Parameter(Mandatory)][string]$Path, [string[]]$Under, [int]$Tries = 10)
    $full = [IO.Path]::GetFullPath($Path)
    for ($i = 1; ; $i++) {
        if (-not (Test-SafeRemovalPath -Path $Path -Under $Under)) { throw "Refusing to delete '$Path': not a safe, project-owned path." }
        try {
            if ([IO.Directory]::Exists($full)) { Remove-TreeNoFollow -Directory $full }
            elseif ([IO.File]::Exists($full)) { [IO.File]::Delete($full) }
            return
        } catch {
            $why = $_.Exception.GetBaseException()
            if ($i -ge $Tries -or -not ($why -is [IO.IOException] -or $why -is [UnauthorizedAccessException])) { throw }
        }
        Start-Sleep -Milliseconds 300
    }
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

function Get-PhysicalDnsHostName {
    <# GetComputerNameExW(ComputerNamePhysicalDnsHostname): what Go's os.Hostname, and so Telegraf, asks on Windows. #>
    if (-not ('Wtf.HostName' -as [type])) {
        Add-Type -TypeDefinition @'
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
namespace Wtf {
    public static class HostName {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool GetComputerNameExW(int type, StringBuilder name, ref int size);
        public static string PhysicalDns() {
            var name = new StringBuilder(256); int size = name.Capacity;
            if (!GetComputerNameExW(5, name, ref size)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return name.ToString();
        }
    }
}
'@
    }
    [Wtf.HostName]::PhysicalDns()
}

function Get-PcNameProblem {
    <# Why this name cannot be given to a PC, as a sentence, or nothing. The rule for names people type, names proposed, and names taken from the database (docs/data-model.md). #>
    param([AllowNull()][AllowEmptyString()][string]$Name)
    if (-not $Name) { return 'The name is empty.' }
    if ($Name.Length -gt 64) { return "The name has $($Name.Length) characters; 64 is the most." }
    if ($Name -notmatch '^[\p{L}\p{M}\p{N}_.-]+\z') { return 'A name has letters, digits, hyphens, dots and underscores only.' }
    if ($Name -notmatch '^[\p{L}\p{N}].*(?<=[\p{L}\p{M}\p{N}])\z') { return 'A name starts and ends with a letter or a digit.' }
}

function Get-PcRecord([string]$Name) {
    # A text from this PC's record in the registry, '' without one: everybody can read it, and only administrators can change it.
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$script:PcRegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $key = $base.OpenSubKey($script:PcRegistryKey)
            if (-not $key) { return '' }
            try { "$($key.GetValue($Name, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames))" } finally { $key.Dispose() }
        } finally { $base.Dispose() }
    } catch { Write-Verbose "The record '$Name' of this PC could not be read: $_"; '' }
}

function Set-PcRecord([Collections.IDictionary]$Values) {
    # Writes texts into that record; '' removes one, and the key goes with the last of them.
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$script:PcRegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.CreateSubKey($script:PcRegistryKey)
        try {
            foreach ($n in $Values.Keys) { if ($Values[$n]) { $key.SetValue($n, $Values[$n], [Microsoft.Win32.RegistryValueKind]::String) } else { $key.DeleteValue($n, $false) } }
            $empty = -not ($key.ValueCount + $key.SubKeyCount)
        } finally { $key.Dispose() }
        if ($empty) { $base.DeleteSubKey($script:PcRegistryKey, $false) }
    } finally { $base.Dispose() }
}

function Get-WtfChosenName {
    <# The name chosen for this PC's data, or '' when it is Windows' own. A record that is not a name does not count. #>
    $name = Get-PcRecord 'Name'
    if (Get-PcNameProblem $name) { '' } else { $name }
}

function Set-WtfChosenName {
    <# Records the name chosen for this PC's data; '' removes the record. Needs an administrator. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)
    if ($Name) { $why = Get-PcNameProblem $Name; if ($why) { throw $why } }
    Set-PcRecord @{ Name = $Name }
}

function Get-WtfPendingPc {
    <#
    The ID and the name an install registered this PC with before it failed (Id, Name), or nothing. The rollback leaves it, so that the
    next try finds its own registration in the database instead of taking it for another PC's.
    #>
    $id = Get-PcRecord 'PendingId'; $name = Get-PcRecord 'PendingName'
    if ($id -cmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -and $name -and $name -notmatch '\p{C}') { [pscustomobject]@{ Id = $id; Name = $name } }
}

function Set-WtfPendingPc {
    <# Keeps them; without an ID it removes them. Needs an administrator. #>
    param([string]$Id, [string]$Name)
    if ($Id -and $Id -cnotmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z') { throw 'This is not the ID of a PC.' }
    Set-PcRecord ([ordered]@{ PendingId = $Id; PendingName = $(if ($Id) { $Name } else { '' }) })
}

function Get-WtfSystemName {
    <#
    Windows' own name of this PC, as Telegraf would write it: the DNS host name. Falls back to [Net.Dns]::GetHostName(), then
    to the machine name, which is usually in capitals and cut at 15 characters.
    -Source: the ways to ask, in order (for tests).
    #>
    param([scriptblock[]]$Source = @({ Get-PhysicalDnsHostName }, { [Net.Dns]::GetHostName() }, { [Environment]::MachineName }))
    foreach ($s in $Source) {
        try { $name = "$(& $s)" } catch { Write-Verbose "The host name could not be read: $_"; continue }
        if ($name) { return $name }
    }
}

function Get-WtfHostName {
    <#
    This PC's name exactly as Telegraf writes it in the host tag: the one chosen in setup, else Windows' own. InfluxDB tags
    are case-sensitive, so everything that writes or queries that tag uses this, never $env:COMPUTERNAME.
    -Source: the ways to ask, in order (for tests).
    #>
    param([scriptblock[]]$Source = @({ Get-WtfChosenName }, { Get-WtfSystemName }))
    foreach ($s in $Source) {
        try { $name = "$(& $s)" } catch { Write-Verbose "The host name could not be read: $_"; continue }
        if ($name) { return $name }
    }
}

function Get-WtfOwnName {
    <# Every name this PC goes by, each once: the host tag, Windows' own name, and the machine name that releases up to 2.1.1 stored. #>
    @(Get-WtfHostName; Get-WtfSystemName; [Environment]::MachineName) | Where-Object { $_ } | Select-Object -Unique
}

function Resolve-WtfHostName {
    <#
    The host tag for a name that was stored: this PC's (Get-WtfHostName) when -Name means this PC, else -Name as it is.
    Releases up to 2.1.1 stored the Windows machine name (usually capitals, at most 15 characters) in benchmark sessions.
    With a name chosen in setup, Windows' own means what was recorded before that, and keeps its name: nothing is moved,
    and another PC may have that name.
    #>
    param([Parameter(Mandatory)][string]$Name)
    $own = Get-WtfHostName
    if ($Name -eq $own) { return $own }
    if ($Name -ne [Environment]::MachineName) { return $Name }
    if (Get-WtfChosenName) { Get-WtfSystemName } else { $own }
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
    tagged wtf_collector by the generated config - show its sensor source gathering, and arrived
    through the same output. Returns @{ Marker; Data } queries for the last -Seconds.
    -Source 'hwinfo' (default): the 1.x hwinfo-telegraf-plugin (alias "hwinfo", measurement "hwinfo").
    -Source 'wtf': the 2.0 collector (alias "wtf", measurement "wtf_sensor"; docs/data-model.md). It also returns
    Health, the collector's own account (wtf_collector_health): how many readings it wrote. Its health line alone
    counts as gathered, so a collector that runs but reads nothing would pass without it.
    #>
    param([Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][int]$Seconds, [string]$Collector = 'wintelefluxana',
        [ValidateSet('hwinfo', 'wtf')][string]$Source = 'hwinfo')
    $hostRx = ('^' + [regex]::Escape($HostName) + '$') -replace '/', '\/'
    $w = """host"" =~ /(?i)$hostRx/ AND time > now() - ${Seconds}s"
    $measurement = if ($Source -eq 'wtf') { 'wtf_sensor' } else { 'hwinfo' }
    $q = @{
        Marker = "SELECT max(""metrics_gathered"") FROM ""internal_gather"" WHERE $w AND ""wtf_collector"" = '$($Collector.Replace("'", "\'"))' AND ""alias"" = '$Source'"
        Data   = "SELECT count(*) FROM ""$measurement"" WHERE $w"
    }
    if ($Source -eq 'wtf') { $q.Health = "SELECT sum(""written"") AS ""written"", sum(""readings"") AS ""readings"", last(""state"") AS ""state"" FROM ""wtf_collector_health"" WHERE $w" }
    $q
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
    Destination first (no "..\" or rooted names), whatever the .NET version does itself. The file is
    opened once, and nobody can change it until everything is unpacked. -Stream: the same file, already
    open (Save-WtfDependency: what it hashed is what is unpacked).
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination, [IO.Stream]$Stream)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Destination) { Remove-SafePath -Path $Destination }
    $root = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $in = if ($Stream) { $Stream } else { [IO.File]::Open($Path, 'Open', 'Read', 'Read') }
    $zip = $null
    try {
        $in.Position = 0
        $zip = New-Object IO.Compression.ZipArchive($in, [IO.Compression.ZipArchiveMode]::Read, $true)
        foreach ($e in $zip.Entries) {
            $target = [IO.Path]::GetFullPath([IO.Path]::Combine($root, $e.FullName))
            if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Archive entry '$($e.FullName)' would be written outside $Destination." }
        }
        [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zip, $Destination)
    } finally {
        if ($zip) { $zip.Dispose() }
        if (-not $Stream) { $in.Dispose() }
    }
}

function Save-WtfDependency {
    <#
    Downloads a pinned dependency into Directory and verifies it (fail-closed): SHA-256 of the
    download, and the Authenticode publisher of the executable when the entry requires one.
    Returns the path of the executable. -Version other than the pinned one is refused unless
    -AllowUnpinned (then only the signature is checked, and only for signed dependencies).
    The download stays open, so that nobody can change it, from the hash until it is unpacked. What is
    unpacked is only as safe as Directory: give an administrators-only one for anything that runs elevated.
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
    $in = [IO.File]::Open($file, 'Open', 'Read', 'Read')
    try {
        if ($sha) {
            $got = (Get-FileHash -InputStream $in -Algorithm SHA256).Hash
            if ($got -ne $sha) { throw "$Name download SHA-256 mismatch (got $got, expected $sha). Aborting." }
        }
        $exe = $file
        if ($d.archive -eq 'zip') {
            $x = Join-Path $Directory "$Name-x"
            Expand-WtfZip -Path $file -Destination $x -Stream $in
            $leaf = Split-Path -Leaf $d.executable
            $exe = Get-ChildItem -LiteralPath $x -Recurse -Filter $leaf | Select-Object -First 1 -ExpandProperty FullName
            if (-not $exe) { throw "$leaf not found in the $Name archive." }
        }
    } finally { $in.Dispose() }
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
    <#
    The install manifest, or $null. It does not say whether the file can be trusted: what changes the PC reads it with
    Read-InstallRecord (Uninstall.psm1). -Json: its text, when the caller has read the file already.
    #>
    param([string]$Path = (Get-WtfManifestPath), [string]$Json)
    if (-not $PSBoundParameters.ContainsKey('Json')) {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $Json = Get-Content -LiteralPath $Path -Raw
    }
    $m = $Json | ConvertFrom-Json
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

Export-ModuleMember -Function Get-WtfVersion, Get-WtfPackageRegistration, Get-WtfPackage, Get-InstallConflict, Get-DefaultOutputDirectory, Get-DefaultReportDirectory, Initialize-InstallRoot, Set-SetupFolderAccess, Switch-SetupFolderToPackage, Test-PathOverlap, New-DirectoryWithSecurity, Initialize-OutputDirectory, Get-WindowsPowerShellModulePath, Update-SetupFolder, Undo-SetupFolderUpdate, Complete-SetupFolderUpdate, Test-BenchmarkSessionId, Resolve-GrafanaRoot, Expand-WtfZip, Stop-TrayProcess, Get-TrayProcess, Get-AppProcess, Get-ProgramKind, New-PublicReadSecurity, New-PublicReadDirectory, Write-PublicReadFile, ConvertFrom-SecureStringPlain, ConvertTo-TomlString, ConvertFrom-TomlString, Get-TelegrafSecret,
    Get-ServerAddress, Test-SameServer, Protect-Url, Test-InsecureTransport, New-RestrictedDirectory, Write-RestrictedFile, Write-Utf8File, Write-AtomicBytes, Get-TelegrafLogError, Test-AdminOnlyAcl, New-AdminOnlySecurity, Initialize-ProtectedDataDirectory, New-ProtectedInstallDirectory, Initialize-ProtectedDataDirectory, Test-WtfElevated,
    Test-SafeRemovalPath, Remove-SafePath, Wait-FileFree, Wait-ServiceRunning, Invoke-BackupPrune, Get-WingetPath, Invoke-Winget, Find-ReparsePointInPath, Get-UnownedEntry, Invoke-Native, Get-WtfDependency, Test-FileSignature, Test-CertificateSubjectName, Test-CollectorSigner, Save-WtfDependency,
    Get-WtfManifestPath, Read-WtfManifest, New-WtfManifest, Write-WtfManifest, Get-ServiceInfo, ConvertTo-WindowsArgument, ConvertFrom-ServiceFailureAction, Test-RestorableServiceAccount, Compare-ServiceInfo, Restore-ServiceConfig, Get-ServiceConfigPath, Test-WintelefluxanaConfig, Get-WtfCollectorService, Restore-InterruptedSetupFolder,
    Get-PcNameProblem, Get-WtfChosenName, Set-WtfChosenName, Get-WtfPendingPc, Set-WtfPendingPc, Get-WtfSystemName, Get-WtfHostName, Get-WtfOwnName, Resolve-WtfHostName, Get-TelegrafInputName, Get-TelegrafTestError, Get-DeliveryCheckQuery, Get-AdminEquivalentSid, Get-AclTrustProblem, Get-AncestorTrustProblem, Find-ServiceTrustProblem, Protect-ServiceFile, Protect-ServiceTree, Read-CollectorManifest, Test-CollectorPackage,
    Get-CollectorPathProblem, Get-CollectorManifestProblem, Get-CollectorPackageState, Get-CollectorTrustPolicy, Get-CollectorSignatureProblem, Confirm-CollectorPackage,
    New-CollectorStagingDirectory, Remove-CollectorStagingLeftover, Get-CollectorStagingFailureMessage, Copy-CollectorPackage, Get-CollectorRecovery, Repair-CollectorFolder, Update-CollectorFolder, Undo-CollectorUpdate, Get-CollectorFolderPath, Complete-CollectorUpdate
# The local stack (LocalStack.psm1) uses these two as well.
Export-ModuleMember -Function Test-AdminOnlyRead, Move-FolderPatiently
