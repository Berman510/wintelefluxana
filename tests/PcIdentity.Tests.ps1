# Which PC is this: the cases of tests/fixtures/pc-identity.json, which the Linux setup passes too, and what Windows does with them.
# Nothing here reads or writes a real install, registry record or InfluxDB.
BeforeDiscovery {
    $fixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\pc-identity.json')) | ConvertFrom-Json
    $decisions = @($fixture.decisions | ForEach-Object { @{ Row = $_.row; Name = $_.name; Case = $_ } })
    $marks = @($fixture.hardwareMarks | ForEach-Object { @{ Name = $_.name; Case = $_ } })
    $keys = @($fixture.keys | ForEach-Object { @{ Name = $_.name; Case = $_ } })
    $proposed = @($fixture.names.proposed | ForEach-Object { @{ Name = $_.name; Expected = $_.expected; Case = $_ } })
    # The name without control characters: the test report is XML and cannot hold them.
    $shown = @($fixture.shownTexts | ForEach-Object { @{ Name = $_.text -replace '[\p{C}\p{Zl}\p{Zp}]', '?'; Case = $_ } })
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $script:Repo 'src\scripts'
    foreach ($m in 'Wtf.Common', 'PcIdentity') { Import-Module (Join-Path $script:Scripts "$m.psm1") -Force }
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Fixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\pc-identity.json')) | ConvertFrom-Json
    # Everything but ASCII as its number: PowerShell takes some different texts for the same.
    $script:Ascii = { param([string]$s) [regex]::Replace($s, '[^\x20-\x7e]', [Text.RegularExpressions.MatchEvaluator] { param($m) '\u{0:x4}' -f [int]$m.Value[0] }) }
    # Everything of an answer, as one line: a difference shows itself.
    $script:Line = { param($d) & $Ascii ('action={0} reason={1} name={2} id={3} options=[{4}] selected={5} running=[{6}] checked={7} shared={8}' -f $d.action, $d.reason, $d.name, $d.id,
            (@($d.options) -join ', '), $(if ($null -eq $d.selected) { '(new name)' } else { $d.selected }), (@($d.running) -join ', '), $d.checked, $d.shared) }
}

Describe 'The test cases' {
    It 'are of the version this setup was made for' { $Fixture.schemaVersion | Should -Be 2 -Because 'it is raised when a rule changes: look through the changes of the cases and of docs/data-model.md, then raise it here' }
}

Describe 'The decision (Resolve-PcIdentity)' {
    It '<Row>: <Name>' -TestCases $decisions {
        param($Row, $Name, $Case)
        $d = Resolve-PcIdentity -Here $Case.here -Database $Case.database -Now ([DateTimeOffset]::Parse('2027-02-01T12:00:00Z').UtcDateTime) -Attended:$Case.attended -PcName "$($Case.given.pcName)" -ContinuePc "$($Case.given.continuePc)"
        & $Line $d | Should -BeExactly (& $Line $Case.expected)
    }
    It 'covers every row of the design, both with somebody to ask and without' {
        foreach ($row in 'own-id', 'upgrade', 'same-hardware', 'other-platform', 'name-taken', 'unknown-hardware', 'unregistered-data', 'nothing', 'no-hardware-id', 'not-readable', 'pc-name', 'continue-pc') {
            foreach ($attended in $true, $false) { @($Fixture.decisions | Where-Object { $_.row -ceq $row -and $_.attended -eq $attended }).Count | Should -BeGreaterThan 0 -Because "$row, attended $attended" }
        }
        @($Fixture.decisions | Where-Object row -eq 'bad-data').Count | Should -BeGreaterThan 5
        @($Fixture.decisions | Where-Object { -not $_.attended -and $_.expected.action -eq 'ask' }) | Should -BeNullOrEmpty -Because 'nobody can answer'
        @($Fixture.decisions | ForEach-Object { $_.now } | Select-Object -Unique).Count | Should -Be 1 -Because 'the test above uses that one time'
    }
    It 'proposes only names that are allowed, and that nobody has' {
        foreach ($c in $Fixture.decisions | Where-Object { $_.expected.action -in 'ask', 'stop' }) {
            Get-PcNameProblem $c.expected.name | Should -BeNullOrEmpty -Because $c.name
            @(@($c.database.registrations | ForEach-Object host) + @($c.database.names | ForEach-Object host) | Where-Object { $_ -ieq $c.expected.name }) | Should -BeNullOrEmpty -Because $c.name
        }
    }
}

