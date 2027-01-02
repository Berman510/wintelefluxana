<#
.SYNOPSIS
The engine side of the compiled setup and settings windows (wintelefluxana.exe setup, settings): one JSON request on standard input, one JSON
object per line on standard output. Not meant to be run by hand; use install.ps1 for that.

.DESCRIPTION
Request (UTF-8): { "schema": 1, "operation": "...", "parameters": { ... }, "secrets": { ... } }

  state         what is on this PC: the recorded install and its settings (no secrets), the collector package, HWiNFO,
                PawnIO; with the 2.0 collector also what there is to choose from (catalog) and what is off (choices).
                Changes nothing. Parameter: HWiNFOPath
  test-influx   reaches the InfluxDB server and reports its version. Parameter: InfluxUrl
  test-grafana  the installer's own check of the Grafana address, account and data source. SavedGrafanaToken: with the
                token an earlier install saved, which is used only for the address it was given for
  plan          install.ps1 -WhatIf with these parameters. Not with GenerateOnly: that writes the files either way
  install       install.ps1 -NonInteractive with these parameters
  pcs           install.ps1 -ListPcs with these parameters: which PC this is for the database, the question when there is
                one, and the other PCs whose history it could continue. An install that stops at that question says the same

Parameters are install.ps1 parameter names from the lists below; anything else is refused. Two are not passed as they are:
GrafanaCredential is the Grafana user name (its password is the secret GrafanaPassword), and GrafanaPassword without it
is the password for "admin" of the Grafana that -Local installs.

Secrets arrive on standard input only and become secure strings at once. They are never written to a file, an argument or
an environment variable, and every line this script writes has them blanked out.

