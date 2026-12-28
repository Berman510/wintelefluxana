# The signed Windows Installer package of a release: how its files are handed from job to job, and every check on what
# comes back from the signing jobs (.github/workflows/signed-msi.yml, docs/development.md). Reads files; signs nothing.
# Windows PowerShell 5.1 compatible.
Set-StrictMode -Version 2

$script:Repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Msi.psm1')
Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')

# The project's signing identity: the exact name in the certificates, and the ID Azure Artifact Signing puts in every
# certificate of this one certificate profile (someone else can have the same name). The certificates change daily.
$script:Publisher = 'Charles Berman'
$script:PublisherEku = '1.3.6.1.4.1.311.97.856232737.909828981.193357995.286753404'

$script:SignedExtensions = @('.ps1', '.psm1', '.psd1')
# What Windows appends when it signs a script, and nothing else: one block, comment lines only, to the end of the file.
$script:SignatureBlock = '\A\r\n# SIG # Begin signature block\r\n(?:# [A-Za-z0-9+/=]{1,64}\r\n)+# SIG # End signature block\r\n\z'
$script:Latin1 = [Text.Encoding]::GetEncoding(28591)      # one character per byte

# ------------------------------------------------------------------ handing files to the next job
# A handoff is a folder with files\ and files.sha256 ("<sha256>  <path>" per file, / separators, ordinal order). The job
# that makes it passes the SHA-256 of files.sha256 as its output; the next job checks that, then every file against the
# list, and that there is no other file.

