# Which PC an install is (docs/data-model.md#which-pc-is-this), as setup asks it, writes it down and hands it to the collector. The
# decision itself: PcIdentity.Tests.ps1. Made-up PCs, a stand-in database on this PC, and install.ps1 only with -WhatIf and -GenerateOnly.
BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $telegraf = Get-TestTelegraf
}
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    foreach ($m in 'Wtf.Common', 'Wtf.Tui', 'Influx', 'PcIdentity') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
    . (Join-Path $script:Repo 'src\scripts\Install-Wizard.ps1')
    $script:Id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'; $script:Other = '7f3a9c1e-0b7d-4a55-8f21-6d0c5e9b1a34'
    $script:Key = 'ab' * 32; $script:Mark = 'cd' * 32
    $script:Board = @{ SystemUuid = '4C4C4544-0051-3610-8052-B4C04F4D3132'; BoardVendor = ''; BoardProduct = ''; BoardSerial = '' }
    $script:Part = [pscustomobject]@{ Cpu = 'AMD Ryzen 7 9800X3D'; Gpu = 'NVIDIA GeForce RTX 5090' }
    function New-Here($Settings) { Get-PcHere -Settings $Settings -SystemName 'TEST-PC' -HardwareId $script:Board -Part $script:Part }
    # The same, in a database whose key gives this PC a mark that no registration below has: those are other PCs.
    function New-MarkedHere($Settings) { $h = New-Here $Settings; $h.hardware = [string[]]@('ef' * 32); $h }
    function New-Database([object[]]$Names = @(), [object[]]$Registrations = @()) { [pscustomobject]@{ readable = $true; registrations = $Registrations; names = $Names; keys = (Select-PcKey); problem = '' } }
    function New-Name([string]$HostName, [double]$SecondsAgo) { [pscustomobject]@{ host = $HostName; lastSeen = [DateTime]::UtcNow.AddSeconds(-$SecondsAgo); cpu = $null; gpu = $null } }
    function New-Registration([string]$HostName, [string]$PcId, [string]$Hardware, [double]$SecondsAgo = 7200) {
        [pscustomobject]@{ host = $HostName; time = [DateTime]::UtcNow.AddSeconds(-$SecondsAgo); id = $PcId; platform = 'windows'; os_name = $HostName; hardware = $Hardware; model = 'AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090'; version = '2.2.0' }
    }
}

Describe 'What this PC is, from its install' {
    It 'has no name without an install, Windows'' with one from before, and the chosen one when there is one' {
        (New-Here $null).name | Should -BeNullOrEmpty
        $before = New-Here ([pscustomobject]@{ database = 'pcmetrics' })
        $before.name | Should -BeExactly 'TEST-PC'; $before.id | Should -BeNullOrEmpty; $before.chosen | Should -BeFalse
        $named = New-Here ([pscustomobject]@{ pcId = $Id; pcName = 'GAMING-PC' })
        $named.name | Should -BeExactly 'GAMING-PC'; $named.id | Should -BeExactly $Id; $named.systemName | Should -BeExactly 'TEST-PC'; $named.chosen | Should -BeTrue
        $named.text | Should -BeExactly (Get-PcHardwareText @Board)
    }
    It 'takes no name from the records that setup would refuse' { (New-Here ([pscustomobject]@{ pcId = $Id; pcName = 'a" b' })).name | Should -BeExactly 'TEST-PC' }
    It 'records a name as chosen only when it is not simply Windows'' own' {
        $here = New-Here $null
        Test-PcNameChosen -Name 'TEST-PC' -Here $here | Should -BeFalse
        Test-PcNameChosen -Name 'TEST-PC' -Here $here -PcName 'TEST-PC' | Should -BeTrue
        Test-PcNameChosen -Name 'GAMING-PC' -Here $here | Should -BeTrue
    }
}

