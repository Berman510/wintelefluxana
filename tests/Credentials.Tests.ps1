# Stored and given credentials go only to the server they are for (InfluxDB and Grafana). Every server is a
# listener on 127.0.0.1 (another port is another server), every secret is made up.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    foreach ($m in 'Wtf.Common', 'Wtf.Tui', 'Influx', 'Grafana', 'Diagnostics') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
    $script:Secret = 'S3ntinel-pw'
    $script:Secure = ConvertTo-SecureString $script:Secret -AsPlainText -Force
    $script:Mocks = New-Object Collections.Generic.List[object]

    function Start-MockServer([hashtable]$Answers) {
        # Answers: path -> @{ Status; Body; and headers by name }. Log: every request as it came (head and body).
        $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $listener.Start()
        $log = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
        $ps = [powershell]::Create().AddScript({
                param($listener, $answers, $log)
                while ($true) {
                    try { $c = $listener.AcceptTcpClient() } catch { return }
                    try {
                        $c.ReceiveTimeout = 3000; $s = $c.GetStream(); $buf = New-Object byte[] 65536; $t = ''; $continued = $false
                        while (($n = $s.Read($buf, 0, $buf.Length)) -gt 0) {
                            $t += [Text.Encoding]::ASCII.GetString($buf, 0, $n)
                            $end = $t.IndexOf("`r`n`r`n"); if ($end -lt 0) { continue }
                            $length = if ($t -match '(?im)^Content-Length:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                            if ($t.Length -ge $end + 4 + $length) { break }
                            if ($t -match '(?im)^Expect:\s*100' -and -not $continued) { $continued = $true; $go = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n"); $s.Write($go, 0, $go.Length) }
                        }
                        $null = $log.Add($t)
                        $r = $answers[($t -split ' ')[1] -replace '\?.*$']; if (-not $r) { $r = @{ Status = 404; Body = '{}' } }
                        $head = "HTTP/1.1 $($r.Status) Mock`r`nConnection: close`r`nContent-Type: application/json`r`n"
                        foreach ($k in $r.Keys) { if ($k -notin 'Status', 'Body') { $head += "${k}: $($r[$k])`r`n" } }
                        $b = [Text.Encoding]::ASCII.GetBytes("${head}Content-Length: $("$($r.Body)".Length)`r`n`r`n$($r.Body)"); $s.Write($b, 0, $b.Length)
                    } catch { $null = $_ } finally { $c.Close() }
                }
            }).AddArgument($listener).AddArgument($Answers).AddArgument($log)
        $mock = @{ Listener = $listener; Shell = $ps; Run = $ps.BeginInvoke(); Log = $log; Answers = $Answers; Url = "http://127.0.0.1:$($listener.LocalEndpoint.Port)" }
        $script:Mocks.Add($mock); $mock
    }
    function Get-BasicAuth([string]$User, [string]$Pw = $script:Secret) { 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:$Pw")) }
    function New-InfluxAnswer([string]$Version = '1.8.10') {
        @{ '/ping' = @{ Status = 204; Body = ''; 'X-Influxdb-Version' = $Version; 'X-Influxdb-Build' = 'OSS' }
            '/write' = @{ Status = 204; Body = '' }; '/api/v2/write' = @{ Status = 204; Body = '' }
            '/query' = @{ Status = 200; Body = '{"results":[{"statement_id":0}]}' } }
    }
    function Write-InstalledConfig([string]$Directory, [string]$Url, [string]$Version = '1', [string]$User = 'telegraf', [string]$Organization = 'home', [string]$Pw = $script:Secret) {
        # As New-TelegrafConfig.ps1 writes it, with the secret install.ps1 puts in.
        $file = Join-Path $Directory 'telegraf.conf'
        $null = & (Join-Path $script:Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $script:Repo 'examples\hardware-profile.json') -OutFile $file -InfluxUrl $Url -InfluxVersion $Version -Username $User -Organization $Organization 6>$null
        $text = [IO.File]::ReadAllText($file).Replace('"${INFLUX_PASSWORD}"', (ConvertTo-TomlString $Pw)).Replace('"${INFLUX_TOKEN}"', (ConvertTo-TomlString $Pw))
        [IO.File]::WriteAllText($file, $text)
        $file
    }
}
AfterAll { foreach ($m in $script:Mocks) { $m.Listener.Stop(); $null = $m.Run.AsyncWaitHandle.WaitOne(5000); $m.Shell.Dispose() } }

Describe 'The data download of the diagnostics export (Save-InfluxCsv)' {
    It 'follows no redirect: HTTP <Status>, InfluxDB <Major>.x' -ForEach @(@{ Status = 302; Major = 1 }, @{ Status = 307; Major = 1 }, @{ Status = 308; Major = 3 }) {
        $path = if ($Major -ge 3) { '/api/v3/query_influxql' } else { '/query' }
        $other = Start-MockServer @{ $path = @{ Status = 200; Body = "name,tags,time,value`nsystem,,1,2`n" } }
        $first = Start-MockServer @{ $path = @{ Status = $Status; Body = ''; Location = "$($other.Url)$path" } }
        $file = Join-Path $TestDrive "redirect-$Status.csv"
        $connection = [pscustomobject]@{ Url = $first.Url; Database = 'telegraf'; Major = $Major; Headers = @{ Authorization = 'Token ' + $script:Secret } }
        { Save-InfluxCsv -Connection $connection -Query 'SELECT 1' -Path $file } | Should -Throw "*$($first.Url)*leads to another one: $($other.Url)*not followed*"
        $first.Log.Count | Should -Be 1; $other.Log.Count | Should -Be 0
        Test-Path -LiteralPath $file | Should -BeFalse
    }
}

Describe 'What an installed credential is for' {
    It 'is read from the config the generator writes: InfluxDB <Version>.x' -ForEach @(@{ Version = '1'; Kind = 'password' }, @{ Version = '2'; Kind = 'token' }, @{ Version = '3'; Kind = 'token' }) {
        $s = Get-TelegrafSecret (Write-InstalledConfig $TestDrive 'https://influx.lan:8086/db' -Version $Version)
        $s.Kind | Should -Be $Kind; $s.Value | Should -BeExactly $script:Secret; $s.Major | Should -Be $Version; $s.Urls | Should -Be 'https://influx.lan:8086/db'
        if ($Version -eq '1') { $s.Username | Should -Be 'telegraf' } else { $s.Organization | Should -Be 'home' }
    }
    It 'comes from the same output: not a password of another plugin, nor the address of another output' {
        $f = Join-Path $TestDrive 'mixed.conf'
        Set-Content -LiteralPath $f -Value @('[[inputs.mqtt_consumer]]', '  password = "other"', '[[outputs.influxdb]]', '  urls = ["http://a.lan:8086"]', '  password = "${INFLUX_PASSWORD}"',
            '[[outputs.influxdb]]', '  urls = [', '    "http://[::1]:8086",', '    "http://b.lan:8086"', '  ]', '  username = "u"', '  password = "p"', '[[outputs.file]]', '  files = ["x"]')
        $s = Get-TelegrafSecret $f
        $s.Value | Should -Be 'p'; $s.Username | Should -Be 'u'; $s.Urls | Should -Be @('http://[::1]:8086', 'http://b.lan:8086'); $s.Major | Should -Be 1
    }
    It 'an empty password counts only when asked for' {
        $f = Write-InstalledConfig $TestDrive 'http://a.lan:8086' -Pw ''
        Get-TelegrafSecret $f | Should -BeNullOrEmpty
        (Get-TelegrafSecret $f -AllowEmpty).Username | Should -Be 'telegraf'
    }
}

Describe 'The same server' {
    It '<A> and <B>: <Same>' -ForEach @(
        @{ A = 'https://influx.lan:8086'; B = 'https://influx.lan:8086/'; Same = $true }
        @{ A = 'https://INFLUX.lan'; B = 'HTTPS://influx.lan:443'; Same = $true }
        @{ A = 'http://influx.lan'; B = 'http://influx.lan:80/'; Same = $true }
        @{ A = 'http://influx.lan/db/'; B = 'http://influx.lan/db'; Same = $true }
        @{ A = 'http://influx.lan/db'; B = 'http://influx.lan/DB'; Same = $false }
        @{ A = 'http://influx.lan/db'; B = 'http://influx.lan'; Same = $false }
        @{ A = 'https://influx.lan:8086'; B = 'http://influx.lan:8086'; Same = $false }
        @{ A = 'http://influx.lan:8086'; B = 'https://influx.lan:8086'; Same = $false }
        @{ A = 'http://influx.lan:8086'; B = 'http://influx.lan:8087'; Same = $false }
        @{ A = 'http://influx.lan:8086'; B = 'http://influx.lan.evil.example:8086'; Same = $false }
        @{ A = 'http://127.0.0.1:8086'; B = 'http://localhost:8086'; Same = $false }
        @{ A = ''; B = ''; Same = $false }
        @{ A = 'not an address'; B = 'not an address'; Same = $false }
    ) { Test-SameServer $A $B | Should -Be $Same; Test-SameServer $B $A | Should -Be $Same }
    It 'an address in a message has no password and no query in it' { Get-ServerAddress 'http://user:pw@a.lan/x?token=t#f' | Should -Be 'http://a.lan:80/x' }
    It 'a refused address with a password in it is not repeated' {
        $e = $null; try { Protect-Url "htps://user:$($script:Secret)@a.lan" } catch { $e = "$_" }
        $e | Should -Match 'Not an http'; $e | Should -Not -Match $script:Secret
    }
}

Describe 'Get-InfluxCredentialProblem' {
    It '<Case>' -ForEach @(
        @{ Case = 'nothing changed'; Url = 'http://a.lan:8086'; Major = 1; User = 'telegraf'; Expect = '' }
        @{ Case = 'no user given'; Url = 'http://A.lan:8086/'; Major = 1; User = ''; Expect = '' }
        @{ Case = 'another server'; Url = 'http://b.lan:8086'; Major = 1; User = 'telegraf'; Expect = 'is for http://a.lan:8086, so it was not sent to http://b.lan:8086' }
        @{ Case = 'another user'; Url = 'http://a.lan:8086'; Major = 1; User = 'bob'; Expect = "is for the user 'telegraf', so it was not sent for 'bob'" }
        @{ Case = 'a password for InfluxDB 2'; Url = 'http://a.lan:8086'; Major = 2; User = ''; Expect = 'InfluxDB 2.x takes a token'; Always = $true }
        @{ Case = 'a config without the address'; Stored = @{ Urls = @() }; Url = 'http://a.lan:8086'; Major = 1; User = ''; Expect = 'does not say which server' }
        @{ Case = 'a config without the user'; Stored = @{ Username = $null }; Url = 'http://a.lan:8086'; Major = 1; User = 'bob'; Expect = '' }
        @{ Case = 'the same organization'; Stored = @{ Kind = 'token'; Major = 2 }; Url = 'http://a.lan:8086'; Major = 2; Org = 'home'; Expect = '' }
        @{ Case = 'another organization'; Stored = @{ Kind = 'token'; Major = 2 }; Url = 'http://a.lan:8086'; Major = 2; Org = 'work'; Expect = "is for the organization 'home'" }
        @{ Case = 'InfluxDB 3 at the address of InfluxDB 2'; Stored = @{ Kind = 'token'; Major = 2 }; Url = 'http://a.lan:8086'; Major = 3; Expect = 'is for InfluxDB 2.x' }
        @{ Case = 'a config that does not say 2 or 3'; Stored = @{ Kind = 'token'; Major = 0 }; Url = 'http://a.lan:8086'; Major = 3; Expect = '' }
    ) {
        $s = @{ Kind = 'password'; Value = $script:Secret; Urls = @('http://a.lan:8086'); Major = 1; Username = 'telegraf'; Organization = 'home' }
        if ($Stored) { foreach ($k in $Stored.Keys) { $s[$k] = $Stored[$k] } }
        $for = @{ Stored = [pscustomobject]$s; Url = $Url; Major = $Major; Username = $User; Organization = $Org }
        $why = Get-InfluxCredentialProblem @for
        if ($Expect) { $why | Should -Match ([regex]::Escape($Expect)) } else { $why | Should -BeNullOrEmpty }
        "$why" | Should -Not -Match $script:Secret
        [bool](Get-InfluxCredentialProblem @for -AnyServer) | Should -Be ([bool]$Always)
    }
}

Describe 'install.ps1 and the installed InfluxDB credential' {
    BeforeAll {
        # The installer's own statements, from the credentials to the test write, with its own output functions.
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'src\install.ps1'), [ref]$null, [ref]$null)
        $functions = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Read-Answer', 'Step', 'Ok', 'Info', 'Fail' }, $true)
        $body = $ast.Find({ param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $n.Extent.Text -match 'existingConf = ' }, $true).Body.Statements
        $first = $body | Where-Object { $_.Extent.Text.StartsWith('if') -and $_.Extent.Text -match 'existingConf = ' }
        $second = $body | Where-Object { $_.Extent.Text.StartsWith('if') -and $_.Extent.Text -match "Step 'Test write to InfluxDB'" }
        @($first).Count | Should -Be 1; @($second).Count | Should -Be 1
        $script:Block = [scriptblock]::Create(@"
param([string]`$InfluxUrl, [int]`$major, [string]`$DataDir, [string]`$Username = 'telegraf', [securestring]`$Password, [securestring]`$Token, [string]`$Organization, [switch]`$ReuseInfluxCredential, [string]`$legacyConf)
`$NonInteractive = `$true; `$isAdmin = `$true; `$GenerateOnly = `$Plan = `$Local = `$Validate = `$false; `$Database = 'pcmetrics'; `$ReadToken = `$ReadUsername = `$null; `$ver = `$null
`$plainPw = ''; `$plainToken = ''; `$canRead = `$false; `$secretsToScrub = New-Object Collections.Generic.List[string]
$(($functions | ForEach-Object { $_.Extent.Text }) -join "`n")
$($first.Extent.Text)
$($second.Extent.Text)
[pscustomobject]@{ Username = `$Username; Organization = `$Organization; Auth = "`$(`$influxHeaders.Authorization)" }
"@)
        function Invoke-CredentialStep([hashtable]$With) {
            $r = [pscustomobject]@{ Result = $null; Code = 0; Message = ''; Text = '' }
            $out = @(try { & $script:Block @With 6>&1 3>&1 } catch { $r.Code = $_.Exception.Data['ExitCode']; $r.Message = "$($_.Exception.Message)" })
            $r.Result = $out | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['Auth'] }
            $r.Text = (@($out | Where-Object { $_ -isnot [pscustomobject] -or -not $_.PSObject.Properties['Auth'] } | ForEach-Object { "$_" }) + $r.Message) -join "`n"
            $r.Text | Should -Not -Match $script:Secret
            $r
        }
    }
    BeforeEach {
        Mock Test-TuiAvailable { $false }
        $script:Old = Start-MockServer (New-InfluxAnswer); $script:New = Start-MockServer (New-InfluxAnswer)
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $script:Data
    }
    It 'an upgrade with nothing changed uses it and asks nothing: InfluxDB <Version>.x' -ForEach @(@{ Version = 1 }, @{ Version = 2 }, @{ Version = 3 }) {
        $null = Write-InstalledConfig $script:Data $script:Old.Url -Version $Version -User 'bob'
        $r = Invoke-CredentialStep @{ InfluxUrl = "$($script:Old.Url)/"; major = $Version; DataDir = $script:Data }
        $r.Code | Should -Be 0 -Because $r.Text
        # Also when the record has no user or organization (an old one): the config has them.
        $expected = if ($Version -eq 1) { Get-BasicAuth 'bob' } else { "Token $($script:Secret)" }
        $r.Result.Auth | Should -Be $expected
        if ($Version -eq 2) { $r.Result.Organization | Should -Be 'home' }
        @($script:Old.Log | Where-Object { $_ -match '^POST ' -and $_.Contains($expected) }).Count | Should -Be 1
    }
    It 'an upgrade of an install without a password asks nothing' {
        $null = Write-InstalledConfig $script:Data $script:Old.Url -User '' -Pw ''
        $r = Invoke-CredentialStep @{ InfluxUrl = $script:Old.Url; major = 1; DataDir = $script:Data }
        $r.Code | Should -Be 0 -Because $r.Text; $r.Result.Auth | Should -Be ''
    }
    It 'another server never gets it: a run without a console stops with exit code 2 before sending anything (InfluxDB <Version>.x)' -ForEach @(@{ Version = 1; Flag = '-Password' }, @{ Version = 2; Flag = '-Token' }, @{ Version = 3; Flag = '-Token' }) {
        $null = Write-InstalledConfig $script:Data $script:Old.Url -Version $Version
        $r = Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = $Version; DataDir = $script:Data; Organization = 'home' }
        $r.Code | Should -Be 2
        $r.Message | Should -Match "is for $([regex]::Escape($script:Old.Url)), so it was not sent to $([regex]::Escape($script:New.Url))"
        $r.Message | Should -Match "pass $Flag, or -ReuseInfluxCredential"
        $script:New.Log.Count | Should -Be 0
    }
    It 'from the InfluxDB on this PC to a server, and with a legacy config for another server: the same' {
        $null = Write-InstalledConfig $script:Data 'http://127.0.0.1:8086'
        (Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = 1; DataDir = $script:Data }).Message | Should -Match 'is for http://127\.0\.0\.1:8086'
        $legacy = Write-InstalledConfig $script:Data $script:Old.Url
        $none = Join-Path $TestDrive 'none'
        (Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = 1; DataDir = $none; legacyConf = $legacy }).Code | Should -Be 2
        (Invoke-CredentialStep @{ InfluxUrl = $script:Old.Url; major = 1; DataDir = $none; legacyConf = $legacy }).Result.Auth | Should -Be (Get-BasicAuth 'telegraf')
        $script:New.Log.Count | Should -Be 0
    }
    It 'https to http on the same host is another server, and another user needs a password of its own' {
        $null = Write-InstalledConfig $script:Data ($script:Old.Url -replace '^http:', 'https:')
        (Invoke-CredentialStep @{ InfluxUrl = $script:Old.Url; major = 1; DataDir = $script:Data }).Code | Should -Be 2
        $null = Write-InstalledConfig $script:Data $script:Old.Url
        (Invoke-CredentialStep @{ InfluxUrl = $script:Old.Url; major = 1; DataDir = $script:Data; Username = 'bob' }).Message | Should -Match "is for the user 'telegraf'"
        $script:Old.Log.Count | Should -Be 0
    }
    It 'a new password goes to the new server, and -ReuseInfluxCredential sends the installed one, saying so' {
        $null = Write-InstalledConfig $script:Data $script:Old.Url
        $r = Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = 1; DataDir = $script:Data; Password = (ConvertTo-SecureString 'new-one' -AsPlainText -Force) }
        $r.Result.Auth | Should -Be (Get-BasicAuth 'telegraf' 'new-one')
        "$($script:New.Log)" | Should -Not -Match ([regex]::Escape((Get-BasicAuth 'telegraf')))
        $r = Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = 1; DataDir = $script:Data; ReuseInfluxCredential = $true }
        $r.Result.Auth | Should -Be (Get-BasicAuth 'telegraf'); $r.Text | Should -Match '-ReuseInfluxCredential: .* gets the InfluxDB password'
        # A password is no token, whatever was allowed.
        $r = Invoke-CredentialStep @{ InfluxUrl = $script:New.Url; major = 2; DataDir = $script:Data; Organization = 'o'; ReuseInfluxCredential = $true }
        $r.Code | Should -Be 2; $r.Message | Should -Match 'takes a token'; $r.Message | Should -Not -Match 'or -ReuseInfluxCredential'
    }
}