function Get-RelativeFile([string]$Root) {
    $base = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')
    $r = [string[]]@(Get-ChildItem -LiteralPath $base -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($base.Length + 1).Replace('\', '/') })
    [Array]::Sort($r, [StringComparer]::Ordinal)
    $r
}

function Get-Sha256([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

function New-Handoff {
    <# Copies files of -Source (all, or the relative paths in -File) into a new handoff folder. Returns the SHA-256 of its list. #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [string[]]$File)
    $Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)      # .NET has its own current folder
    if (Test-Path -LiteralPath $Destination) { throw "$Destination already exists." }
    if (-not $File) { $File = @(Get-RelativeFile $Source) }
    if (-not @($File).Count) { throw "$Source has no files to hand over." }
    $sorted = [string[]]@($File); [Array]::Sort($sorted, [StringComparer]::Ordinal)
    $lines = foreach ($f in $sorted) {
        $to = Join-Path $Destination "files\$($f.Replace('/', '\'))"
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
        Copy-Item -LiteralPath (Join-Path $Source $f.Replace('/', '\')) -Destination $to
        "$(Get-Sha256 $to)  $f"
    }
    $list = Join-Path $Destination 'files.sha256'
    [IO.File]::WriteAllText($list, (@($lines) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
    Get-Sha256 $list
}

function Get-HandoffProblem {
    <#
    Why a handoff is not what the job before made ('' when it is): the list is the one that job named (-ListSha256),
    and files\ holds exactly the listed files. Without -ListSha256 only that it is complete, not where it is from.
    #>
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$ListSha256, [switch]$AnyList)
    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $list = Join-Path $Path 'files.sha256'
    if (-not (Test-Path -LiteralPath $list -PathType Leaf)) { return 'it has no files.sha256' }
    if (-not $AnyList) {
        if ($ListSha256 -cnotmatch '^[0-9a-f]{64}\z') { return 'the job that made it gave no hash' }
        $have = Get-Sha256 $list
        if ($have -cne $ListSha256) { return "its list is $have, not $ListSha256" }
    }
    $want = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    foreach ($l in [IO.File]::ReadAllLines($list)) {
        if ($l -cnotmatch '^([0-9a-f]{64})  (\S.*)\z') { return "its list has a malformed line: $l" }
        $want[$Matches[2]] = $Matches[1]
    }
    $files = Join-Path $Path 'files'
    if (-not (Test-Path -LiteralPath $files -PathType Container)) { return 'it has no files' }
    $names = @(Get-RelativeFile $files)
    foreach ($n in $names) { if (-not $want.ContainsKey($n)) { return "it holds $n, which is not listed" } }
    if ($names.Count -ne $want.Count) { return "$($want.Count) files are listed, $($names.Count) are there" }
    foreach ($n in $names) { if ((Get-Sha256 (Join-Path $files $n)) -cne $want[$n]) { return "$n is not the listed file" } }
    ''
}

function Assert-Handoff {
    <# The files folder of a handoff that is what the job before made; anything else throws. #>
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$ListSha256, [Parameter(Mandatory)][string]$What)
    $why = Get-HandoffProblem -Path $Path -ListSha256 $ListSha256
    if ($why) { throw "The $What are not the ones the job before made: $why." }
    Join-Path (Resolve-Path -LiteralPath $Path).ProviderPath 'files'
}

# ------------------------------------------------------------------ scripts

function Get-SignableScript {
    <# The files of a payload that get a signature: its PowerShell scripts, as relative paths with / separators. #>
    param([Parameter(Mandatory)][string]$Path)
    @(Get-RelativeFile $Path | Where-Object { [IO.Path]::GetExtension($_) -in $script:SignedExtensions })
}

function Get-UnsignableScriptProblem {
    <#
    Why signing could change what a script does, or break its signature on another PC ('' when neither). A script without a
    byte order mark can be read in the PC's own code page when its signature is checked, so only ASCII is sure to be the
    same everywhere; and a script that carries a signature block already would keep it in its middle.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $b = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).ProviderPath)
    if ($b.Length -lt 4) { return 'it is too short to be signed' }
    foreach ($x in $b) { if ($x -gt 127) { return 'it is not plain ASCII' } }
    if ($script:Latin1.GetString($b) -match '(?m)^# SIG # ') { return 'it carries a signature block already' }
    if ($b[$b.Length - 1] -ne 10) { return 'it does not end with a new line' }
    ''
}

function Get-SignedScriptProblem {
    <#
    Why -Signed is not -Unsigned plus one signature block ('' when it is): the same bytes, then the block to the end of
    the file. The block is comment lines, so the signed script does what the unsigned one does.
    #>
    param([Parameter(Mandatory)][string]$Unsigned, [Parameter(Mandatory)][string]$Signed)
    $u, $s = foreach ($f in $Unsigned, $Signed) { $script:Latin1.GetString([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $f).ProviderPath)) }
    if ($s -ceq $u) { return 'it carries no signature block' }
    if (-not $s.StartsWith($u, [StringComparison]::Ordinal)) { return 'it differs from the unsigned script in more than its signature' }
    if ($s.Substring($u.Length) -cnotmatch $script:SignatureBlock) { return 'what follows the unsigned script is not one signature block' }
    ''
}

function Get-ReleaseSignatureProblem {
    <#
    Why a file does not carry the project's signature ('' when it does): one Windows finds valid, by the project's
    signing identity (name and certificate profile), with a timestamp. The signing certificates live about three days;
    without a timestamp the signature would end with them.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ("$($sig.Status)" -ne 'Valid' -or -not $sig.SignerCertificate) { return "it has no valid signature (status $($sig.Status))" }
    if (-not (Test-CollectorSigner -Certificate $sig.SignerCertificate -Publisher $script:Publisher -Eku $script:PublisherEku)) {
        return "it is signed by '$($sig.SignerCertificate.Subject)', not by $($script:Publisher) (signing identity $($script:PublisherEku))"
    }
    if (-not $sig.TimeStamperCertificate) { return 'its signature has no timestamp, so it would end with the signing certificate (about three days)' }
    ''
}

function New-SignedPayload {
    <#
    The payload the package is built from: -Payload with every script replaced by its signed copy from -SignedScripts.
    Throws unless the signed scripts are exactly the payload's scripts, each the unsigned one plus a valid signature.
    #>
    param([Parameter(Mandatory)][string]$Payload, [Parameter(Mandatory)][string]$SignedScripts, [Parameter(Mandatory)][string]$Destination)
    if (Test-Path -LiteralPath $Destination) { throw "$Destination already exists." }
    $want = @(Get-SignableScript $Payload); $have = @(Get-RelativeFile $SignedScripts)
    $odd = @($have | Where-Object { $_ -cnotin $want }) + @($want | Where-Object { $_ -cnotin $have })
    if ($odd.Count) { throw "The signed scripts are not the payload's scripts: $($odd -join ', ')." }
    Copy-Item -LiteralPath $Payload -Destination $Destination -Recurse
    foreach ($f in $want) {
        $signed = Join-Path $SignedScripts $f
        $why = Get-SignedScriptProblem -Unsigned (Join-Path $Payload $f) -Signed $signed
        if (-not $why) { $why = Get-ReleaseSignatureProblem -Path $signed }
        if ($why) { throw "Not packaging the signed ${f}: $why." }
        Copy-Item -LiteralPath $signed -Destination (Join-Path $Destination $f) -Force
    }
    $want.Count
}

# ------------------------------------------------------------------ the package

function Get-CompoundFileStream {
    <# Every stream of a compound file (an MSI is one): its path in the file -> SHA-256 of its bytes. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not ('WtfRelease.CompoundFile' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Runtime.InteropServices.ComTypes;
namespace WtfRelease {
    [ComImport, Guid("0000000d-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IEnumSTATSTG {
        [PreserveSig] int Next(uint count, [MarshalAs(UnmanagedType.LPArray), Out] System.Runtime.InteropServices.ComTypes.STATSTG[] items, out uint fetched);
        void Skip(uint count); void Reset(); void Clone(out IEnumSTATSTG copy);
    }
    [ComImport, Guid("0000000b-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IStorage {
        void CreateStream([MarshalAs(UnmanagedType.LPWStr)] string name, uint mode, uint r1, uint r2, out IStream stream);
        void OpenStream([MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr r1, uint mode, uint r2, out IStream stream);
        void CreateStorage([MarshalAs(UnmanagedType.LPWStr)] string name, uint mode, uint r1, uint r2, out IStorage storage);
        void OpenStorage([MarshalAs(UnmanagedType.LPWStr)] string name, IStorage priority, uint mode, IntPtr exclude, uint r1, out IStorage storage);
        void CopyTo(uint count, IntPtr exclude, IntPtr names, IStorage target);
        void MoveElementTo([MarshalAs(UnmanagedType.LPWStr)] string name, IStorage target, [MarshalAs(UnmanagedType.LPWStr)] string newName, uint flags);
        void Commit(uint flags); void Revert();
        void EnumElements(uint r1, IntPtr r2, uint r3, out IEnumSTATSTG items);
    }
    public static class CompoundFile {
        [DllImport("ole32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        static extern void StgOpenStorage(string name, IStorage priority, uint mode, IntPtr exclude, uint reserved, out IStorage storage);
        public static Dictionary<string, byte[]> Read(string path) {
            var found = new Dictionary<string, byte[]>(StringComparer.Ordinal);
            IStorage root;
            StgOpenStorage(path, null, 0x20, IntPtr.Zero, 0, out root);      // read, deny writing
            try { Walk(root, "", found); } finally { Marshal.FinalReleaseComObject(root); }
            return found;
        }
        static void Walk(IStorage storage, string prefix, Dictionary<string, byte[]> found) {
            IEnumSTATSTG items; storage.EnumElements(0, IntPtr.Zero, 0, out items);
            try {
                var one = new System.Runtime.InteropServices.ComTypes.STATSTG[1]; uint n;
                while (items.Next(1, one, out n) == 0 && n == 1) {
                    string name = prefix + one[0].pwcsName;
                    if (one[0].type == 1) {
                        found[name + "/"] = one[0].clsid.ToByteArray();
                        IStorage child; storage.OpenStorage(one[0].pwcsName, null, 0x10, IntPtr.Zero, 0, out child);
                        try { Walk(child, name + "/", found); } finally { Marshal.FinalReleaseComObject(child); }
                    } else {
                        IStream s; storage.OpenStream(one[0].pwcsName, IntPtr.Zero, 0x10, 0, out s);
                        IntPtr read = Marshal.AllocHGlobal(4);
                        try {
                            var all = new byte[one[0].cbSize]; int at = 0; var part = new byte[1 << 20];
                            while (at < all.Length) {
                                s.Read(part, Math.Min(part.Length, all.Length - at), read);
                                int got = Marshal.ReadInt32(read);
                                if (got <= 0) throw new System.IO.EndOfStreamException(name);
                                Buffer.BlockCopy(part, 0, all, at, got); at += got;
                            }
                            found[name] = all;
                        } finally { Marshal.FreeHGlobal(read); Marshal.FinalReleaseComObject(s); }
                    }
                }
            } finally { Marshal.FinalReleaseComObject(items); }
        }
    }
}
'@
    }
    $r = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { foreach ($e in [WtfRelease.CompoundFile]::Read((Resolve-Path -LiteralPath $Path).ProviderPath).GetEnumerator()) { $r[$e.Key] = [BitConverter]::ToString($sha.ComputeHash($e.Value)) } } finally { $sha.Dispose() }
    , $r
}

function Get-SignedMsiCopyProblem {
    <#
    Why -Signed is not -Unsigned plus a signature ('' when it is). Signing a package adds one or two streams to it (the
    signature, and a digest of the rest); every other stream must be there with the same bytes, and no new one.
    #>
    param([Parameter(Mandatory)][string]$Unsigned, [Parameter(Mandatory)][string]$Signed)
    $added = @("$([char]5)DigitalSignature", "$([char]5)MsiDigitalSignatureEx")
    try { $u = Get-CompoundFileStream $Unsigned; $s = Get-CompoundFileStream $Signed } catch { return "it cannot be read as a package: $($_.Exception.GetBaseException().Message)" }
    foreach ($a in $added) { if ($u.ContainsKey($a)) { return 'the unsigned package already carries a signature' } }
    if (-not $s.ContainsKey($added[0])) { return 'it carries no signature' }
    foreach ($k in $u.Keys) { if (-not $s.ContainsKey($k) -or $s[$k] -cne $u[$k]) { return 'it differs from the unsigned package in more than its signature' } }
    foreach ($k in $s.Keys) { if (-not $u.ContainsKey($k) -and $k -cnotin $added) { return 'it holds a stream the unsigned package does not have' } }
    ''
}

# The Windows Installer automation object, by late binding (both PowerShell editions). It wants plain values: a PSObject
# around a string is a type mismatch there.
function Invoke-ComMember($Object, [string]$Name, [Reflection.BindingFlags]$Kind, [object[]]$Arguments = @()) {
    $plain = [object[]]@(foreach ($a in $Arguments) { if ($a -is [psobject]) { $a.PSObject.BaseObject } else { $a } })
    $Object.GetType().InvokeMember($Name, $Kind, $null, $Object, $plain)
}
function Remove-ComObject($Object) { if ($null -ne $Object) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($Object) } }

function Read-MsiTable($Database, [string]$Table, [string[]]$Column) {
    # Rows as arrays of text. Windows Installer's SQL quotes names with backticks.
    $view = Invoke-ComMember $Database 'OpenView' InvokeMethod @("SELECT $(@($Column | ForEach-Object { '`' + $_ + '`' }) -join ',') FROM ``$Table``")
    try {
        $null = Invoke-ComMember $view 'Execute' InvokeMethod
        while ($r = Invoke-ComMember $view 'Fetch' InvokeMethod) {
            $row = @(for ($i = 1; $i -le $Column.Count; $i++) { "$(Invoke-ComMember $r 'StringData' GetProperty @([int]$i))" })
            Remove-ComObject $r
            , $row
        }
        $null = Invoke-ComMember $view 'Close' InvokeMethod
    } finally { Remove-ComObject $view }
}

function Save-MsiCabinet($Database, [string]$Path) {
    # The one cabinet embedded in the package.
    $found = 0
    $view = Invoke-ComMember $Database 'OpenView' InvokeMethod @('SELECT `Name`,`Data` FROM `_Streams`')
    try {
        $null = Invoke-ComMember $view 'Execute' InvokeMethod
        while ($r = Invoke-ComMember $view 'Fetch' InvokeMethod) {
            if ("$(Invoke-ComMember $r 'StringData' GetProperty @([int]1))" -like '*.cab') {
                $found++
                $size = [int](Invoke-ComMember $r 'DataSize' GetProperty @([int]2))
                $text = Invoke-ComMember $r 'ReadStream' InvokeMethod @([int]2, $size, [int]1)      # one character per byte
                [IO.File]::WriteAllBytes($Path, $script:Latin1.GetBytes([string]$text))
            }
            Remove-ComObject $r
        }
        $null = Invoke-ComMember $view 'Close' InvokeMethod
    } finally { Remove-ComObject $view }
    if ($found -ne 1) { throw "the package has $found cabinets, not one" }
}

function Expand-WtfMsi {
    <#
    Reads a package without installing it: writes the files it would install into the new folder -Destination and
    returns its Property table (ProductVersion, ProductCode, UpgradeCode, ...) as a hashtable.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    if (Test-Path -LiteralPath $Destination) { throw "$Destination already exists." }
    $msi = (Resolve-Path -LiteralPath $Path).ProviderPath
    $work = Join-Path ([IO.Path]::GetTempPath()) "wtf-msi-$([guid]::NewGuid().ToString('N'))"
    [void][IO.Directory]::CreateDirectory("$work\cab")
    try {
        $property = @{}; $folder = @{}; $component = @{}; $files = @()
        $installer = New-Object -ComObject WindowsInstaller.Installer; $db = $null
        try {
            $db = Invoke-ComMember $installer 'OpenDatabase' InvokeMethod @($msi, [int]0)      # read only
            foreach ($r in Read-MsiTable $db 'Property' 'Property', 'Value') { $property[$r[0]] = $r[1] }
            foreach ($r in Read-MsiTable $db 'Directory' 'Directory', 'Directory_Parent', 'DefaultDir') { $folder[$r[0]] = @($r[1], $r[2]) }
            foreach ($r in Read-MsiTable $db 'Component' 'Component', 'Directory_') { $component[$r[0]] = $r[1] }
            $files = @(Read-MsiTable $db 'File' 'File', 'Component_', 'FileName')
            Save-MsiCabinet $db "$work\package.cab"
        } finally { Remove-ComObject $db; Remove-ComObject $installer; [GC]::Collect(); [GC]::WaitForPendingFinalizers() }
        $null = & (Join-Path ([Environment]::GetFolderPath('System')) 'expand.exe') "$work\package.cab" '-F:*' "$work\cab"
        if ($LASTEXITCODE) { throw "its cabinet cannot be read (expand.exe exit code $LASTEXITCODE)" }
        $long = { param([string]$n) @((($n -split ':')[0]) -split '\|')[-1] }      # "short|long" -> long
        foreach ($f in $files) {
            $rel = & $long $f[2]; $d = $component[$f[1]]
            while ($d -cne 'SetupFolder') {
                if (-not $d -or -not $folder.ContainsKey($d)) { throw "$rel is outside the package's folder" }
                $rel = "$(& $long $folder[$d][1])\$rel"; $d = $folder[$d][0]
            }
            if ($rel -match '(^|\\)\.\.?(\\|$)|[/:]') { throw "'$rel' is not a file name a release has" }
            $to = Join-Path $Destination $rel
            if (Test-Path -LiteralPath $to) { throw "it installs $rel twice" }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath (Join-Path "$work\cab" $f[0]) -Destination $to
        }
        $property
    } finally { Remove-Item -LiteralPath $work -Recurse -Force }
}

function Get-PackagedPayloadProblem {
    <#
    Why the files in -Packaged (a package's, Expand-WtfMsi) are not the release's ('' when they are): the same list as
    -Payload, every script the payload's plus the project's signature, every other file the same bytes.
    #>
    param([Parameter(Mandatory)][string]$Packaged, [Parameter(Mandatory)][string]$Payload)
    $want = @(Get-RelativeFile $Payload); $have = @(Get-RelativeFile $Packaged)
    foreach ($f in $have) { if ($f -cnotin $want) { return "it installs $f, which the release does not have" } }
    foreach ($f in $want) { if ($f -cnotin $have) { return "it lacks $f" } }
    $scripts = @(Get-SignableScript $Payload)
    foreach ($f in $want) {
        $p = Join-Path $Packaged $f; $o = Join-Path $Payload $f
        $why = if ($f -cnotin $scripts) { if ((Get-Sha256 $p) -cne (Get-Sha256 $o)) { "it is not the release's file" } else { '' } }
               else { $x = Get-SignedScriptProblem -Unsigned $o -Signed $p; if ($x) { $x } else { Get-ReleaseSignatureProblem -Path $p } }
        if ($why) { return "${f}: $why" }
    }
    ''
}

function Get-ReleaseMsiProblem {
    <#
    Why a package must not be published as this version's ('' when it may): the project's signature on it, this
    version's product, and exactly the release's files, with signed scripts. It needs nothing but the package and the
    release's own unsigned payload, so it holds for a package just signed and for one found from an earlier attempt.
    -Unsigned: the check before signing, of everything but the package's own signature.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Payload, [Parameter(Mandatory)][string]$Version, [switch]$Unsigned)
    if (-not $Unsigned) { $why = Get-ReleaseSignatureProblem -Path $Path; if ($why) { return $why } }
    $x = Join-Path ([IO.Path]::GetTempPath()) "wtf-msi-files-$([guid]::NewGuid().ToString('N'))"
    try {
        try { $p = Expand-WtfMsi -Path $Path -Destination $x } catch { return "it cannot be read: $($_.Exception.GetBaseException().Message)" }
        foreach ($c in @(@('ProductVersion', $Version), @('ProductCode', (Get-WtfMsiProductCode $Version)), @('UpgradeCode', (Get-WtfMsiUpgradeCode)))) {
            if ("$($p[$c[0]])" -cne $c[1]) { return "its $($c[0]) is '$($p[$c[0]])', not $($c[1])" }
        }
        Get-PackagedPayloadProblem -Packaged $x -Payload $Payload
    } finally { if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Recurse -Force } }
}

Export-ModuleMember -Function New-Handoff, Get-HandoffProblem, Assert-Handoff, Get-SignableScript, Get-UnsignableScriptProblem, Get-SignedScriptProblem, Get-ReleaseSignatureProblem, New-SignedPayload, Get-SignedMsiCopyProblem, Expand-WtfMsi, Get-PackagedPayloadProblem, Get-ReleaseMsiProblem