Describe 'The decision carried through (Get-PcAnswer)' {
    BeforeEach { $script:Said = New-Object Collections.Generic.List[string]; $script:Asked = 0; $script:Say = { param($m) $script:Said.Add($m) } }
    It 'a new PC in an empty database is registered under Windows'' name, and nothing is asked' {
        $a = Get-PcAnswer -Here (New-Here $null) -Database (New-Database) -Attended -Ask { throw 'asked' } -Say $Say
        $a.Decision.action | Should -Be 'register'; $a.Decision.name | Should -BeExactly 'TEST-PC'; $a.Stop | Should -BeNullOrEmpty; $a.Cancelled | Should -BeFalse
    }
    It 'asks, and continues the PC that is picked, with its ID' {
        $db = New-Database -Names (New-Name 'TEST-PC' 7200) -Registrations (New-Registration 'TEST-PC' $Other $Mark)
        $a = Get-PcAnswer -Here (New-MarkedHere $null) -Database $db -Attended -Say $Say -Ask { param($q, $d) $script:Asked++; $q.Title | Should -Be 'The name is taken'; $d.selected | Should -BeNullOrEmpty; @{ ContinuePc = 'TEST-PC' } }
        $a.Decision.action | Should -Be 'continue'; $a.Decision.id | Should -BeExactly $Other; $Asked | Should -Be 1
    }
    It 'registered without a hardware mark, as a login that can only write does: no word of another PC, and its history preselected' {
        $db = New-Database -Names (New-Name 'TEST-PC' 7200) -Registrations (New-Registration 'TEST-PC' $Other '')
        $a = Get-PcAnswer -Here (New-MarkedHere $null) -Database $db -Attended -Say $Say -Ask { param($q, $d) $script:Shown = $q; @{ ContinuePc = $d.selected } }
        $Shown.Title | Should -Be 'There is data under this name'; $Shown.Text | Should -Match 'If it is this PC, continue its history'
        $a.Decision.action | Should -Be 'continue'; $a.Decision.name | Should -BeExactly 'TEST-PC'; $a.Decision.id | Should -BeExactly $Other
    }
    It 'a look-up that failed: asks for a name, or stops without somebody to ask, and says why; an install that is there goes on' {
        $db = New-Database; $db.readable = $false; $db.problem = 'timeout reached'; $db | Add-Member failed $true
        $a = Get-PcAnswer -Here (New-Here $null) -Database $db -Attended -Say $Say -Ask { param($q, $d) $script:Shown = $q; $d.options | Should -BeNullOrEmpty; @{ PcName = $d.name } }
        $Shown.Text | Should -Match 'timeout reached'; $a.Decision.action | Should -Be 'register'; $a.Decision.name | Should -BeExactly 'TEST-PC'
        $a = Get-PcAnswer -Here (New-Here $null) -Database $db -Say $Say
        $a.Stop | Should -Match 'could not be looked up \(timeout reached\)'; $a.Stop | Should -Match '-PcName TEST-PC'
        $a = Get-PcAnswer -Here (New-Here ([pscustomobject]@{ pcId = $Id; pcName = $null })) -Database $db -Say $Say
        $a.Stop | Should -BeNullOrEmpty; $a.Decision.action | Should -Be 'keep'
    }
    It 'asks again when the name typed is another PC''s, and says so' {
        $db = New-Database -Names (New-Name 'TEST-PC' 7200), (New-Name 'GAMING-PC' 7200) -Registrations (New-Registration 'TEST-PC' $Other $Mark), (New-Registration 'GAMING-PC' $Id $Mark)
        $a = Get-PcAnswer -Here (New-MarkedHere $null) -Database $db -Attended -Say $Say -Ask { $script:Asked++; @{ PcName = $(if ($script:Asked -eq 1) { 'GAMING-PC' } else { 'TEST-NEW-PC' }) } }
        $a.Decision.action | Should -Be 'register'; $a.Decision.name | Should -BeExactly 'TEST-NEW-PC'; $a.PcName | Should -BeExactly 'TEST-NEW-PC'
        $Asked | Should -Be 2; "$Said" | Should -Match 'Another PC stores its data as GAMING-PC'
    }
    It 'a cancelled question changes nothing' {
        $db = New-Database -Names (New-Name 'TEST-PC' 7200)
        (Get-PcAnswer -Here (New-Here $null) -Database $db -Attended -Say $Say -Ask { $null }).Cancelled | Should -BeTrue
    }
    It 'without somebody to ask it stops, and names the options' {
        $a = Get-PcAnswer -Here (New-Here $null) -Database (New-Database -Names (New-Name 'TEST-PC' 7200)) -Say $Say
        $a.Stop | Should -Match '-ContinuePc TEST-PC'; $a.Stop | Should -Match '-PcName TEST-PC-[0-9a-f]{4}'
    }
    It 'waits once for this PC''s own last values after an uninstall, and stops when they keep coming' {
        $point = @{ key = $Key; created = '1' }
        $here = New-Here $null; $here.hardware = [string[]]@(Get-PcHardwareMark -Key $Key -Text $here.text)
        $db = { param($ago) $d = New-Database -Names (New-Name 'TEST-PC' $ago) -Registrations (New-Registration 'TEST-PC' $script:Other $here.hardware[0]); $d.keys = Select-PcKey -Point $point; $d }
        $same = & $db 20
        $a = Get-PcAnswer -Here $here -Database $same -Say $Say -WaitSeconds 0 -Again { $same }
        $a.Decision.action | Should -Be 'continue'; $a.Decision.id | Should -BeExactly $Other; "$Said" | Should -Match 'waiting 0 seconds'
        $a = Get-PcAnswer -Here $here -Database (& $db 20) -Say $Say -WaitSeconds 0 -Again { & $db 5 }
        $a.Stop | Should -Match 'another install may still send them'
        $a = Get-PcAnswer -Here $here -Database (& $db 20) -Say { throw 'waited' } -Preview -Again { throw 'read again' }
        $a.Stop | Should -Match 'another install may still send them'
    }
    It 'picks another PC when that is what the person came for, and not this one' {
        $db = New-Database -Names (New-Name 'TEST-PC' 5), (New-Name 'GAMING-PC' 7200) -Registrations (New-Registration 'TEST-PC' $Id $Mark), (New-Registration 'GAMING-PC' $Other $Mark)
        $here = New-Here ([pscustomobject]@{ pcId = $Id; pcName = $null })
        $a = Get-PcAnswer -Here $here -Database $db -Attended -Choose -Say $Say -Ask { param($q, $d) $script:Offered = @($d.options); $script:Shown = $q; @{ ContinuePc = 'GAMING-PC' } }
        $Offered | Should -Be @('GAMING-PC'); $Shown.Title | Should -Be 'Continue which PC?'; $Shown.Text | Should -Match 'nothing is moved'
        $a.Decision.action | Should -Be 'continue'; $a.Decision.name | Should -BeExactly 'GAMING-PC'; $a.Decision.id | Should -BeExactly $Other
        (Get-PcAnswer -Here $here -Database (New-Database -Names (New-Name 'TEST-PC' 5)) -Attended -Choose -Say $Say).Stop | Should -Match 'no other PC'
    }
}