Describe 'Connect-WtfInflux and the installed credential' {
    BeforeEach {
        Mock -ModuleName Influx Test-TuiAvailable { $false }
        $script:Old = Start-MockServer (New-InfluxAnswer); $script:New = Start-MockServer (New-InfluxAnswer)
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $script:Data
        function New-Record([hashtable]$Settings, [string]$Mode = 'remote') {
            @{ schemaVersion = 1; product = 'wintelefluxana'; version = '2.0.0'; mode = $Mode; paths = @{ dataDir = $script:Data }; settings = $Settings } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:Data 'install-manifest.json') -Encoding UTF8
        }
    }
    It 'uses it for the recorded server, also when the record has only the address' {
        $null = Write-InstalledConfig $script:Data $script:Old.Url
        New-Record @{ influxUrl = $script:Old.Url }
        $c = Connect-WtfInflux -DataRoot $script:Data
        $c.Major | Should -Be 1; $c.Headers.Authorization | Should -Be (Get-BasicAuth 'telegraf')
        (Connect-WtfInflux -DataRoot $script:Data -InfluxUrl "$($script:Old.Url)/").Headers.Authorization | Should -Be (Get-BasicAuth 'telegraf')
    }
    It 'a local install: for its own address only' {
        $null = Write-InstalledConfig $script:Data 'http://127.0.0.1:8086'
        New-Record @{ influxVersion = '1'; username = 'telegraf'; influxUrl = $null } -Mode local
        (Connect-WtfInflux -DataRoot $script:Data).Headers.Authorization | Should -Be (Get-BasicAuth 'telegraf')
        { Connect-WtfInflux -DataRoot $script:Data -InfluxUrl $script:New.Url } | Should -Throw 'The installed InfluxDB password is for http://127.0.0.1:8086, so it was not sent to *Pass -Username and -Password*'
        { Connect-WtfInflux -DataRoot $script:Data -InfluxUrl 'http://localhost:8086' -InfluxVersion 1 } | Should -Throw '*so it was not sent to http://localhost:8086*'
    }
    It 'another server never gets a token; its version is asked for, not taken from the record' {
        $null = Write-InstalledConfig $script:Data $script:Old.Url -Version 2
        New-Record @{ influxUrl = $script:Old.Url; influxVersion = '2'; organization = 'home' }
        (Connect-WtfInflux -DataRoot $script:Data).Headers.Authorization | Should -Be "Token $($script:Secret)"
        { Connect-WtfInflux -DataRoot $script:Data -InfluxUrl $script:New.Url -InfluxVersion 2 } | Should -Throw '*so it was not sent to*Pass -Token*'
        $c = Connect-WtfInflux -DataRoot $script:Data -InfluxUrl $script:New.Url -Username 'u' -Password $script:Secure
        $c.Major | Should -Be 1; $c.Headers.Authorization | Should -Be (Get-BasicAuth 'u')
        "$($script:New.Log)" | Should -Not -Match 'Authorization'
    }
    It 'another user needs a password; a server without signing in works with an empty one' {
        $null = Write-InstalledConfig $script:Data $script:Old.Url
        New-Record @{ influxUrl = $script:Old.Url; influxVersion = '1'; username = 'telegraf' }
        { Connect-WtfInflux -DataRoot $script:Data -Username 'bob' } | Should -Throw "*is for the user 'telegraf'*"
        (Connect-WtfInflux -DataRoot $script:Data -InfluxUrl $script:New.Url -Password (New-Object Security.SecureString)).Major | Should -Be 1
        $null = Write-InstalledConfig $script:Data $script:Old.Url -Pw ''
        (Connect-WtfInflux -DataRoot $script:Data).Major | Should -Be 1 -Because 'the install has no password, so there is nothing to ask for'
    }
}