install.ps1 runs in this process, so secrets reach it as secure strings. What it writes becomes
{"type":"log","level":"info|ok|warn|error","text":"..."} lines while it works; then one
{"type":"result","ok":true|false,"exitCode":n,"message":"...","data":{...}}. This script exits with that exit code
(install.ps1's own, or 2 for a request that is refused).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Windows PowerShell looks for modules in the user's own documents first. This runs elevated: only the folders that
# administrators alone can change.
if ($PSVersionTable.PSEdition -ne 'Core') { $env:PSModulePath = "$([Environment]::GetFolderPath('ProgramFiles'))\WindowsPowerShell\Modules;$PSHOME\Modules" }

# ------------------------------------------------------------------ the output channel
# Everything goes through this writer: it also stands in for the console, so what a program or a module writes straight to
# the host becomes a log line too, and cannot break the one-object-per-line format. (C# 5: Windows PowerShell compiles it.)
if (-not ('WTF.SetupChannel' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Text;

namespace WTF
{
    public sealed class SetupChannel : TextWriter
    {
        private readonly StreamWriter _out;
        private readonly object _gate = new object();
        private readonly StringBuilder _line = new StringBuilder();
        private readonly List<SecureString> _secrets = new List<SecureString>();
        private readonly string _level;
        private readonly SetupChannel _main;
        private bool _gone;
        private bool _return;
        private string _held;      // lines that end like the beginning of a secret, until the next line is there

        public SetupChannel(Stream output) { _out = new StreamWriter(output, new UTF8Encoding(false)); _level = "info"; _main = this; }

        // Standard error: the same channel, another level.
        public SetupChannel(SetupChannel main, string level) { _main = main; _level = level; }

        public override Encoding Encoding { get { return Encoding.UTF8; } }

        public void Hide(SecureString secret) { _secrets.Add(secret); }

        public string Scrub(string text)
        {
            if (string.IsNullOrEmpty(text)) return text ?? "";
            foreach (SecureString s in _main._secrets)
            {
                if (s.Length < 4) continue;      // too short to look for: it would blank ordinary words (as in install.ps1)
                IntPtr p = Marshal.SecureStringToBSTR(s);
                try { text = text.Replace(Marshal.PtrToStringBSTR(p), "********"); }
                finally { Marshal.ZeroFreeBSTR(p); }
            }
            // PowerShell breaks the lines of an error at the width of the console, in the middle of a secret as well: look
            // again without the white space.
            foreach (string s in Bare())
            {
                List<int> at;
                string view = View(text, out at);
                for (int i = view.LastIndexOf(s, StringComparison.Ordinal); i >= 0; i = i == 0 ? -1 : view.LastIndexOf(s, i - 1, StringComparison.Ordinal))
                {
                    int from = at[i], to = at[i + s.Length - 1] + 1;
                    text = text.Substring(0, from) + "********" + text.Substring(to);
                    view = View(text, out at);
                    if (i > view.Length) i = view.Length;
                }
            }
            return text;
        }

        // The secrets without white space, those long enough to look for.
        private List<string> Bare()
        {
            List<string> all = new List<string>();
            foreach (SecureString s in _main._secrets)
            {
                IntPtr p = Marshal.SecureStringToBSTR(s);
                try
                {
                    List<int> at;
                    string one = View(Marshal.PtrToStringBSTR(p), out at);
                    if (one.Length >= 4) all.Add(one);
                }
                finally { Marshal.ZeroFreeBSTR(p); }
            }
            return all;
        }

        // The text without what PowerShell can put into the middle of a secret where it breaks a line: white space, colors
        // and PowerShell 7's "     | " in front of the next line. at: where each character was.
        private static string View(string text, out List<int> at)
        {
            StringBuilder b = new StringBuilder();
            at = new List<int>();
            bool start = false;
            for (int i = 0; i < text.Length; i++)
            {
                char c = text[i];
                if (c == '\u001b' && i + 1 < text.Length && text[i + 1] == '[')
                {
                    i += 2;
                    while (i < text.Length && !(text[i] >= '@' && text[i] <= '~')) i++;
                    continue;
                }
                if (c == '\n') { start = true; continue; }
                if (char.IsWhiteSpace(c)) continue;
                if (start && c == '|' && i + 1 < text.Length && text[i + 1] == ' ') { start = false; continue; }
                start = false;
                b.Append(c); at.Add(i);
            }
            return b.ToString();
        }

        // Whether the text ends with the beginning of a secret, whose rest may be on the next line.
        private bool MayGoOn(string text)
        {
            List<int> at;
            string view = View(text, out at);
            foreach (string s in Bare())
                for (int n = Math.Min(s.Length - 1, view.Length); n > 0; n--)
                    if (string.CompareOrdinal(view, view.Length - n, s, 0, n) == 0) return true;
            return false;
        }

        public void Log(string level, string text)
        {
            foreach (string one in Scrub(text).Replace("\r\n", "\n").Split('\n'))
                _main.Send("{\"type\":\"log\",\"level\":" + Quote(level) + ",\"text\":" + Quote(one.TrimEnd()) + "}");
        }

        public void Result(bool ok, int exitCode, string message, string dataJson)
        {
            _main.Send("{\"type\":\"result\",\"ok\":" + (ok ? "true" : "false") + ",\"exitCode\":" + exitCode + ",\"message\":" + Quote(Scrub(message)) + ",\"data\":" + dataJson + "}");
        }

        // A program that draws a progress line ends it with a carriage return only: the last state of the line counts.
        public override void Write(char c)
        {
            string done = null;
            lock (_gate)
            {
                if (c == '\r') { _return = true; return; }
                if (c == '\n')
                {
                    done = _line.ToString(); _line.Length = 0; _return = false;
                    if (_held != null) { done = _held + "\n" + done; _held = null; }
                    if (done.Length < 65536 && MayGoOn(done)) { _held = done; done = null; }
                }
                else { if (_return) { _line.Length = 0; _return = false; } _line.Append(c); }
            }
            if (done != null) LogLines(done);
        }

        public void Finish()
        {
            string rest;
            lock (_gate) { rest = (_held == null ? "" : _held + "\n") + _line.ToString(); _line.Length = 0; _held = null; }
            LogLines(rest);
        }

        private void LogLines(string text)
        {
            foreach (string one in Scrub(text).Split('\n'))
                if (one.Trim().Length > 0) Log(_level, one);
        }

        private void Send(string line)
        {
            lock (_gate)
            {
                if (_gone) return;
                // Nobody reads any more (the wizard ended): an install goes on to its end, or to its own rollback.
                try { _out.WriteLine(line); _out.Flush(); } catch (IOException) { _gone = true; } catch (ObjectDisposedException) { _gone = true; }
            }
        }

        private static string Quote(string s)
        {
            StringBuilder b = new StringBuilder("\"");
            foreach (char c in s ?? "")
            {
                if (c == '"' || c == '\\') b.Append('\\').Append(c);
                else if (c < ' ' || c == '\u007f' || c == '\u2028' || c == '\u2029' || char.IsSurrogate(c)) b.Append("\\u").Append(((int)c).ToString("x4"));
                else b.Append(c);
            }
            return b.Append('"').ToString();
        }
    }
}
'@
}
$setupChannel = New-Object WTF.SetupChannel ([Console]::OpenStandardOutput())
$setupErrors = New-Object WTF.SetupChannel ($setupChannel, 'warn')

# ------------------------------------------------------------------ what may be asked
$setupInstallParameters = @{
    Upgrade = 'switch'; Repair = 'switch'; Local = 'switch'; GenerateOnly = 'switch'; MigrateLegacy = 'switch'; KeepLegacy = 'switch'; KeepLocalStack = 'switch'
    InfluxUrl = 'url'; InfluxVersion = '^(auto|1|2|3)$'; Database = 'text'; Username = 'text?'; Organization = 'text'
    RetentionDays = 'number'; GrafanaLan = 'switch'; GrafanaAnonymous = 'switch'
    SensorSource = '^(lhm|hwinfo)$'; CollectorDir = 'folder'; AllowUntrustedCollector = 'switch'; AppDir = 'folder'; AllowUntrustedApp = 'switch'
    HWiNFOPath = 'folder'; InstallHWiNFO = 'switch'; ConfigureHWiNFO = 'switch'; InstallPawnIO = 'switch'
    PresentMon = 'switch'; WireView = 'switch'; DiskBuffer = 'switch'; FrameCapture = 'switch'
    Tray = 'switch'; TrayAllUsers = 'switch'; TrayStartup = 'switch'; ResumeAfterRestart = 'switch'
    ExcludeSensor = 'list'; HideSensor = 'list'; HidePanel = 'list'
    CaseDisplay = '^(Wide|Tall|Small|None)$'; FirstDashboard = '^(Canvas|Full|Phone)$'; Dashboards = '^(None|(Canvas|Full|Phone|AllPCs|Case)(,(Canvas|Full|Phone|AllPCs|Case))*)$'; DashboardUpdate = '^(Keep|Copy|Replace)$'; ForgetGrafanaToken = 'switch'
    GrafanaUrl = 'url'; GrafanaDatasource = 'text'; GrafanaCredential = 'text'; DashboardLink = 'url?'; OutputDir = 'folder'
    PcName = 'text'; ContinuePc = 'text'; ReadUsername = 'text'
}
$setupInstallSecrets = 'Password', 'Token', 'GrafanaToken', 'GrafanaPassword', 'ReadPassword', 'ReadToken'
$setupOperations = @{
    'state'        = @{ Parameters = @{ HWiNFOPath = 'folder' }; Secrets = @() }
    'test-influx'  = @{ Parameters = @{ InfluxUrl = 'url' }; Required = @('InfluxUrl'); Secrets = @() }
    'test-grafana' = @{ Parameters = @{ GrafanaUrl = 'url'; GrafanaDatasource = 'text'; GrafanaCredential = 'text'; SavedGrafanaToken = 'switch' }; Required = @('GrafanaUrl'); Secrets = @('GrafanaToken', 'GrafanaPassword') }
    'plan'         = @{ Parameters = $setupInstallParameters; Secrets = $setupInstallSecrets }
    'install'      = @{ Parameters = $setupInstallParameters; Secrets = $setupInstallSecrets }
    'pcs'          = @{ Parameters = $setupInstallParameters; Secrets = $setupInstallSecrets }
}

function Stop-SetupRequest([string]$Why) { $e = New-Object Exception $Why; $e.Data['Refused'] = $true; throw $e }

function ConvertTo-SetupSecret {
    # Character by character: ConvertTo-SecureString -AsPlainText would put the text into PowerShell's own command logging.
    [OutputType([securestring])]
    param([AllowEmptyString()][string]$Value)
    $s = New-Object Security.SecureString
    foreach ($c in $Value.ToCharArray()) { $s.AppendChar($c) }
    $s.MakeReadOnly()
    $s
}

function Get-SetupMember($Element) {
    # The members of a JSON object: name (JSON allows any text) and element. A name given twice is refused.
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in @($Element.ChildNodes)) {
        $name = if ($n.HasAttribute('item')) { $n.GetAttribute('item') } else { $n.LocalName }
        if (-not $seen.Add($name)) { Stop-SetupRequest 'The request gives a name twice.' }
        [pscustomobject]@{ Name = $name; Type = $n.GetAttribute('type'); Element = $n }
    }
}

function ConvertFrom-SetupValue([string]$Name, [string]$Kind, $Member) {
    # A value of the kind the parameter has, or a refusal that names the parameter and never repeats the value.
    $text = $Member.Element.InnerText
    if ($Kind -eq 'switch') { if ($Member.Type -ne 'boolean') { Stop-SetupRequest "$Name must be true or false." }; return ($text -eq 'true') }
    if ($Kind -eq 'number') {
        if ($Member.Type -ne 'number' -or $text -notmatch '^\d{1,6}$') { Stop-SetupRequest "$Name must be a whole number from 0 to 999999." }
        return [int]$text
    }
    if ($Kind -eq 'list') {
        # The limits of the choices file (SensorChoices.psm1), which install.ps1 checks again.
        if ($Member.Type -ne 'array') { Stop-SetupRequest "$Name must be a list." }
        if ($Member.Element.ChildNodes.Count -gt 5000) { Stop-SetupRequest "$Name has more than 5000 entries." }
        $list = New-Object Collections.Generic.List[string]
        foreach ($n in $Member.Element.ChildNodes) {
            $one = $n.InnerText
            if ($n.GetAttribute('type') -ne 'string' -or $one.Length -eq 0 -or $one.Length -gt 512 -or $one -match '\p{Cc}') { Stop-SetupRequest "$Name has an entry that is not a text of 1 to 512 characters, or holds control characters." }
            $list.Add($one)
        }
        return , $list.ToArray()      # the comma keeps none or one an array
    }
    if ($Member.Type -ne 'string') { Stop-SetupRequest "$Name must be text." }
    if ($text.Length -gt 2048 -or $text -match '[\x00-\x1f\x7f]') { Stop-SetupRequest "$Name is too long or holds control characters." }
    if ($Kind.EndsWith('?')) { if ($text -eq '') { return '' }; $Kind = $Kind.TrimEnd('?') }
    switch -Regex ($Kind) {
        '^text$' { if (-not $text.Trim()) { Stop-SetupRequest "$Name is empty." } }
        '^url$' {
            $u = $null
            if (-not [uri]::TryCreate($text, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https' -or -not $u.Host) { Stop-SetupRequest "$Name must be a full address that starts with http:// or https://." }
            if ($u.UserInfo) { Stop-SetupRequest "$Name must not hold a user name or password." }
        }
        '^folder$' { if ($text -notmatch '^[A-Za-z]:\\' -or $text.Substring(2) -match '[:*?"<>|]') { Stop-SetupRequest "$Name must be a full path on this PC." } }
        '^\^' { if ($text -cnotmatch $Kind) { Stop-SetupRequest "$Name has a value setup does not know." } }
    }
    $text
}

function Read-SetupRequest {
    # Standard input to its end. Its bytes are cleared once read, and nothing of a request that is refused is repeated.
    # 16 MB: the three lists, full (5000 entries of 512 characters each), fit. The rest of a larger one is read and dropped:
    # who sent it is still writing, and would not see the refusal otherwise.
    $in = [Console]::OpenStandardInput(); $buffer = New-Object IO.MemoryStream; $part = New-Object byte[] 65536
    while (($n = $in.Read($part, 0, $part.Length)) -gt 0) { if ($buffer.Length -le 16MB) { $buffer.Write($part, 0, $n) } }
    [Array]::Clear($part, 0, $part.Length)
    if ($buffer.Length -eq 0 -or $buffer.Length -gt 16MB) { [Array]::Clear($buffer.GetBuffer(), 0, [int]$buffer.Length); Stop-SetupRequest 'No request arrived on standard input, or it is too large.' }
    $bytes = $buffer.ToArray()
    $at = if ($bytes.Length -gt 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
    try {
        if ($PSVersionTable.PSEdition -ne 'Core') { Add-Type -AssemblyName System.Runtime.Serialization }
        $doc = New-Object Xml.XmlDocument
        # This reader and not ConvertFrom-Json: its errors would quote the request, secrets and all.
        try {
            $reader = [Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader($bytes, $at, $bytes.Length - $at, [Xml.XmlDictionaryReaderQuotas]::Max)
            $doc.Load($reader)
        } catch { Stop-SetupRequest 'The request is not valid JSON.' } finally { if ($reader) { $reader.Dispose() } }
    } finally { [Array]::Clear($bytes, 0, $bytes.Length); [Array]::Clear($buffer.GetBuffer(), 0, [int]$buffer.Length) }
    if ($doc.DocumentElement.GetAttribute('type') -ne 'object') { Stop-SetupRequest 'The request is not a JSON object.' }
    $top = @{}
    foreach ($m in Get-SetupMember $doc.DocumentElement) {
        if ($m.Name -cnotin 'schema', 'operation', 'parameters', 'secrets') { Stop-SetupRequest 'The request holds something other than schema, operation, parameters and secrets.' }
        $top[$m.Name] = $m
    }
    # Secrets first, so that whatever is refused below cannot repeat one.
    $secrets = @{}
    if ($top.secrets) {
        if ($top.secrets.Type -ne 'object') { Stop-SetupRequest 'secrets must be an object.' }
        foreach ($m in Get-SetupMember $top.secrets.Element) {
            if ($m.Type -ne 'string') { Stop-SetupRequest 'A secret must be text.' }
            $s = ConvertTo-SetupSecret $m.Element.InnerText
            $setupChannel.Hide($s)
            $m.Element.InnerText = ''
            $secrets[$m.Name] = $s
        }
    }
    if (-not $top.schema -or $top.schema.Type -ne 'number' -or $top.schema.Element.InnerText -ne '1') { Stop-SetupRequest 'This setup understands schema 1 only: the wizard and these setup files are of different versions.' }
    $operation = if ($top.operation -and $top.operation.Type -eq 'string') { $top.operation.Element.InnerText } else { '' }
    if ($operation -cnotin $setupOperations.Keys) { Stop-SetupRequest 'The request names no operation setup knows.' }
    $rules = $setupOperations[$operation]
    foreach ($n in $secrets.Keys) { if ($n -cnotin $rules.Secrets) { Stop-SetupRequest "A secret in the request is not one that '$operation' takes." } }
    $parameters = @{}
    if ($top.parameters) {
        if ($top.parameters.Type -ne 'object') { Stop-SetupRequest 'parameters must be an object.' }
        foreach ($m in Get-SetupMember $top.parameters.Element) {
            if ($m.Name -cnotin $rules.Parameters.Keys) { Stop-SetupRequest "A parameter in the request is not one that '$operation' takes$(if ($m.Name -cmatch '^[A-Za-z]{2,40}$') { ": $($m.Name)" })." }
            $parameters[$m.Name] = ConvertFrom-SetupValue $m.Name $rules.Parameters[$m.Name] $m
        }
    }
    foreach ($n in @($rules.Required | Where-Object { $_ })) { if (-not $parameters.ContainsKey($n)) { Stop-SetupRequest "'$operation' needs $n." } }
    if ($operation -eq 'plan' -and $parameters.GenerateOnly) { Stop-SetupRequest "'plan' changes nothing, and GenerateOnly writes its files either way: use 'install'." }
    if ($parameters.ContainsKey('GrafanaCredential')) {
        if (-not $secrets.ContainsKey('GrafanaPassword')) { Stop-SetupRequest 'A Grafana user name needs its password (GrafanaPassword).' }
        $parameters.GrafanaCredential = New-Object Management.Automation.PSCredential ($parameters.GrafanaCredential, $secrets.GrafanaPassword)
        $secrets.Remove('GrafanaPassword')
    }
    [pscustomobject]@{ Operation = $operation; Parameters = $parameters; Secrets = $secrets }
}

# ------------------------------------------------------------------ the operations
function Get-SetupProperty($Object, [string]$Name) { if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.PSObject.Properties[$Name].Value } else { $null } }

function Test-SetupFileLocked([string]$Path) {
    # Whether a file is there that this account may not read. (Test-Path says "not there" for both.)
    try { [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete').Dispose(); $false }
    catch { $_.Exception.GetBaseException() -is [UnauthorizedAccessException] }
}

function Get-SetupSavedToken([string]$Url) {
    # The Grafana token an earlier install saved, when it is for this address: install.ps1 uses it for no other. Else $null.
    # What goes wrong is not repeated: a message about the file could quote it.
    $file = Join-Path $env:ProgramData 'wintelefluxana\grafana-token.json'
    if (-not $Url -or -not [IO.File]::Exists($file)) { return $null }
    $saved = try { [IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { $null }
    Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
    if (-not (Test-SameServer "$(Get-SetupProperty $saved 'url')" $Url) -or -not "$(Get-SetupProperty $saved 'token')") { return $null }
    $token = ConvertTo-SetupSecret "$($saved.token)"
    $setupChannel.Hide($token)
    $token
}

function Get-SetupOutputDirectory([string]$Default, [string[]]$AdminRoots, [bool]$Elevated) {
    # Where generated files are suggested to go: the installer's own folder, unless this account may not write there.
    $full = [IO.Path]::GetFullPath($Default).TrimEnd('\') + '\'
    if ($Elevated -or -not @($AdminRoots | Where-Object { $_ -and $full.StartsWith($_.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })) { return $Default }
    $own = [Environment]::GetFolderPath('MyDocuments')
    if ($own -notmatch '^[A-Za-z]:\\') { $own = [Environment]::GetFolderPath('UserProfile') }      # documents kept on a server
    Join-Path $own 'wintelefluxana'
}

function Get-SetupPackage([string]$SetupFolder, [string]$InstallDir, $Manifest) {
    # The 2.0 app and collector that came with these setup files, as the installer will judge them:
    #  package: its folder; trust: pinned, signed or untrusted; problem: why the installer would stop at it;
    #  consent: a development build this install does not have yet, which the installer takes only with -AllowUntrustedApp
    #  or -AllowUntrustedCollector.
    # Only looks. A package with a problem never asks for consent: no answer makes a damaged one acceptable.
    $app = [ordered]@{ package = $null; trust = $null; problem = $null; consent = $false }
    $found = Find-SetupPackage -SetupFolder $SetupFolder -Kind app
    if ($found) {
        $plan = Get-AppPlan -SetupFolder $SetupFolder -InstallRoot (Split-Path -Parent $InstallDir) -AllowUntrusted -Manifest $Manifest
        $app.package = $found
        if ($plan.Problem) { $app.problem = $plan.Problem }
        elseif ($plan.Check) { $app.trust = $plan.Check.Trust; $app.consent = $plan.Action -eq 'install' -and $app.trust -eq 'untrusted' -and $plan.Check.ManifestSha256 -ine $plan.RecordedSha256 }
    }
    $recorded = Get-PackageRecord -Manifest $Manifest -Kind collector
    $collector = [ordered]@{ package = $null; trust = $null; problem = $null; consent = $false; installed = [bool]"$(Get-SetupProperty (Get-SetupProperty $Manifest 'settings') 'sensorSource')" }
    $found = Find-SetupPackage -SetupFolder $SetupFolder -Kind collector
    if ($found) {
        $collector.package = $found
        $check = Confirm-CollectorPackage -Path $found -AllowUntrusted -Recorded $recorded
        if ($check.Problem) { $collector.problem = "The collector package in '$found' was not accepted: $("$($check.Problem)".TrimEnd('.'))." }
        else { $collector.trust = $check.Trust; $collector.consent = $check.Trust -eq 'untrusted' -and $check.ManifestSha256 -ine "$(Get-SetupProperty $recorded 'manifestSha256')" }
    }
    @{ App = $app; Collector = $collector }
}

function Read-SetupCatalog([string]$Path) {
    # What there is to choose from, as the text of the file on one line ('null': no file, or one that cannot be used). Passed on as it is:
    # turning hundreds of sensors into objects and back takes Windows PowerShell seconds, and it stops at a nesting depth.
    # Checked by a real JSON reader, so that a damaged file cannot break the answer it is put in.
    if (-not [IO.File]::Exists($Path)) { return 'null' }
    $reader = $null
    try {
        if ((New-Object IO.FileInfo $Path).Length -gt 32MB) { throw 'it is too large' }
        $bytes = [IO.File]::ReadAllBytes($Path)
        $at = if ($bytes.Length -gt 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
        if ($PSVersionTable.PSEdition -ne 'Core') { Add-Type -AssemblyName System.Runtime.Serialization }
        $doc = New-Object Xml.XmlDocument
        $reader = [Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader($bytes, $at, $bytes.Length - $at, [Xml.XmlDictionaryReaderQuotas]::Max)
        $doc.Load($reader)
        $top = @{}; foreach ($n in $doc.DocumentElement.ChildNodes) { $top[$n.LocalName] = $n }
        if ("$($top.schemaVersion.InnerText)" -ne '1' -or -not $top.sensors -or -not $top.sections -or $top.sensors.GetAttribute('type') -ne 'array' -or $top.sections.GetAttribute('type') -ne 'array') { throw 'it is not a catalog this version knows' }
        # Line breaks in JSON are only between its parts, never inside a text.
        return ([Text.Encoding]::UTF8.GetString($bytes, $at, $bytes.Length - $at) -replace '[\r\n]+', ' ').Trim()
    } catch { $setupChannel.Log('warn', "$Path cannot be used: $($_.Exception.Message)"); return 'null' } finally { if ($reader) { $reader.Dispose() } }
}

function Get-SetupState([hashtable]$Parameters) {
    $scripts = $PSScriptRoot; $root = Split-Path -Parent $scripts
    foreach ($m in 'Wtf.Common', 'AppInstall', 'CollectorInstall', 'HWiNFO.Setup', 'PawnIO', 'FrameCapture', 'Uninstall', 'AppStartup', 'SensorChoices', 'Dashboards') { Import-Module (Join-Path $scripts "$m.psm1") -Force }
    $dataRoot = Join-Path $env:ProgramData 'wintelefluxana'
    $manifestPath = Get-WtfManifestPath -DataRoot $dataRoot
    $keptPath = Get-KeptRecordPath -DataRoot $dataRoot
    $elevated = Test-WtfElevated
    # The records of an install are for administrators only: without those rights, say so rather than "not installed".
    $locked = -not $elevated -and ((Test-SetupFileLocked $manifestPath) -or (Test-SetupFileLocked $keptPath))
    $conflict = $null; $manifest = $null; $kept = $null
    if (-not $locked) {
        try { $manifest = Read-WtfManifest -Path $manifestPath; if (-not $manifest) { $kept = Read-KeptRecord -Path $keptPath } }
        catch { $conflict = [ordered]@{ code = 6; message = "$($_.Exception.Message)" } }
    }
    $package = Get-WtfPackage
    if (-not $conflict) {
        $c = Get-InstallConflict -Package $package -InstalledVersion $(if ($manifest) { "$($manifest.version)" })
        if ($c) { $conflict = [ordered]@{ code = $c.Code; message = $c.Message } }
    }
    $installed = $null; $settings = [ordered]@{}; $s = Get-SetupProperty $manifest 'settings'
    if ($manifest) {
        $installed = [ordered]@{ version = "$($manifest.version)"; mode = "$($manifest.mode)"; installedAt = "$(if ($manifest.installedAt -is [datetime]) { $manifest.installedAt.ToString('yyyy-MM-dd') } else { "$($manifest.installedAt)" -replace 'T.*$', '' })" }
        # Named one by one: what is recorded for other uses (paths, accounts) is not the wizard's business.
        foreach ($k in 'influxUrl', 'influxVersion', 'database', 'username', 'organization', 'retentionDays', 'grafanaLan', 'grafanaAnonymous', 'grafanaUrl', 'grafanaDatasource', 'dashboardLink', 'sensorSource',
            'presentMon', 'wireView', 'diskBuffer', 'tray', 'trayAllUsers', 'trayStartup', 'resumeAfterRestart', 'caseDisplay', 'firstDashboard', 'pawnIODeclined', 'keepLocalStack') {
            $v = Get-SetupProperty $s $k
            if ($null -ne $v -and "$v" -ne '') { $settings[$k] = $v }
        }
        # What this install has, also one from before there was a choice. One text: names with commas between them.
        $names = (Get-DashboardChoice -Settings $s -Local:("$($manifest.mode)" -eq 'local') -Collector2:([bool]"$(Get-SetupProperty $s 'sensorSource')")).Names
        $settings['dashboards'] = if ($names.Count) { $names -join ',' } else { 'None' }
    }
    $installDir = if ("$(Get-SetupProperty $s 'installDir')") { "$($s.installDir)" } else { Join-Path $env:ProgramFiles 'wintelefluxana\telegraf' }
    $found = Find-PresentMonConsole -InstallRoot (Split-Path -Parent $installDir)

    $packages = Get-SetupPackage -SetupFolder $root -InstallDir $installDir -Manifest $manifest

    # What is off and what there is to choose from; neither without the 2.0 collector, or before an install made a catalog.
    $choices = $null
    if ("$(Get-SetupProperty $s 'sensorSource')") {
        $dataDir = if ("$(Get-SetupProperty $s 'dataDir')") { "$($s.dataDir)" } else { Join-Path $dataRoot 'telegraf' }
        $script:setupCatalog = Read-SetupCatalog (Join-Path $dataDir 'dashboard-catalog.json')
        if ($script:setupCatalog -ne 'null') {
            try {
                # Lists made anew: Windows PowerShell writes one that came out of another object as { "value": [...], "Count": n }.
                $c = Read-SensorChoice -Path (Join-Path $dataDir 'sensor-choices.json')
                $choices = [ordered]@{ notCollected = @(foreach ($i in $c.NotCollected) { $i }); hiddenSensors = @(foreach ($i in $c.HiddenSensors) { $i }); hiddenPanels = @(foreach ($i in $c.HiddenPanels) { $i }) }
            }
            catch { $setupChannel.Log('warn', "$($_.Exception.Message)"); $script:setupCatalog = 'null' }      # nothing to choose from rather than a wrong picture of what is off
        }
    }
    # Turned off in Task Manager: by the tray's user, or by the person at this desktop when it is everyone's.
    $trayUsers = @(if ("$(Get-SetupProperty $s 'trayUser')") { "$($s.trayUser)" } elseif ((Get-SetupProperty $s 'trayAllUsers')) { $here = (Get-Process -Id $PID).SessionId; Get-DesktopUser | Where-Object { $_.SessionId -eq $here } | ForEach-Object Sid })
    $startup = Get-TrayStartupChoice -Manifest $manifest -UserSid $trayUsers

    $hwArgs = @{}; if ($Parameters.HWiNFOPath) { $hwArgs.Path = $Parameters.HWiNFOPath }
    $hw = Get-HwinfoStatus @hwArgs
    $hwinfo = [ordered]@{ state = $hw.State; message = (Get-HwinfoStateMessage -Status $hw); winget = [bool]$hw.Winget
        canStart = [bool]($hw.Session.CanLaunch -and $hw.Main -and $hw.Main.Signed)
        changes = @(Get-HwinfoConfigChange -Ini $hw.Ini | ForEach-Object { $_.Label }) }      # a missing HWiNFO starts with none of them set

    # The "telegraf" service of installs made before 1.0's own service: install.ps1 stops until told what to do with it.
    $old = Get-ServiceInfo 'telegraf'
    $grafanaData = Join-Path $dataRoot 'grafana\data\grafana.db'
    [ordered]@{
        version = Get-WtfVersion; elevated = $elevated; needsAdministrator = $locked
        pcName = Get-WtfHostName      # the name this PC's data is stored under
        installed = $installed; settings = $settings; conflict = $conflict
        trayStartup = $startup; choices = $choices      # and catalog, added as it is to the answer (Read-SetupCatalog)
        frameCapture = Get-FrameCaptureChoice -Settings $s -Found $found
        gameReadings = Get-GameReadingChoice -Settings $s      # what PresentMon means with LibreHardwareMonitor
        localStack = [bool](($manifest -and ($manifest.mode -eq 'local' -or "$(Get-SetupProperty $manifest.paths 'localInfluxDb')")) -or ($kept -and (Get-KeptStack $kept)))
        grafanaExists = [IO.File]::Exists($grafanaData)      # Test-Path throws where this account may not look
        grafanaTokenSaved = [bool](Get-SetupSavedToken "$(Get-SetupProperty $s 'grafanaUrl')")      # that there is one, never the token
        folders = [ordered]@{ program = (Split-Path -Parent $installDir); data = $dataRoot }
        app = $packages.App; collector = $packages.Collector; hwinfo = $hwinfo
        pawnio = [ordered]@{ installed = [bool]@(Get-PawnIOUninstallEntry).Count; winget = [bool]$hw.Winget }
        sourceNote = @(Get-SensorSourceNote -Source lhm -NoOption)
        legacy = [bool]($old -and (Test-WintelefluxanaConfig (Get-ServiceConfigPath $old.PathName)))
        outputDir = Get-SetupOutputDirectory -Default (Get-DefaultOutputDirectory -Package $package -ScriptRoot $root -DataRoot $dataRoot) -AdminRoots $dataRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)} -Elevated $elevated
    }
}

function Test-SetupInflux([hashtable]$Parameters) {
    foreach ($m in 'Wtf.Common', 'Influx') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Force }
    $v = Get-InfluxVersion -Url $Parameters.InfluxUrl
    [ordered]@{ major = [int]$v.Major; version = $setupChannel.Scrub("$($v.Version)"); product = $setupChannel.Scrub("$($v.Product)") }
}

function Test-SetupGrafana([hashtable]$Parameters, [hashtable]$Secrets) {
    foreach ($m in 'Wtf.Common', 'Grafana') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Force }
    $source = if ($Parameters.GrafanaDatasource) { $Parameters.GrafanaDatasource } else { 'PC Metrics' }
    $data = [ordered]@{ version = ''; identity = ''; advice = ''; firstOrganization = $false; problems = @() }
    try {
        $c = if ($Parameters.GrafanaCredential) { New-GrafanaConnection -Url $Parameters.GrafanaUrl -Credential $Parameters.GrafanaCredential }
            else { New-GrafanaConnection -Url $Parameters.GrafanaUrl -Token $Secrets.GrafanaToken }
        $t = Test-GrafanaConnection $c -Datasource $source
        $data.version = $setupChannel.Scrub("$($t.Version)"); $data.identity = $setupChannel.Scrub("$($t.Identity)")
        $data.problems = @($t.Problems | ForEach-Object { $setupChannel.Scrub("$_") })
        $data.advice = $setupChannel.Scrub("$(Get-GrafanaOrgAdvice $t)"); $data.firstOrganization = $t.OrgId -eq 1
    } catch { $data.problems = @($setupChannel.Scrub("$($_.Exception.Message)")) }
    $data
}

function Write-SetupRecord($Record) {
    # One thing install.ps1 wrote, with the level its colour stands for.
    if ($Record -is [Management.Automation.InformationRecord] -and @($Record.Tags) -contains 'wtf-pcs') { $script:setupPcs = $Record.MessageData }
    elseif ($Record -is [Management.Automation.InformationRecord]) {
        $m = $Record.MessageData; $colour = "$(Get-SetupProperty $m 'ForegroundColor')"
        $level = switch ($colour) { 'Green' { 'ok' } 'Yellow' { 'warn' } 'Red' { 'error' } default { 'info' } }
        if ($level -eq 'error') { $script:setupError = "$m" -replace '^ERROR: ', '' }
        $setupChannel.Log($level, "$m")
    }
    elseif ($Record -is [Management.Automation.WarningRecord]) { $setupChannel.Log('warn', "$Record") }
    else { $setupChannel.Log('info', "$Record") }
}

function Test-SetupWindowRefusal([int]$ExitCode) {
    # The installer stopped because another setup window runs from a folder it replaces (Get-OpenSetupProblem, AppInstall.psm1).
    $ExitCode -eq 2 -and "$script:setupError" -match 'setup window is open'
}

function Get-SetupPcData {
    # What install.ps1 found out about this PC (Get-PcOverview in PcIdentity.psm1), or nothing. Lists made anew, as in the state.
    $p = $script:setupPcs
    if (-not $p) { return $null }
    $plain = { param($q)
        if (-not $q) { return $null }
        [ordered]@{ title = $q.title; text = $setupChannel.Scrub("$($q.text)"); selected = $q.selected; proposed = $q.proposed
            options = @(foreach ($o in $q.options) { [ordered]@{ name = "$($o.name)"; label = "$($o.label)"; description = $setupChannel.Scrub("$($o.description)") } }); new = [ordered]@{ label = $q.new.label; description = $q.new.description } } }
    [ordered]@{ checked = [bool]$p.checked; present = "$($p.present)"; action = "$($p.action)"; reason = "$($p.reason)"; name = "$($p.name)"; message = $setupChannel.Scrub("$($p.message)")
        question = (& $plain $p.question); choose = (& $plain $p.choose) }
}

function Get-SetupResultMessage([int]$ExitCode, [string]$Operation, [hashtable]$Parameters) {
    if ($ExitCode -eq 0) {
        if ($Operation -eq 'pcs') { return $(if ($script:setupPcs.checked) { 'The database was looked at.' } else { 'No login here can read the database.' }) }
        if ($Operation -eq 'plan') { return 'Nothing was changed. The log lists what setup would do, and names the generated files you can look at.' }
        if ($Parameters.GenerateOnly) { return 'The files are ready. Nothing was installed.' }
        return 'wintelefluxana is set up, and new readings arrive in InfluxDB.'
    }
    if ($ExitCode -eq 10) { return 'wintelefluxana is set up, but the readings could not be checked: the account may write to InfluxDB, not read. Look at the dashboard in Grafana.' }
    if (Test-SetupWindowRefusal $ExitCode) { return 'Another wintelefluxana settings or setup window is open, and it runs from a folder this install has to replace. Close that window, then press Try again. Nothing was changed.' }
    if ($ExitCode -eq 2 -and $script:setupPcs -and $script:setupPcs.question) { return "$($script:setupPcs.question.title)$(if ($script:setupPcs.question.title -notmatch '\?$') { '.' }) $($setupChannel.Scrub("$($script:setupPcs.question.text)")) Nothing was changed." }
    if ($script:setupError) { return $script:setupError }
    "The installer stopped with exit code $ExitCode."
}

function Get-SetupResultData([hashtable]$Parameters) {
    # What the last page offers to open. Best effort: the install itself is already decided.
    $data = [ordered]@{ dashboardUrl = $null; outputDir = $(if ($Parameters.OutputDir) { $Parameters.OutputDir } else { $null }) }
    if ($Parameters.GenerateOnly) { return $data }
    try {
        $m = [IO.File]::ReadAllText((Join-Path $env:ProgramData 'wintelefluxana\install-manifest.json')) | ConvertFrom-Json
        if ("$(Get-SetupProperty $m 'mode')" -eq 'local') { $data.dashboardUrl = 'http://localhost:3000/' } else { $data.dashboardUrl = Get-SetupProperty $m.settings 'dashboardLink' }
    } catch { Write-Verbose "No install record to read: $($_.Exception.Message)" }
    $data
}

function Invoke-SetupInstaller([string]$SetupOperation, [hashtable]$SetupParameters, [hashtable]$SetupSecrets) {
    # No module is loaded and strict mode stays off here: install.ps1 must find what it finds when a person runs it. It sees
    # the variables of its callers, hence the names.
    $setupArgs = @{ NonInteractive = $true } + $SetupParameters
    if ($SetupOperation -eq 'plan') { $setupArgs.WhatIf = $true }
    if ($SetupOperation -eq 'pcs') { $setupArgs.ListPcs = $true }
    foreach ($setupName in $SetupSecrets.Keys) { $setupArgs[$(if ($setupName -eq 'GrafanaPassword') { 'GrafanaAdminPassword' } else { $setupName })] = $SetupSecrets[$setupName] }
    $global:LASTEXITCODE = $null
    # Only the host's and the warning streams are taken. Taking the error stream too would make Windows PowerShell
    # treat every line a program writes to standard error as an error, which ends an install that is fine.
    & (Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1') @setupArgs 6>&1 3>&1 | ForEach-Object { Write-SetupRecord $_ }
    if ($null -eq $global:LASTEXITCODE) { 1 } else { [int]$global:LASTEXITCODE }
}

# ------------------------------------------------------------------ run
$setupExit = 1; $setupData = [ordered]@{}; $setupMessage = ''; $script:setupError = ''; $script:setupCatalog = 'null'; $script:setupPcs = $null
[Console]::SetOut($setupChannel); [Console]::SetError($setupErrors)
try {
    $setupRequest = Read-SetupRequest
    [Console]::SetIn([IO.TextReader]::Null)
    switch ($setupRequest.Operation) {
        'state' { $setupData = Get-SetupState $setupRequest.Parameters; $setupExit = 0 }
        'test-influx' {
            $setupData = Test-SetupInflux $setupRequest.Parameters; $setupExit = 0
            $setupMessage = if ($setupData.major) { "Found InfluxDB $($setupData.version)" } else { 'InfluxDB answered, but did not say which version it is.' }
        }
        'test-grafana' {
            if ($setupRequest.Parameters.SavedGrafanaToken -and -not $setupRequest.Parameters.GrafanaCredential -and -not $setupRequest.Secrets.GrafanaToken) {
                $setupRequest.Secrets.GrafanaToken = Get-SetupSavedToken $setupRequest.Parameters.GrafanaUrl
                if (-not $setupRequest.Secrets.GrafanaToken) { Stop-SetupRequest 'No Grafana token is saved for this address: enter one.' }
            }
            if (-not $setupRequest.Parameters.GrafanaCredential -and -not $setupRequest.Secrets.GrafanaToken) { Stop-SetupRequest "'test-grafana' needs a token, or a user name and password." }
            $setupData = Test-SetupGrafana $setupRequest.Parameters $setupRequest.Secrets
            if ($setupData.problems.Count) { $setupExit = 3; $setupMessage = $setupData.problems -join ' ' }
            else { $setupExit = 0; $setupMessage = "Grafana $($setupData.version): '$($setupData.identity)' may create dashboards" }
        }
        default {
            $setupExit = Invoke-SetupInstaller $setupRequest.Operation $setupRequest.Parameters $setupRequest.Secrets
            $setupMessage = Get-SetupResultMessage $setupExit $setupRequest.Operation $setupRequest.Parameters
            if ($setupRequest.Operation -eq 'pcs') { $setupData = Get-SetupPcData; if (-not $setupData) { $setupData = [ordered]@{} } }
            elseif ($setupExit -in 0, 10) { $setupData = Get-SetupResultData $setupRequest.Parameters }
            elseif ($setupExit -eq 2 -and $script:setupPcs) { $setupData = Get-SetupPcData }
            elseif (Test-SetupWindowRefusal $setupExit) { $setupData = [ordered]@{ reason = 'setup-window' } }
        }
    }
} catch {
    $setupExit = if ($_.Exception.Data['Refused']) { 2 } elseif ($setupRequest -and $setupRequest.Operation -eq 'test-influx') { 3 } else { 1 }
    $setupMessage = "$($_.Exception.Message)"
}
$setupChannel.Finish(); $setupErrors.Finish()
$setupJson = $setupData | ConvertTo-Json -Depth 6 -Compress
if ($setupData -is [Collections.IDictionary] -and $setupData.Contains('trayStartup')) { $setupJson = "$($setupJson.Substring(0, $setupJson.Length - 1)),`"catalog`":$($script:setupCatalog)}" }      # the state
$setupChannel.Result(($setupExit -in 0, 10), $setupExit, $setupMessage, $setupJson)
exit $setupExit