Describe 'What the windows and -ListPcs get (Get-PcOverview)' {
    BeforeAll { $script:Db = New-Database -Names (New-Name 'TEST-PC' 7200), (New-Name 'GAMING-PC' 10) -Registrations (New-Registration 'TEST-PC' $Other $Mark), (New-Registration 'GAMING-PC' $Id $Mark) }
    It 'a question, with what each answer is called' {
        $here = New-Here $null; $here.hardware = [string[]]@('ef' * 32)
        $o = Get-PcOverview -Here $here -Database $Db
        $o.checked | Should -BeTrue; $o.present | Should -BeExactly 'TEST-PC'; $o.action | Should -Be 'ask'; $o.question.title | Should -Be 'The name is taken'; $o.question.selected | Should -BeNullOrEmpty
        $o.question.proposed | Should -Match '^TEST-PC-[0-9a-f]{4}$'; @($o.question.options | ForEach-Object name) | Should -Be @('TEST-PC'); $o.question.options[0].label | Should -Be 'Continue TEST-PC'
        $o.question.options[0].description | Should -Match 'last seen 2 hours ago, AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090, Windows'; $o.question.new.label | Should -Be 'Use a name of its own'
    }
    It 'the other PCs, for somebody who wants to continue one' {
        $o = Get-PcOverview -Here (New-Here ([pscustomobject]@{ pcId = $Other })) -Database $Db
        $o.action | Should -Be 'keep'; $o.question | Should -BeNullOrEmpty; @($o.choose.options | ForEach-Object name) | Should -Be @('GAMING-PC'); $o.choose.options[0].description | Should -Match 'still sending'
        (Get-PcOverview -Here (New-Here $null) -Database (New-Database)).choose | Should -BeNullOrEmpty
    }
    It 'a name that is taken, one that is free, and a database nobody here can read' {
        (Get-PcOverview -Here (New-MarkedHere $null) -Database $Db -PcName 'GAMING-PC').message | Should -Match 'Another PC stores its data as GAMING-PC'
        $o = Get-PcOverview -Here (New-Here $null) -Database $Db -PcName 'TEST-FREE-PC'; $o.message | Should -BeNullOrEmpty; $o.action | Should -Be 'register'
        $o = Get-PcOverview -Here (New-Here $null) -Database ([pscustomobject]@{ readable = $false; registrations = @(); names = @() }); $o.checked | Should -BeFalse; $o.action | Should -Be 'register'; "$($o.lines)" | Should -Match 'cannot be shown'
    }
    It 'a look-up that failed: what went wrong, and a question without a PC to continue' {
        $o = Get-PcOverview -Here (New-Here $null) -Database ([pscustomobject]@{ readable = $false; failed = $true; problem = "timeout$([char]27)[2J reached"; registrations = @(); names = @() })
        $o.checked | Should -BeFalse; $o.action | Should -Be 'ask'; $o.reason | Should -Be 'look-up-failed'; $o.question.proposed | Should -BeExactly 'TEST-PC'; @($o.question.options).Count | Should -Be 0; $o.choose | Should -BeNullOrEmpty
        $o.question.text | Should -Match 'timeout'; "$($o.lines)" | Should -Match 'timeout'; "$($o.lines)$($o.question.text)" | Should -Not -Match '[\p{Cc}]'; "$($o.lines)" | Should -Not -Match 'No login here'
    }
    It 'holds no ID, no mark and no key' { Get-PcOverview -Here (New-Here $null) -Database $Db | ConvertTo-Json -Depth 6 | Should -Not -Match "$Id|$Other|$Mark|$Key" }
}