Describe 'The integration test on a PC with WTFA installed' {
    BeforeAll {
        # A made-up install in a ProgramData folder of its own. Its server is the one the steps ask, so its sign-in would fit.
        $script:Server = Start-MockServer (New-InfluxAnswer)
        $script:Installed = Join-Path $TestDrive 'installed'; $data = Join-Path $script:Installed 'wintelefluxana'
        $null = New-Item -ItemType Directory -Path $data
        $null = Write-InstalledConfig $data $script:Server.Url
        @{ schemaVersion = 1; product = 'wintelefluxana'; version = '2.0.0'; mode = 'remote'; paths = @{ dataDir = $data }; settings = @{ influxUrl = $script:Server.Url; username = 'telegraf' } } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $data 'install-manifest.json') -Encoding UTF8
        $script:RealProgramData = $env:ProgramData
        $script:Text = [IO.File]::ReadAllText((Join-Path $script:Repo 'tests\Invoke-Integration.ps1'))
    }
    BeforeEach { $env:ProgramData = $script:Installed; $script:Server.Log.Clear() }
    AfterEach { $env:ProgramData = $script:RealProgramData }
    It 'a script sends the sign-in it finds in ProgramData, and has none with the stand-in' {
        $note = { & (Join-Path $script:Repo 'src\scripts\Add-Annotation.ps1') 'note' -HostName 'IT-TEST-PC' -InfluxUrl $script:Server.Url -InfluxVersion 1 -Database 'telegraf' 6>$null | Out-Null }
        & $note
        ($script:Server.Log -join "`n") | Should -Match ([regex]::Escape((Get-BasicAuth 'telegraf'))) -Because 'otherwise this test shows nothing'
        $script:Server.Log.Clear()
        Invoke-WithStandInProgramData $note -Parent $TestDrive
        $script:Server.Log.Count | Should -BeGreaterThan 0
        ($script:Server.Log -join "`n") | Should -Not -Match '(?im)^Authorization:'
    }
    It 'puts ProgramData back and removes the stand-in, also after an error' {
        $script:Seen = $null
        { Invoke-WithStandInProgramData { param($Folder) $script:Seen = $Folder; $env:ProgramData | Should -BeExactly $Folder; @(Get-ChildItem $Folder -Force) | Should -HaveCount 0; throw 'a step failed' } -Parent $TestDrive } | Should -Throw 'a step failed'
        $script:Seen | Should -Not -BeNullOrEmpty
        $env:ProgramData | Should -BeExactly $script:Installed
        $env:WINTELEFLUXANA_BENCHMARK_ROOT | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:Seen | Should -BeFalse
    }
    It 'calls itself with the stand-in before anything else, hands on what it was given, and returns its exit code' {
        # The script up to its first step, and a probe instead of the steps. Run elevated, the real one makes the stand-in next to
        # the data folder; here it is made in the test's folder.
        $at = $script:Text.IndexOf('$script:Results = New-Object'); $at | Should -BeGreaterThan 0
        $probe = '[ordered]@{ ProgramData = $env:ProgramData; Versions = "$Versions"; Grafana = $Grafana; Keep = [bool]$Keep; Installed = Test-Path -LiteralPath (Get-WtfManifestPath) } | ConvertTo-Json | Set-Content -LiteralPath $ResultPath; exit 7'
        $call = '& $self @given -StandIn $Folder }'; $script:Text.Contains($call) | Should -BeTrue
        $text = $script:Text.Substring(0, $at).Replace($call, "$call -Parent '$TestDrive'").Replace('$PSScriptRoot', "'$(Join-Path $script:Repo 'tests')'") + $probe
        $file = Join-Path $TestDrive 'Invoke-Probe.ps1'; [IO.File]::WriteAllText($file, $text)
        $out = Join-Path $TestDrive 'probe.json'
        $said = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command "& '$file' -Versions 1, 2 -Grafana:`$false -Keep -WorkDir '$(Join-Path $TestDrive 'work')' -ResultPath '$out'; exit `$LASTEXITCODE"
        $LASTEXITCODE | Should -Be 7 -Because "$said"
        $p = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        $p.ProgramData | Should -BeLike (Join-Path $TestDrive 'wtf-it-*')
        $p.Installed | Should -BeFalse
        $p.Versions | Should -Be '1 2'; $p.Grafana | Should -BeFalse; $p.Keep | Should -BeTrue
        Test-Path -LiteralPath $p.ProgramData | Should -BeFalse
    }
}