Describe 'Names' {
    It 'takes what is allowed and refuses the rest, with the reason' {
        foreach ($n in $Fixture.names.allowed) { Get-PcNameProblem $n | Should -BeNullOrEmpty -Because $n }
        foreach ($n in $Fixture.names.refused) { Get-PcNameProblem $n | Should -Match '\.$' -Because "'$n'" }
    }
    It 'leaves out what the database holds under a name that is not allowed' {
        $id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'
        foreach ($n in $Fixture.names.refused) {
            $known = @(Get-KnownPc -Now ([DateTime]::UtcNow) -Database @{ readable = $true; registrations = @(@{ host = $n; id = $id; time = '2027-01-29T12:00:00Z' }); names = @(@{ host = $n }, @{ host = 'TEST-GOOD-PC' }) })
            @($known | ForEach-Object Name) -join '|' | Should -BeExactly 'TEST-GOOD-PC' -Because "'$n'"
        }
    }
    It 'proposes <Expected> for <Name>' -TestCases $proposed {
        param($Name, $Expected, $Case)
        & $Ascii (Get-ProposedPcName -Name $Case.name -Id $Case.id -Taken @($Case.taken)) | Should -BeExactly (& $Ascii $Expected)
    }
}

Describe 'The hardware mark' {
    It '<Name>' -TestCases $marks {
        param($Name, $Case)
        $text = Get-PcHardwareText -SystemUuid $Case.systemUuid -BoardVendor $Case.board[0] -BoardProduct $Case.board[1] -BoardSerial $Case.board[2]
        & $Ascii "$text" | Should -BeExactly (& $Ascii "$($Case.message)")
        "$(Get-PcHardwareMark -Key $Case.key -Text $text)" | Should -BeExactly "$($Case.mark)"
    }
    It 'the key of the database: <Name>' -TestCases $keys {
        param($Name, $Case)
        $k = Select-PcKey -Point @($Case.points)
        "$($k.Key)" | Should -BeExactly "$($Case.key)"
        @($k.All) -join ' ' | Should -BeExactly (@($Case.all) -join ' ')
    }
    It 'CPU and GPU match across the ways programs write them' {
        foreach ($m in $Fixture.models | Where-Object { $_.recorded.PSObject.Properties['model'] }) {
            Test-PcModelMatch -Cpu $m.here.cpu -Gpu $m.here.gpu -Model $m.recorded.model | Should -Be $m.same -Because ($m | ConvertTo-Json -Compress)
        }
        foreach ($m in $Fixture.models | Where-Object { -not $_.recorded.PSObject.Properties['model'] }) {
            Test-PcPartMatch -Cpu $m.here.cpu -Gpu $m.here.gpu -RecordedCpu $m.recorded.cpu -RecordedGpu $m.recorded.gpu | Should -Be $m.same -Because ($m | ConvertTo-Json -Compress)
        }
    }
}