Describe 'The questions in the console' {
    BeforeEach {
        Mock -ModuleName Wtf.Tui Test-TuiCursor { $false }
        Mock -ModuleName Wtf.Tui Write-Host { }
        Mock Write-Host { }
        $script:Answers = New-Object Collections.Queue
        Mock -ModuleName Wtf.Tui Read-Host { if ($script:Answers.Count) { $script:Answers.Dequeue() } else { throw 'asked more than the test answered' } }
        $script:Question = [pscustomobject]@{ Title = 'This PC is known'; Text = 'x'; Options = @([pscustomobject]@{ Name = 'GAMING-PC'; Label = 'Continue GAMING-PC'; Description = 'last seen 3 days ago' }); New = [pscustomobject]@{ Label = 'Use a name of its own'; Description = 'y' } }
    }
    It 'Enter takes the preselected PC' { $Answers.Enqueue(''); (Read-PcChoice -Question $Question -Proposed 'TEST-PC-1f0e' -Selected 'GAMING-PC').ContinuePc | Should -BeExactly 'GAMING-PC' }
    It 'Enter takes a name of its own, the proposed one, when nothing is preselected' {
        $Answers.Enqueue(''); $Answers.Enqueue('')
        $a = Read-PcChoice -Question $Question -Proposed 'TEST-PC-1f0e'
        $a.PcName | Should -BeExactly 'TEST-PC-1f0e'; $a.ContainsKey('ContinuePc') | Should -BeFalse
    }
    It 'asks again for a name that is not allowed' {
        foreach ($t in '2', 'not a name!', 'TEST-NEW-PC') { $Answers.Enqueue($t) }
        (Read-PcChoice -Question $Question -Proposed 'TEST-PC-1f0e' -Selected 'GAMING-PC').PcName | Should -BeExactly 'TEST-NEW-PC'
    }
    It 'a login that can read is asked for, may be left out, and is tried' {
        Mock New-PcReader { if ($Headers.Authorization -eq "Basic $([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('reader:made-up')))") { { 'read' } } else { { throw 'authorization failed' } } }
        $Answers.Enqueue(''); Read-PcLookupLogin -Major 1 -Url 'http://influx.example.lan:8086' -Database 'pcmetrics' | Should -BeNullOrEmpty
        $pw = { param($t) $s = New-Object Security.SecureString; foreach ($c in $t.ToCharArray()) { $s.AppendChar($c) }; $s }
        foreach ($t in 'reader', (& $pw 'wrong'), 'reader', (& $pw 'made-up')) { $Answers.Enqueue($t) }
        Read-PcLookupLogin -Major 1 -Url 'http://influx.example.lan:8086' -Database 'pcmetrics' | Should -BeOfType scriptblock
        $Answers.Count | Should -Be 0
    }
}