Describe 'InfluxDB requests and redirects' {
    It 'no request follows a <Status> to another server, and the message names both' -ForEach @(@{ Status = 301 }, @{ Status = 302 }, @{ Status = 307 }, @{ Status = 308 }) {
        $other = Start-MockServer (New-InfluxAnswer)
        $answers = @{}; foreach ($p in '/ping', '/query', '/write', '/api/v3/x') { $answers[$p] = @{ Status = $Status; Body = ''; Location = "http://u:$($script:Secret)@$($other.Url.Substring(7))${p}?token=$($script:Secret)" } }
        $one = Start-MockServer $answers
        $h = @{ Authorization = (Get-BasicAuth 'admin') }
        $calls = @{
            version = { Get-InfluxVersion -Url $one.Url -Headers $h }
            query   = { Invoke-InfluxQL -Url $one.Url -Query 'SHOW DATABASES' -Headers $h }
            post    = { Invoke-InfluxQL -Url $one.Url -Query "CREATE USER x WITH PASSWORD '$($script:Secret)'" -Headers $h -Post }
            write   = { Invoke-InfluxWrite -Url $one.Url -Major 1 -Database 'd' -Lines 'm f=1' -Headers $h }
        }
        foreach ($k in $calls.Keys) {
            $e = $null; try { $null = & $calls[$k] } catch { $e = "$($_.Exception.Message)" }
            $e | Should -Match "$([regex]::Escape($one.Url))/\w+ leads to another one: $([regex]::Escape($other.Url))/" -Because $k
            $e | Should -Not -Match $script:Secret
        }
        { Invoke-InfluxRequest -Rest @{ Uri = "$($one.Url)/api/v3/x"; Headers = $h } } | Should -Throw "*leads to another one: $($other.Url)/*"
        $other.Log.Count | Should -Be 0
        $one.Log.Count | Should -Be 5
    }
    It 'other answers are as before: what the server says about an error, and a parsed answer' {
        $s = Start-MockServer @{ '/query' = @{ Status = 401; Body = '{"error":"authorization failed"}' }; '/ping' = @{ Status = 401; Body = 'the request was not authenticated'; 'cluster-uuid' = 'x' }; '/api/v3/list' = @{ Status = 200; Body = '[{"iox::database":"a"},{"iox::database":"b"}]' } }
        $e = $null; try { Invoke-InfluxQL -Url $s.Url -Query 'x' } catch { $e = Get-HttpErrorText $_ }
        $e.Code | Should -Be 401; $e.Message | Should -Be 'authorization failed'
        (Get-InfluxVersion -Url $s.Url).Major | Should -Be 3
        $dbs = Invoke-InfluxRequest -Rest @{ Uri = "$($s.Url)/api/v3/list" }
        @($dbs | ForEach-Object { $_.'iox::database' }) | Should -Be @('a', 'b')
    }
    It 'the diagnostics export sends no credential on to another server' {
        $other = Start-MockServer @{ '/query' = @{ Status = 200; Body = "name,tags,time,f`n" } }
        $one = Start-MockServer @{ '/query' = @{ Status = 307; Body = ''; Location = "$($other.Url)/query" } }
        try { $null = Save-InfluxCsv -Connection @{ Url = $one.Url; Major = 1; Database = 'd'; Headers = @{ Authorization = (Get-BasicAuth 'telegraf') } } -Query 'x' -Path (Join-Path $TestDrive 'redirected.csv') } catch { Write-Verbose "$_" }
        "$($one.Log)" | Should -Match 'Authorization'; "$($other.Log)" | Should -Not -Match 'Authorization'
    }
}