Describe 'What the database is asked, and told' {
    BeforeAll {
        $script:Id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'
        $script:K1 = '00112233445566778899aabbccddeeff' * 2; $script:K2 = 'f0e1d2c3b4a5968778695a4b3c2d1e0f' * 2
        $script:Serie = { param([hashtable]$Tags, [string[]]$Columns, $Rows) [pscustomobject]@{ tags = [pscustomobject]$Tags; columns = $Columns; values = @($Rows) } }
        $script:Result = { param($Series) if ($Series) { [pscustomobject]@{ series = @($Series) } } else { [pscustomobject]@{} } }
    }
    It 'a database that refuses to answer is not readable, and says why' {
        $script:asked = 0
        $d = Read-PcDatabase -RetrySeconds 0 -Reader { $script:asked++; throw 'not authorized' }
        $d.readable | Should -BeFalse; $d.failed | Should -BeFalse
        $d.problem | Should -Be 'not authorized'
        $d.keys.Key | Should -BeNullOrEmpty
        $script:asked | Should -Be 1 -Because 'asking again changes nothing'
    }
    It 'a login that sees nothing when it asks for the data itself cannot read (<_>)' -TestCases 'database not found: pcs', 'user not authorized to read from database pcmetrics', 'authorization failed', "Grafana's data source did not answer the query (HTTP 403)." {
        $script:say = $_
        $d = Read-PcDatabase -RetrySeconds 0 -Reader { param($Query) if ($Query -match '^SHOW MEASUREMENTS') { [pscustomobject]@{} } else { throw $script:say } }
        $d.readable | Should -BeFalse; $d.failed | Should -BeFalse; $d.problem | Should -Be $script:say
    }
    It 'a look-up that fails is tried once more, and then told apart from a login that cannot read' {
        $script:asked = 0; $script:fail = 1
        $reader = { param($Query) if ($Query -match '"wtf_pc" ') { $script:asked++; if ($script:asked -le $script:fail) { throw "timeout$([char]27)[2J`nreached" } }; [pscustomobject]@{} }
        $d = Read-PcDatabase -RetrySeconds 0 -Reader $reader
        $d.readable | Should -BeTrue; $d.failed | Should -BeFalse; $d.problem | Should -BeNullOrEmpty; $script:asked | Should -Be 2
        $script:asked = 0; $script:fail = 9
        $d = Read-PcDatabase -RetrySeconds 0 -Reader $reader
        $d.readable | Should -BeFalse; $d.failed | Should -BeTrue; $script:asked | Should -Be 2; $d.problem | Should -BeExactly 'timeout [2J reached' -Because 'people see it in a console that can change the PC'
    }
    It 'asks InfluxDB 3 as far back as it lets it, for the registrations further than for the values, and says how far; the others for all of it' {
        $script:asked = New-Object Collections.Generic.List[string]
        $script:limit = 'datafusion error: External error: Query would scan 432 Parquet files, exceeding the file limit.'
        $d = Read-PcDatabase -Major 3 -SystemName 'x' -Reader { param($Query) $script:asked.Add($Query); if ($Query -match '- (\d+)d' -and [int]$Matches[1] -gt $(if ($Query -match '"wtf_pc') { 90 } else { 7 })) { throw $script:limit }; [pscustomobject]@{} }
        $d.readable | Should -BeTrue; $d.lookedBack.registrations | Should -Be 90; $d.lookedBack.values | Should -Be 7
        $days = { param($What) @($script:asked | Where-Object { $_ -match $What } | ForEach-Object { if ($_ -match '- (\d+)d') { $Matches[1] } }) -join ' ' }
        & $days '"wtf_pc_key"' | Should -Be '365 90'; & $days '"wtf_pc" ' | Should -Be '90' -Because 'what was refused once is not asked again'
        & $days 'SHOW TAG VALUES' | Should -Be '30 14 7'; & $days 'readings' | Should -Be '7'
        $script:asked.Clear()
        $d = Read-PcDatabase -Major 1 -Reader { param($Query) $script:asked.Add($Query); [pscustomobject]@{} }
        $d.lookedBack | Should -BeNullOrEmpty
        @($script:asked | Where-Object { $_ -match 'time >|\{' }) | Should -BeNullOrEmpty
    }
    It 'asks InfluxDB 3 for a shorter time only because of its files, and gives up after one day' {
        $script:asked = New-Object Collections.Generic.List[string]
        $d = Read-PcDatabase -Major 3 -RetrySeconds 0 -Reader { param($Query) $script:asked.Add($Query); if ($Query -match '- \d+d') { throw 'timeout reached' }; [pscustomobject]@{} }
        $d.failed | Should -BeTrue; @($script:asked | Where-Object { $_ -match '- 365d' }).Count | Should -Be 2; @($script:asked | Where-Object { $_ -match '- (?!365d)\d+d' }).Count | Should -Be 0
        $d = Read-PcDatabase -Major 3 -RetrySeconds 0 -Reader { param($Query) $script:asked.Add($Query); if ($Query -match '- \d+d') { throw 'exceeding the file limit' }; [pscustomobject]@{} }
        $d.failed | Should -BeTrue; $d.problem | Should -Match 'file limit'; $script:asked[-1] | Should -Match '- 1d'
    }
    It 'reads registrations, names, the last values and the keys' {
        $reader = { param($Query)
            switch -Regex ($Query) {
                'wtf_pc_key' { & $Result (& $Serie @{ host = 'A' } @('time', 'key', 'created') @(, @('2027-01-30T00:00:00Z', $K1, 1000))) }
                'FROM "wtf_pc" ' { & $Result (& $Serie @{ host = 'A' } @('time', 'id', 'platform', 'os_name', 'hardware', 'model', 'version') @(, @('2027-01-30T00:00:00Z', $Id, 'windows', 'A', $null, 'm', '2.2.0'))) }
                'SHOW TAG VALUES FROM "wtf_sensor"' { & $Result (& $Serie @{} @('key', 'value') @(@('host', 'A'), @('host', 'B'))) }
                'internal_agent" GROUP' { & $Result (& $Serie @{ host = 'B' } @('time', 'v') @(, @('2027-02-01T11:59:30.123456789Z', 5))) }
                default { & $Result $null }
            } }
        $d = Read-PcDatabase -Reader $reader
        $pcs = @(Get-KnownPc -Database $d -Now ([DateTimeOffset]::Parse('2027-02-01T12:00:00Z').UtcDateTime))
        ($pcs | ForEach-Object { "$($_.Name) $($_.Registered) $($_.Running)" }) -join ', ' | Should -BeExactly 'B False True, A True False'
        $d.keys.Key | Should -BeExactly $K1
    }
    It 'makes a key only when there is none, and takes the earlier of two' {
        $script:sent = New-Object Collections.Generic.List[string]; $script:key = $null
        $reader = { param($Query) $null = $Query; if ($script:key) { & $Result (& $Serie @{ host = 'A' } @('time', 'key', 'created') @(, $script:key)) } else { [pscustomobject]@{} } }
        $made = Initialize-PcKey -Reader $reader -Writer { param($Lines) $script:sent.Add("$Lines") } -HostName 'PC' -WaitMilliseconds 0
        $made.Key | Should -Match '^[0-9a-f]{64}$'
        $script:sent[0] | Should -Match "^wtf_pc_key,host=PC created=\d{19}i,key=""$($made.Key)"" \d{19}$"
        # Another install's, from a moment before, arrives while this one waits.
        $script:sent.Clear()
        $late = Initialize-PcKey -Reader $reader -Writer { param($Lines) $script:sent.Add("$Lines"); $script:key = @('2027-01-30T00:00:00Z', $K2, 1000) } -HostName 'PC' -WaitMilliseconds 0
        $late.Key | Should -BeExactly $K2
        $late.All.Count | Should -Be 2
        $script:sent.Clear()
        (Initialize-PcKey -Reader $reader -Writer { param($Lines) $script:sent.Add("$Lines") } -HostName 'PC' -WaitMilliseconds 0).Key | Should -BeExactly $K2
        $script:sent.Count | Should -Be 0
    }
    It 'the registration, as setup sends it and as the collector repeats it' {
        $a = @{ Id = $Id; SystemName = 'GAMING-PC'; Hardware = $K1; Model = 'CPU; GPU'; Version = '2.2.0'; Key = $K2; KeyCreated = 1000 }
        @(ConvertTo-PcRegistrationLine @a) -join '|' | Should -BeExactly "wtf_pc hardware=""$K1"",id=""$Id"",model=""CPU; GPU"",os_name=""GAMING-PC"",platform=""windows"",version=""2.2.0""|wtf_pc_key created=1000i,key=""$K2"""
        @(ConvertTo-PcRegistrationLine @a -HostName 'my pc')[0] | Should -Match '^wtf_pc,host=my\\ pc '
        @(ConvertTo-PcRegistrationLine -Id $Id -SystemName 'A' -Version '2.2.0') -join '|' | Should -BeExactly "wtf_pc hardware="""",id=""$Id"",model="""",os_name=""A"",platform=""windows"",version=""2.2.0"""
    }
    It 'asks Grafana through its data source, with the query as text in the address' {
        $script:path = ''
        $r = New-PcGrafanaReader -Connection 'c' -DatasourceUid 'u/1' -Database 'a b' -Call { param($Connection, $Path) $null = $Connection; $script:path = $Path; @{ Status = 200; Data = ('{"results":[{"series":[]}]}' | ConvertFrom-Json) } }
        $null = & $r 'SHOW "x" & y'
        $script:path | Should -BeExactly '/api/datasources/proxy/uid/u%2F1/query?db=a%20b&q=SHOW%20%22x%22%20%26%20y'
        { & (New-PcGrafanaReader -Connection 'c' -DatasourceUid 'u' -Database 'd' -Call { @{ Status = 403; Data = $null } }) 'q' } | Should -Throw '*403*'
    }
}