Describe 'The registration the collector repeats' {
    BeforeAll {
        $script:File = Join-Path $TestDrive 'pc-registration.lp'
        $script:Line = @{ Id = $Id; SystemName = 'TEST-PC'; Hardware = $Mark; Model = 'AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 4090'; Version = '2.2.0'; Key = $Key; KeyCreated = 1767225600000000000L }
        $script:Text = (@(ConvertTo-PcRegistrationLine @Line) -join "`n") + "`n"
        $script:Conf = Join-Path $TestDrive 'telegraf.conf'
        $null = & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $Repo 'examples\hardware-profile.json') -OutFile $Conf -InfluxUrl 'http://influx.example.lan:8086' -InfluxVersion 1 -HostName 'GAMING-PC' -PcRegistration $File 6>$null
        $script:ConfText = [IO.File]::ReadAllText($Conf)
    }
    BeforeEach { [IO.File]::WriteAllText($File, $Text) }
    It 'gives Telegraf the chosen name, and nothing new without one' {
        $ConfText | Should -Match '(?m)^  hostname = "GAMING-PC"\r?$'
        $plain = Join-Path $TestDrive 'plain.conf'
        $null = & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $Repo 'examples\hardware-profile.json') -OutFile $plain -InfluxUrl 'http://influx.example.lan:8086' -InfluxVersion 1 6>$null
        $t = [IO.File]::ReadAllText($plain); $t | Should -Match '(?m)^  hostname = ""\r?$'; $t | Should -Not -Match 'wtf_pc|pc-registration'
    }
    It 'the real Telegraf sends both points once, with the chosen name, however often it reads the file' -Skip:(-not $telegraf) {
        $part = [regex]::Match($ConfText, '(?s)\[\[inputs\.file\]\]\r?\n  alias = "pc-registration".*?dedup_interval = "24h"').Value
        $part | Should -Match 'interval = "10m"'
        $out = Join-Path $TestDrive 'sent.json'; $c = Join-Path $TestDrive 'run.conf'
        [IO.File]::WriteAllText($c, "[agent]`n  interval = ""1s""`n  flush_interval = ""1s""`n  hostname = ""GAMING-PC""`n  skip_processors_after_aggregators = true`n$($part.Replace('interval = "10m"', 'interval = "1s"'))`n[[inputs.internal]]`n[[outputs.file]]`n  files = [""$($out.Replace('\', '/'))""]`n  data_format = ""json""`n")
        $p = Start-Process -FilePath (Get-TestTelegraf) -ArgumentList '--config', "`"$c`"" -PassThru -WindowStyle Hidden -RedirectStandardError (Join-Path $TestDrive 'run.err')
        try { Start-Sleep -Seconds 6 } finally { $p.Kill(); $p.WaitForExit() }
        $sent = @(Get-Content $out -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json })
        @($sent | Where-Object { $_.name -eq 'internal_agent' }).Count | Should -BeGreaterThan 2      # it did read several times
        $pc = @($sent | Where-Object { $_.name -eq 'wtf_pc' }); $pc.Count | Should -Be 1; $pc[0].tags.host | Should -BeExactly 'GAMING-PC'
        $pc[0].fields.id | Should -BeExactly $Id; $pc[0].fields.os_name | Should -BeExactly 'TEST-PC'; $pc[0].fields.model | Should -BeExactly $Line.Model
        $k = @($sent | Where-Object { $_.name -eq 'wtf_pc_key' }); $k.Count | Should -Be 1; $k[0].fields.key | Should -BeExactly $Key
    }
    It 'keeps the key for a later upgrade that cannot read it' {
        $k = Read-PcRegistrationKey -Path $File; $k.Key | Should -BeExactly $Key; "$($k.Created)" | Should -BeExactly "$($Line.KeyCreated)"
        (Read-PcRegistrationKey -Path (Join-Path $TestDrive 'none.lp')).Key | Should -BeNullOrEmpty
    }
    It 'a hardware rescan changes the model in it and nothing else' {
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeTrue
        [IO.File]::ReadAllText($File) | Should -BeExactly $Text.Replace('RTX 4090', 'RTX 5090')
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeFalse
        $bare = $Line.Clone(); $bare.Model = ''; [IO.File]::WriteAllText($File, (@(ConvertTo-PcRegistrationLine @bare) -join "`n"))
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeTrue; [IO.File]::ReadAllText($File) | Should -Match '(?m)^wtf_pc .*model="AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090"'
        Update-PcRegistrationFile -Path (Join-Path $TestDrive 'none.lp') -Part $Part | Should -BeFalse
    }
}

