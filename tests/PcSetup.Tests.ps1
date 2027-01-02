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

Describe 'An install that failed after it registered this PC, and the next try' {
    BeforeAll {
        $script:Kept = [pscustomobject]@{ Id = $Other; Name = 'TEST-PC' }
        # What the first try left in the database: it could not read, so there is no mark. And data of the version before.
        $script:Left = New-Database -Names (New-Name 'TEST-PC' 7200) -Registrations (New-Registration 'TEST-PC' $Other '')
        $script:Closed = New-Database; $Closed.readable = $false
        function Get-Retry($Settings, $Kept, $Database, [string]$PcName) {
            $h = New-Here $Settings; $name = Use-PcKept -Here $h -Kept $Kept -Database $Database -PcName $PcName
            $a = Get-PcAnswer -Here $h -Database $Database -PcName $name
            if ($a.Stop) { "stop: $($a.Stop)" } else { "$($a.Decision.action) $($a.Decision.name) $($a.Decision.id)" }
        }
    }
    It 'an upgrade finds its own registration again, and without the kept ID it was stopped' {
        $before = [pscustomobject]@{ database = 'pcmetrics' }
        Get-Retry $before $null $Left | Should -Match '^stop: .*There is|^stop: .*already has data of a PC named TEST-PC'
        Get-Retry $before $Kept $Left | Should -BeExactly "keep TEST-PC $Other"
        Get-Retry $before $Kept $Closed | Should -BeExactly "keep TEST-PC $Other"
    }
    It 'a first install goes on with its name, also when nobody can read the database' {
        $named = [pscustomobject]@{ Id = $Other; Name = 'GAMING-PC' }
        Get-Retry $null $named (New-Database -Registrations (New-Registration 'GAMING-PC' $Other '')) | Should -BeExactly "keep GAMING-PC $Other"
        Get-Retry $null $named $Closed | Should -BeExactly "register GAMING-PC $Other"
        $failed = New-Database; $failed.readable = $false; $failed | Add-Member failed $true
        Get-Retry $null $named $failed | Should -BeExactly "register GAMING-PC $Other"
        Get-Retry $null $named $Closed 'TEST-NEW-PC' | Should -BeExactly "register TEST-NEW-PC $Other" -Because 'the name that is given now counts'
    }
    It 'is not used for an install that has an ID, or for another name than the one it was registered with' {
        Get-Retry ([pscustomobject]@{ pcId = $Id }) $Kept (New-Database) | Should -BeExactly "keep TEST-PC $Id"
        $elsewhere = [pscustomobject]@{ Id = $Other; Name = 'GAMING-PC' }
        Get-Retry ([pscustomobject]@{ database = 'pcmetrics' }) $elsewhere (New-Database) | Should -Not -Match $Other
        Get-Retry ([pscustomobject]@{ database = 'pcmetrics' }) $elsewhere (New-Database -Registrations (New-Registration 'GAMING-PC' $Other '')) 'GAMING-PC' | Should -Match "GAMING-PC $Other$"
    }
    It 'install.ps1 keeps it before it registers, a rollback leaves it, and the finished install removes it' {
        $src = [IO.File]::ReadAllText((Join-Path $Repo 'src\install.ps1'))
        $at = { param([string]$Text) $i = $src.IndexOf($Text); $i | Should -BeGreaterThan 0 -Because $Text; $i }
        $order = @('$transaction = [ordered]@{ Previous', 'Set-WtfPendingPc -Id $pc.Id -Name $pcHost', 'ConvertTo-PcRegistrationLine @pcLine -HostName $pcHost', '$transaction.Committed = $true', '{ Set-WtfPendingPc }', 'Set-WtfChosenName $transaction.PcName.Was') | ForEach-Object { & $at $_ }
        ($order | Sort-Object) -join ',' | Should -Be ($order -join ',')
        [regex]::Matches($src, 'Set-WtfPendingPc').Count | Should -Be 2 -Because 'the rollback does not touch it'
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
        $a.Decision.action | Should -Be 'continue'; $a.Decision.id | Should -BeExactly $Other; "$Said" | Should -Match 'waiting until nothing new came for 2 minutes'
        $a = Get-PcAnswer -Here $here -Database (& $db 20) -Say $Say -WaitSeconds 0 -Again { & $db 5 }
        $a.Stop | Should -Match 'another install may still send them'
        # One that sends every minute or so: nothing new at the first looks says nothing yet, and as soon as something comes it is known.
        $script:Looks = 0
        $a = Get-PcAnswer -Here $here -Database $same -Say $Say -WaitSeconds 5 -PollSeconds 0.1 -Again { $script:Looks++; if ($script:Looks -lt 4) { $same } else { & $db 2 } }
        $a.Stop | Should -Match 'another install may still send them'; $Looks | Should -Be 4
        # Quiet for two minutes by the last value's own time: no need to wait longer. A last look that failed says nothing.
        $old = & $db 119; $script:Looks = 0
        $a = Get-PcAnswer -Here $here -Database $old -Say $Say -WaitSeconds 30 -PollSeconds 0.5 -Again { $script:Looks++; $old }
        $a.Decision.action | Should -Be 'continue'; $Looks | Should -BeLessThan 8
        $gone = New-Database; $gone.readable = $false
        $a = Get-PcAnswer -Here $here -Database $same -Say $Say -WaitSeconds 0.3 -PollSeconds 0.1 -Again { $gone }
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
    It 'says how far back an InfluxDB 3 was searched, and nothing for the others' {
        $back = New-Database -Names (New-Name 'GAMING-PC' 7200); $back | Add-Member lookedBack ([pscustomobject]@{ registrations = 90; values = 7 })
        $o = Get-PcOverview -Here (New-Here $null) -Database $back
        "$($o.lines)" | Should -Match 'InfluxDB 3 let setup look back 90 days for registered PCs and 7 days for the data of others.*not in the list'; $o.lookedBack.registrations | Should -Be 90; $o.choose.text | Should -Match '90 days'
        $o = Get-PcOverview -Here (New-Here $null) -Database $Db; "$($o.lines)$($o.choose.text)" | Should -Not -Match 'look back'; $o.lookedBack | Should -BeNullOrEmpty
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
        # As InfluxDB 2 does it: a token that can only write gets an empty list of measurements, and is refused at the data itself.
        Mock New-PcReader { if ($Headers.Authorization -eq "Basic $([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('reader:made-up')))") { { [pscustomobject]@{} } } else { { param($Query) if ($Query -match '^SHOW MEASUREMENTS') { [pscustomobject]@{} } else { throw 'database not found: pcmetrics' } } } }
        $Answers.Enqueue(''); Read-PcLookupLogin -Major 1 -Url 'http://influx.example.lan:8086' -Database 'pcmetrics' | Should -BeNullOrEmpty
        $pw = { param($t) $s = New-Object Security.SecureString; foreach ($c in $t.ToCharArray()) { $s.AppendChar($c) }; $s }
        foreach ($t in 'reader', (& $pw 'wrong'), 'reader', (& $pw 'made-up')) { $Answers.Enqueue($t) }
        $found = Read-PcLookupLogin -Major 1 -Url 'http://influx.example.lan:8086' -Database 'pcmetrics'
        $found.Reader | Should -BeOfType scriptblock; $found.Database.readable | Should -BeTrue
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
    It 'the real Telegraf sends a model that a rescan found at once, although the file had none' -Skip:(-not $telegraf) {
        $bare = $Line.Clone(); $bare.Model = ''; $bare.Hardware = ''; [IO.File]::WriteAllText($File, (@(ConvertTo-PcRegistrationLine @bare) -join "`n") + "`n")
        $section = [regex]::Match($ConfText, '(?s)\[\[inputs\.file\]\]\r?\n  alias = "pc-registration".*?dedup_interval = "24h"').Value
        $out = Join-Path $TestDrive 'sent-model.json'; $c = Join-Path $TestDrive 'run-model.conf'
        [IO.File]::WriteAllText($c, "[agent]`n  interval = ""1s""`n  flush_interval = ""1s""`n  hostname = ""GAMING-PC""`n  skip_processors_after_aggregators = true`n$($section.Replace('interval = "10m"', 'interval = "1s"'))`n[[outputs.file]]`n  files = [""$($out.Replace('\', '/'))""]`n  data_format = ""json""`n")
        $p = Start-Process -FilePath (Get-TestTelegraf) -ArgumentList '--config', "`"$c`"" -PassThru -WindowStyle Hidden -RedirectStandardError (Join-Path $TestDrive 'run-model.err')
        try { Start-Sleep -Seconds 4; Update-PcRegistrationFile -Path $File -Part $Part | Should -BeTrue; Start-Sleep -Seconds 4 } finally { $p.Kill(); $p.WaitForExit() }
        $pc = @(Get-Content $out -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.name -eq 'wtf_pc' })
        ($pc | ForEach-Object { "'$($_.fields.model)'" }) -join ' ' | Should -BeExactly "'' 'AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090'"
    }
    It 'keeps the key for a later upgrade that cannot read it' {
        $k = Read-PcRegistrationKey -Path $File; $k.Key | Should -BeExactly $Key; "$($k.Created)" | Should -BeExactly "$($Line.KeyCreated)"
        (Read-PcRegistrationKey -Path (Join-Path $TestDrive 'none.lp')).Key | Should -BeNullOrEmpty
    }
    It 'a hardware rescan changes the model in it and nothing else' {
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeTrue
        [IO.File]::ReadAllText($File) | Should -BeExactly $Text.Replace('RTX 4090', 'RTX 5090')
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeFalse
        $bare = $Line.Clone(); $bare.Model = ''; $bare.Hardware = ''; [IO.File]::WriteAllText($File, (@(ConvertTo-PcRegistrationLine @bare) -join "`n"))
        Update-PcRegistrationFile -Path $File -Part $Part | Should -BeTrue; [IO.File]::ReadAllText($File) | Should -Match '(?m)^wtf_pc .*model="AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090"'
        Update-PcRegistrationFile -Path (Join-Path $TestDrive 'none.lp') -Part $Part | Should -BeFalse
    }
}

Describe 'install.ps1 and the name of the PC (-WhatIf, -GenerateOnly)' {
    BeforeAll {
        $script:Work = Join-Path $TestDrive 'work'; [void][IO.Directory]::CreateDirectory($Work)
        $script:Shell = (Get-Process -Id $PID).Path; $script:Me = [Environment]::MachineName
        # A stand-in for InfluxDB 1.x. Its address says what it holds: /empty, or /known with data under Windows' name of this PC and a registered GAMING-PC.
        # /failing can be read, but the look-up of the PCs ends in an error; /write refuses every query.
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
                    elseif ($path -like '/write/*') { $body = '{"results":[{"statement_id":0,"error":"not authorized to execute statement"}]}' }
                    elseif ($path -like '/failing/*' -and $q -match 'wtf_pc') { $body = '{"results":[{"statement_id":0,"error":"timeout reached"}]}' }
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
            [IO.File]::WriteAllText($file, "& '$Repo\src\install.ps1' -NonInteractive -InfluxVersion 1 -Username telegraf -Password (ConvertTo-SecureString 'made-up' -AsPlainText -Force) -ServiceName wtf-test-none $(if ($Call -notmatch '-ProfilePath|-HWiNFOPath') { "-ProfilePath '$Repo\examples\hardware-profile.json'" }) -InstallDir '$Work\pf-$Name\telegraf' -OutputDir '$Work\out-$Name' $Call`r`nexit `$LASTEXITCODE", (New-Object Text.UTF8Encoding $true))
            $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`""
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.EnvironmentVariables['ProgramData'] = $data
            $p = [Diagnostics.Process]::Start($psi); @{ Process = $p; Text = $p.StandardOutput.ReadToEndAsync() } }
        $collector = New-CollectorDouble -Dir (Join-Path $Work 'collector')
        $known = "-InfluxUrl http://localhost:$Port/known"; $tray = '-Tray:$false'
        $calls = [ordered]@{
            list = "-ListPcs $known"; listEmpty = "-ListPcs -InfluxUrl http://localhost:$Port/empty"
            new = "-WhatIf -InfluxUrl http://localhost:$Port/empty"; taken = "-WhatIf $known"; named = "-WhatIf $known -PcName TEST-NEW-PC"; continued = "-WhatIf $known -ContinuePc GAMING-PC"
            unknown = "-WhatIf $known -ContinuePc TEST-NONE-PC"; bad = "-WhatIf $known -PcName 'not a name'"; both = "-WhatIf $known -PcName TEST-A-PC -ContinuePc GAMING-PC"
            lhm = "-WhatIf $known -PcName TEST-NEW-PC -SensorSource lhm -CollectorDir '$collector' -AllowUntrustedCollector -ExcludeSensor 'gone|sensor' -ProfilePath '$Repo\examples\sensor-profile-lhm.json'"; before = "-WhatIf $known -PcName TEST-NEW-PC -HWiNFOPath '$Work\none\HWiNFO64.exe'"
            failing = "-WhatIf -InfluxUrl http://localhost:$Port/failing"; failingNamed = "-WhatIf -InfluxUrl http://localhost:$Port/failing -PcName TEST-NEW-PC"; failingList = "-ListPcs -InfluxUrl http://localhost:$Port/failing"; refused = "-WhatIf -InfluxUrl http://localhost:$Port/write"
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
    It 'a new name works with the 2.0 collector too, whose sensor choices are checked in between' {
        $Runs.lhm.ExitCode | Should -Be 0 -Because $Runs.lhm.Text
        $Runs.lhm.Text | Should -Match '1 of the sensors given are not on this PC'
        Get-Conf 'lhm' | Should -Match '(?m)^  hostname = "TEST-NEW-PC"\r?$'
    }
    It 'asks which PC this is before HWiNFO or a driver is installed: a stop leaves the PC as it was' {
        $Runs.before.ExitCode | Should -Be 2; $Runs.before.Text | Should -Match 'HWiNFO64\.exe'' does not exist' -Because 'the first step that needs HWiNFO ends this run'
        $Runs.before.Text | Should -Match 'Which PC this is.*HWiNFO64\.exe'' does not exist'
        $src = [IO.File]::ReadAllText((Join-Path $Repo 'src\install.ps1'))
        $at = { param([string]$Text) $i = $src.IndexOf($Text); $i | Should -BeGreaterThan 0 -Because $Text; $src.IndexOf($Text, $i + 1) | Should -Be -1 -Because "$Text once"; $i }
        $order = @('if (-not $Local) { . $useDatabase }', 'Invoke-PawnIOOffer -CanPrompt', 'Invoke-HwinfoPrerequisite -Path', 'Get-HwinfoAutostart -InstalledPaths', 'New-CollectorProfile -Directory', "'Install-LocalStack.ps1') @stackArgs", 'if ($Local) { . $useDatabase }') | ForEach-Object { & $at $_ }
        ($order | Sort-Object) -join ',' | Should -Be ($order -join ',')
    }
    It 'a look-up that fails stops a new install that nobody watches, and says why; a name that is given goes on' {
        $Runs.failing.Text | Should -Match 'would stop here \(exit code 2\): The PCs the database knows could not be looked up \(timeout reached\)'; $Runs.failing.Text | Should -Not -Match 'no login here can read'
        $Runs.failingNamed.ExitCode | Should -Be 0 -Because $Runs.failingNamed.Text
        $Runs.failingNamed.Text | Should -Not -Match 'would stop here \(exit code 2\)'; $Runs.failingNamed.Text | Should -Match 'could not be looked up \(timeout reached\)'; Get-Conf 'failingNamed' | Should -Match '(?m)^  hostname = "TEST-NEW-PC"\r?$'
        $Runs.failingList.Text | Should -Match 'could not be looked up \(timeout reached\)'
        $Runs.refused.Text | Should -Not -Match 'would stop here \(exit code 2\)'; $Runs.refused.Text | Should -Match 'no login here can read it \(not authorized to execute statement\)'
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
    It '-ListPcs says nothing about this PC''s sensors or driver, with a local InfluxDB either, which is looked at after them' {
        $src = [IO.File]::ReadAllText((Join-Path $Repo 'src\install.ps1'))
        foreach ($step in 'Get-HwinfoAutostart -InstalledPaths', 'Invoke-PawnIOOffer -CanPrompt') {
            @($src.Substring(0, $src.IndexOf($step)) -split '\r?\n' | Where-Object { $_ -match '^    if \(' })[-1] | Should -Match '-not \$ListPcs' -Because $step
        }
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