Describe 'This PC' {
    It 'names the CPU and the separate graphics card' {
        $p = Get-PcPart -Cpu ([pscustomobject]@{ Name = 'Intel(R) Core(TM) i7-9700K  CPU' }) -Gpu @([pscustomobject]@{ Name = 'Intel(R) UHD Graphics 630' }, [pscustomobject]@{ Name = 'Example Virtual Display' }, [pscustomobject]@{ Name = 'NVIDIA GeForce RTX 5090' })
        $p.Cpu | Should -BeExactly 'Intel Core i7-9700K CPU'
        $p.Gpu | Should -BeExactly 'NVIDIA GeForce RTX 5090'
        (Get-PcPart -Cpu $null -Gpu @()).Cpu | Should -BeExactly ''
    }
    It 'reads the hardware IDs without an administrator, and without an error where there is none' {
        $h = Get-PcHardwareId
        ($h.Keys | Sort-Object) -join ' ' | Should -Be 'BoardProduct BoardSerial BoardVendor SystemUuid'
        { Get-PcHardwareText @h } | Should -Not -Throw
    }
}

Describe 'What people read' {
    It 'a text of the database without control characters, in one line, and cut (<Name>)' -TestCases $shown {
        param($Case)
        & $Ascii (ConvertTo-PcShownText $Case.text) | Should -BeExactly (& $Ascii $Case.expected)
    }
    It 'nothing of the database reaches a console or a window as it is' {
        $evil = "$([char]27)[2J$([char]27)]0;title$([char]7)All is well`r`nFAKE-PC: last seen now$([char]0x2028)x"
        $mark = '1b857f2d5b97debfac40e37445c3e0535cfbd382b614fef3ad041239b169cc0b'
        $db = @{ readable = $true; problem = ''; keys = (Select-PcKey); names = @(@{ host = 'TEST-DECK-PC'; lastSeen = '2027-01-29T12:00:00Z'; cpu = $evil; gpu = $evil }, @{ host = 'TEST-DATA-PC'; lastSeen = '2027-01-29T12:00:00Z'; cpu = $evil; gpu = ('y' * 3000) })
            registrations = @(@{ host = 'TEST-DECK-PC'; id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'; platform = $evil; hardware = $mark; model = "$evil$('x' * 3000)"; time = '2027-01-29T12:00:00Z' }) }
        $here = @{ id = $null; name = $null; systemName = 'TEST-DECK-PC'; newId = '7f3ac0de-2e84-4fa1-8d43-6e428e3f5071'; platform = 'windows'; hardware = @($mark); cpu = 'a'; gpu = 'b' }
        $o = Get-PcOverview -Here $here -Database $db -Now ([DateTimeOffset]::Parse('2027-02-01T12:00:00Z').UtcDateTime)
        $texts = @($o.lines) + @($o.question, $o.choose | Where-Object { $_ } | ForEach-Object { $_.title; $_.text; $_.new.description; $_.options | ForEach-Object { $_.label; $_.description } })
        $texts.Count | Should -BeGreaterThan 8
        foreach ($t in $texts) { $t | Should -Not -Match '[\p{Cc}\u2028\u2029]'; $t.Length | Should -BeLessThan 400 }
        "$texts" | Should -Match 'another system'
    }
    It 'every question and every stop names the PC, the choices and the options' {
        $now = [DateTimeOffset]::Parse('2027-02-01T12:00:00Z').UtcDateTime
        foreach ($c in $Fixture.decisions) {
            $e = $c.expected
            if ($e.action -eq 'ask') {
                $q = Get-PcQuestion -Decision $e -Known @(Get-KnownPc -Database $c.database -Now $now) -Now $now -Problem 'timeout reached'
                $q.Title | Should -Not -BeNullOrEmpty; $q.Text | Should -Not -BeNullOrEmpty
                @($q.Options).Count | Should -Be @($e.options).Count -Because $c.name
                if ($e.reason -eq 'look-up-failed') { $q.Text | Should -Match 'timeout reached' }
                if ($c.row -eq 'unknown-hardware') { "$($q.Title) $($q.Text)" | Should -Not -Match '[Aa]nother PC (already )?stores' -Because $c.name }
                foreach ($o in $q.Options) { $o.Label | Should -BeExactly "Continue $($o.Name)"; $o.Description | Should -Match '^last seen ' }
                $q.New.Description | Should -Match ([regex]::Escape($e.name))
            } elseif ($e.action -eq 'stop') {
                $m = Get-PcStopMessage -Decision $e -Given "$($c.given.pcName)$($c.given.continuePc)" -Problem 'timeout reached'
                if ($e.reason -in 'look-up-failed', 'not-checked') { $m | Should -Match 'timeout reached' -Because $c.name }
                if ($c.row -eq 'unknown-hardware') { $m | Should -Not -Match 'Another PC stores' -Because $c.name }
                $m | Should -Match '\.$' -Because $c.name
                $m | Should -Not -Match 'could not be decided' -Because $c.name
                if ($e.reason -ne 'not-found') { $m | Should -Match '-PcName|-ContinuePc' -Because $c.name }
            }
        }
    }
    It 'says when a PC sent last' {
        $now = [DateTimeOffset]::Parse('2027-02-01T12:00:00Z').UtcDateTime
        Get-PcAgeText $now.AddSeconds(-30) $now | Should -Be 'now'
        Get-PcAgeText $now.AddMinutes(-3) $now | Should -Be '3 minutes ago'
        Get-PcAgeText $now.AddHours(-3) $now | Should -Be '3 hours ago'
        Get-PcAgeText $now.AddDays(-3) $now | Should -Be '3 days ago'
        Get-PcAgeText $null $now | Should -Be 'at an unknown time'
    }
}