Describe 'install.ps1 and the name of the PC (-WhatIf, -GenerateOnly)' {
    BeforeAll {
        $script:Work = Join-Path $TestDrive 'work'; [void][IO.Directory]::CreateDirectory($Work)
        $script:Shell = (Get-Process -Id $PID).Path; $script:Me = [Environment]::MachineName
        # A stand-in for InfluxDB 1.x. Its address says what it holds: /empty, or /known with data under Windows' name of this PC and a registered GAMING-PC.
        $probe = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $probe.Start(); $script:Port = $probe.LocalEndpoint.Port; $probe.Stop()
        $script:Listener = New-Object Net.HttpListener; $Listener.Prefixes.Add("http://localhost:$Port/"); $Listener.Start()
        $script:Writes = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
        $script:Server = [powershell]::Create().AddScript({
                param($listener, $me, $id, $writes)
                while ($listener.IsListening) {
                    try { $c = $listener.GetContext() } catch { return }
                    $status = 200; $body = '{"results":[{"statement_id":0}]}'; $path = $c.Request.Url.AbsolutePath; $q = "$($c.Request.QueryString['q'])"
                    $c.Response.Headers['X-Influxdb-Version'] = '1.8.10'; $c.Response.Headers['X-Influxdb-Build'] = 'OSS'
                    if ($c.Request.HttpMethod -eq 'POST') { [void]$writes.Add($path); $status = 204 }
                    elseif ($path -like '*/ping') { $status = 204 }
                    elseif ($q -match '^SHOW DATABASES') { $body = '{"results":[{"statement_id":0,"series":[{"name":"databases","columns":["name"],"values":[["pcmetrics"]]}]}]}' }
                    elseif ($path -like '/known/*') {
                        $t = [DateTime]::UtcNow.AddDays(-3).ToString('o')
                        $series = if ($q -match '^SELECT "id".*FROM "wtf_pc" ') { '{"name":"wtf_pc","tags":{"host":"GAMING-PC"},"columns":["time","id","platform","os_name","hardware","model","version"],"values":[["' + $t + '","' + $id + '","windows","GAMING-PC",null,"AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090","2.2.0"]]}' }
                        elseif ($q -match '^SELECT last\("readings"\)') { ($me, 'GAMING-PC' | ForEach-Object { '{"name":"wtf_collector_health","tags":{"host":"' + $_ + '"},"columns":["time","v"],"values":[["' + $t + '",10]]}' }) -join ',' }
                        if ($series) { $body = '{"results":[{"statement_id":0,"series":[' + $series + ']}]}' }
                    }
                    $c.Response.StatusCode = $status
                    if ($status -eq 200) { $c.Response.ContentType = 'application/json'; $b = [Text.Encoding]::UTF8.GetBytes($body); $c.Response.OutputStream.Write($b, 0, $b.Length) }
                    $c.Response.Close()
                }
            }).AddArgument($Listener).AddArgument($Me).AddArgument($Id).AddArgument($Writes)
        $null = $Server.BeginInvoke()
        $start = { param([string]$Name, [string]$Call)
            $data = Join-Path $Work "data-$Name"; [void][IO.Directory]::CreateDirectory($data)
            $file = Join-Path $Work "$Name.ps1"      # called as a script: "-File" passes "-Tray:$false" as text, which a switch refuses
            [IO.File]::WriteAllText($file, "& '$Repo\src\install.ps1' -NonInteractive -InfluxVersion 1 -Username telegraf -Password (ConvertTo-SecureString 'made-up' -AsPlainText -Force) -ServiceName wtf-test-none -ProfilePath '$Repo\examples\hardware-profile.json' -InstallDir '$Work\pf-$Name\telegraf' -OutputDir '$Work\out-$Name' $Call`r`nexit `$LASTEXITCODE", (New-Object Text.UTF8Encoding $true))
            $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`""
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.EnvironmentVariables['ProgramData'] = $data
            $p = [Diagnostics.Process]::Start($psi); @{ Process = $p; Text = $p.StandardOutput.ReadToEndAsync() } }
        $known = "-InfluxUrl http://localhost:$Port/known"; $tray = '-Tray:$false'
        $calls = [ordered]@{
            list = "-ListPcs $known"; listEmpty = "-ListPcs -InfluxUrl http://localhost:$Port/empty"
            new = "-WhatIf -InfluxUrl http://localhost:$Port/empty"; taken = "-WhatIf $known"; named = "-WhatIf $known -PcName TEST-NEW-PC"; continued = "-WhatIf $known -ContinuePc GAMING-PC"
            unknown = "-WhatIf $known -ContinuePc TEST-NONE-PC"; bad = "-WhatIf $known -PcName 'not a name'"; both = "-WhatIf $known -PcName TEST-A-PC -ContinuePc GAMING-PC"
            files = '-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -PcName TEST-NEW-PC'; filesContinue = '-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -ContinuePc GAMING-PC'
        }
        $script:Runs = @{}; $names = @($calls.Keys)
        for ($i = 0; $i -lt $names.Count; $i += 3) {
            $batch = @($names[$i..([Math]::Min($i + 2, $names.Count - 1))] | ForEach-Object { @{ Name = $_; Run = (& $start $_ "$(if ($calls[$_] -notlike '-GenerateOnly*') { $tray }) $($calls[$_])") } })
            foreach ($b in $batch) { $t = $b.Run.Text.Result; $b.Run.Process.WaitForExit(); $Runs[$b.Name] = [pscustomobject]@{ ExitCode = $b.Run.Process.ExitCode; Text = $t -replace '\r?\n\s*', ' ' } }
        }
        function Get-Conf([string]$Name) { [IO.File]::ReadAllText((Join-Path $Work "out-$Name\telegraf.conf")) }
    }
    AfterAll { if ($Listener) { $Listener.Close() }; if ($Server) { $Server.Dispose() } }
    It 'a PC the database does not know is registered under Windows'' name, and telegraf.conf names none' {
        $Runs.new.ExitCode | Should -Be 0 -Because $Runs.new.Text
        $Runs.new.Text | Should -Match "would: register this PC in the database as $([regex]::Escape($Me)), and again every day"
        $c = Get-Conf 'new'; $c | Should -Match '(?m)^  hostname = ""\r?$'; $c | Should -Match 'alias = "pc-registration"'
    }
    It 'data of that name from before: the plan says an install would stop, and the options' {
        $Runs.taken.Text | Should -Match 'would stop here \(exit code 2\)'; $Runs.taken.Text | Should -Match "-ContinuePc $([regex]::Escape($Me))"; $Runs.taken.Text | Should -Match '-PcName'
    }
    It '-PcName is used in telegraf.conf, and for this PC''s dashboard' {
        $Runs.named.ExitCode | Should -Be 0 -Because $Runs.named.Text
        $Runs.named.Text | Should -Match 'as TEST-NEW-PC, and again every day'; Get-Conf 'named' | Should -Match '(?m)^  hostname = "TEST-NEW-PC"\r?$'
    }
    It '-ContinuePc goes on under the name of the PC it names' {
        $Runs.continued.ExitCode | Should -Be 0 -Because $Runs.continued.Text
        $Runs.continued.Text | Should -Match 'Continuing the history of GAMING-PC'; Get-Conf 'continued' | Should -Match '(?m)^  hostname = "GAMING-PC"\r?$'
    }
    It 'refuses an unknown PC, a name that is not allowed, and both options at once' {
        $Runs.unknown.Text | Should -Match "no PC named 'TEST-NONE-PC'.*It knows: .*GAMING-PC"
        $Runs.bad.ExitCode | Should -Be 2; $Runs.bad.Text | Should -Match 'cannot be used'
        $Runs.both.ExitCode | Should -Be 2; $Runs.both.Text | Should -Match '-PcName.*-ContinuePc'
    }
    It '-GenerateOnly takes -PcName, and has no database to look up -ContinuePc in' {
        $Runs.files.ExitCode | Should -Be 0 -Because $Runs.files.Text; Get-Conf 'files' | Should -Match '(?m)^  hostname = "TEST-NEW-PC"\r?$'; Get-Conf 'files' | Should -Not -Match 'pc-registration'
        $Runs.filesContinue.ExitCode | Should -Be 2
    }
    It '-ListPcs shows the PCs and what an install would do, and makes no files' {
        $Runs.list.ExitCode | Should -Be 0 -Because $Runs.list.Text
        $Runs.list.Text | Should -Match 'GAMING-PC: last seen 3 days ago, AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090'; $Runs.list.Text | Should -Match "$([regex]::Escape($Me)): last seen 3 days ago, not registered"
        $Runs.list.Text | Should -Match 'An install would ask\. Without a console: .*-ContinuePc'; $Runs.list.Text | Should -Not -Match 'Hardware profile|HWiNFO|Test write'
        $Runs.listEmpty.Text | Should -Match 'knows no PC yet'; $Runs.listEmpty.Text | Should -Match "data is stored as $([regex]::Escape($Me))"
        Join-Path $Work 'out-list\telegraf.conf' | Should -Not -Exist
    }
    It 'the setup windows get the question from the real installer' {
        $data = Join-Path $Work 'data-window'; [void][IO.Directory]::CreateDirectory($data)
        $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Repo\src\scripts\Invoke-Setup.ps1`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.EnvironmentVariables['ProgramData'] = $data
        $p = [Diagnostics.Process]::Start($psi); $out = $p.StandardOutput.ReadToEndAsync()
        $b = [Text.Encoding]::UTF8.GetBytes("{""schema"":1,""operation"":""pcs"",""parameters"":{""InfluxUrl"":""http://localhost:$Port/known"",""InfluxVersion"":""1"",""Username"":""telegraf""},""secrets"":{""Password"":""S3ntinel-pw""}}")
        $p.StandardInput.BaseStream.Write($b, 0, $b.Length); $p.StandardInput.BaseStream.Dispose(); $p.WaitForExit()
        $last = $out.Result.TrimEnd() -split '\r?\n' | Select-Object -Last 1 | ConvertFrom-Json
        $last.exitCode | Should -Be 0 -Because $out.Result; $last.data.checked | Should -BeTrue; $last.data.present | Should -BeExactly $Me; $last.data.action | Should -Be 'ask'
        $last.data.question.title | Should -Not -BeNullOrEmpty; @($last.data.question.options | ForEach-Object name) | Should -Contain $Me; @($last.data.choose.options | ForEach-Object name) | Should -Contain 'GAMING-PC'
        $out.Result | Should -Not -Match "S3ntinel|$Id"
    }
    It 'writes nothing to the database in a plan' { @($Writes).Count | Should -Be 0 }
}