Describe 'Grafana credentials and redirects' {
    BeforeAll {
        $script:Healthy = @{ Status = 200; Body = '{"database":"ok","version":"13.4.1"}' }
        $script:User = @{ Status = 200; Body = '{"login":"sa-wtf"}' }
        function New-Connection([string]$Kind, [string]$Url) {
            if ($Kind -eq 'token') { New-GrafanaConnection -Url $Url -Token $script:Secure } else { New-GrafanaConnection -Url $Url -Credential ([pscredential]::new('admin', $script:Secure)) }
        }
        function New-Web([hashtable]$Redirects, [string]$Root) {
            # As Resolve-GrafanaRoot's -Get returns it: https needs no real certificate this way.
            { param($u) if ($Redirects.ContainsKey($u)) { @{ Status = 302; Location = $Redirects[$u]; Body = '' } } elseif ($u -eq "$Root/api/health") { @{ Status = 200; Location = $null; Body = '{"database":"ok"}' } } else { @{ Status = 404; Location = $null; Body = '' } } }.GetNewClosure()
        }
    }
    It 'a <Kind> stays on the server it was given for: a redirect to another port stops, naming both' -ForEach @(@{ Kind = 'token' }, @{ Kind = 'password' }) {
        $other = Start-MockServer @{ '/g/api/health' = $script:Healthy; '/g/api/user' = $script:User }
        $one = Start-MockServer @{ '/api/health' = @{ Status = 302; Body = ''; Location = "http://u:$($script:Secret)@$($other.Url.Substring(7))/g/login?next=$($script:Secret)" } }
        $e = $null; try { $null = New-Connection $Kind $one.Url } catch { $e = "$($_.Exception.Message)" }
        $e | Should -Match "Grafana's address $([regex]::Escape($one.Url)) leads to another one: $([regex]::Escape("$($other.Url)/g"))\. No token or password was sent"
        $e | Should -Not -Match $script:Secret
        $other.Log.Count | Should -Be 0; "$($one.Log)" | Should -Not -Match 'Authorization'
        # Given outright, it is used.
        $c = New-Connection $Kind "$($other.Url)/g"
        (Invoke-GrafanaApi $c 'api/user').Status | Should -Be 200
        $other.Log[-1] | Should -Match ([regex]::Escape($(if ($Kind -eq 'token') { "Bearer $($script:Secret)" } else { Get-BasicAuth 'admin' })))
    }
    It 'a <Kind> goes along a redirect on the same server (<How>), as with the Home Assistant add-on' -ForEach @(
        @{ Kind = 'token'; How = 'relative' }, @{ Kind = 'token'; How = 'absolute' }, @{ Kind = 'password'; How = 'relative' }, @{ Kind = 'password'; How = 'absolute' }) {
        $answers = @{ '/api/hassio_ingress/abc/api/health' = $script:Healthy; '/api/hassio_ingress/abc/api/user' = $script:User }
        $one = Start-MockServer $answers
        $answers['/api/health'] = @{ Status = 302; Body = ''; Location = "$(if ($How -eq 'absolute') { $one.Url })/api/hassio_ingress/abc/" }
        $c = New-Connection $Kind $one.Url
        $c.Root | Should -Be "$($one.Url)/api/hassio_ingress/abc"
        (Invoke-GrafanaApi $c 'api/user').Status | Should -Be 200
        $one.Log[-1] | Should -Match 'Authorization: (Bearer|Basic) '
    }
    It 'a loop ends, and nothing is signed in' {
        $answers = @{ '/x/api/health' = @{ Status = 302; Body = ''; Location = '/' } }
        $one = Start-MockServer $answers; $answers['/api/health'] = @{ Status = 302; Body = ''; Location = '/x/' }
        { New-Connection 'token' $one.Url } | Should -Throw '*No Grafana answered*'
        $one.Log.Count | Should -Be 6; "$($one.Log)" | Should -Not -Match 'Authorization'
    }
    It 'an API call that is redirected later does not follow it' {
        $other = Start-MockServer @{ '/api/user' = $script:User }
        $one = Start-MockServer @{ '/api/health' = $script:Healthy; '/api/user' = @{ Status = 307; Body = ''; Location = "$($other.Url)/api/user" } }
        (Invoke-GrafanaApi (New-Connection 'token' $one.Url) 'api/user').Status | Should -Be 307
        $other.Log.Count | Should -Be 0
    }
    It 'from http to https on the same host is followed: <From> to <To>' -ForEach @(@{ From = 'http://g.lan'; To = 'https://g.lan/' }, @{ From = 'http://g.lan:3000'; To = 'https://G.lan:3000/grafana/' }) {
        $root = $To.ToLowerInvariant().TrimEnd('/')
        Resolve-GrafanaRoot -Url $From -Get (New-Web @{ "$From/api/health" = $To } $root) | Should -Be $root
    }
    It 'refused: <From> to <To>' -ForEach @(
        @{ From = 'https://g.lan'; To = 'http://g.lan/' }                # unencrypted
        @{ From = 'https://g.lan:3000'; To = 'http://g.lan:3000/' }
        @{ From = 'http://g.lan:3000'; To = 'https://g.lan/' }           # another port: another program
        @{ From = 'http://g.lan'; To = 'https://g.lan:8443/' }
        @{ From = 'http://g.lan'; To = 'https://other.lan/' }
        @{ From = 'https://g.lan'; To = 'https://g.lan.other.example/' }
        @{ From = 'https://g.lan'; To = '//other.lan/' }
    ) {
        $e = $null; try { $null = Resolve-GrafanaRoot -Url $From -Get (New-Web @{ "$From/api/health" = $To } $To.TrimEnd('/')) } catch { $e = "$($_.Exception.Message)" }
        $e | Should -Match "Grafana's address $([regex]::Escape($From)) leads to another one: "
    }
    It 'back to http after https is refused too' {
        $web = New-Web @{ 'http://g.lan/api/health' = 'https://g.lan/a/'; 'https://g.lan/a/api/health' = 'http://g.lan/b/' } 'http://g.lan/b'
        { Resolve-GrafanaRoot -Url 'http://g.lan' -Get $web } | Should -Throw '*leads to another one: http://g.lan/b.*'
    }
}
