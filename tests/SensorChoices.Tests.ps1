# SensorChoices.psm1 (docs/sensor-choices.md): sensor-choices.json and the ids it names sensors by. The fixture
# tests/fixtures/sensor-choices.json is read by the collector's tests too, so that the two agree.
BeforeDiscovery {
    $fixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\sensor-choices.json')) | ConvertFrom-Json
    $script:Readings = @($fixture.readings | ForEach-Object { @{ Key = $_.metricKey; Reading = $_ } })
    $script:Valid = @($fixture.valid | ForEach-Object { @{ Name = $_.name; Text = $_.text; NotCollected = [string[]]@($_.notCollected) } })
    $script:Invalid = @($fixture.invalid | ForEach-Object { @{ Name = $_.name; Text = $_.text } })
}
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    Import-Module (Join-Path $Repo 'src\scripts\SensorChoices.psm1') -Force
    $script:Utf8 = New-Object Text.UTF8Encoding $false
    $script:Dir = New-TestDirectory 'choices'
    function New-ChoiceFile([string]$Text) {
        $path = Join-Path $script:Dir (([guid]::NewGuid().ToString('N')) + '.json')
        [IO.File]::WriteAllText($path, $Text, $script:Utf8)
        $path
    }
    function Test-StringList($Value) { $Value -is [string[]] }
}
AfterAll { Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'New-SensorChoice' {
    It 'gives three string arrays, empty when nothing is off' {
        foreach ($c in (New-SensorChoice), (New-SensorChoice -NotCollected @() -HiddenSensors $null -HiddenPanels @())) {
            foreach ($n in 'NotCollected', 'HiddenSensors', 'HiddenPanels') {
                Test-StringList $c.$n | Should -BeTrue -Because $n
                $c.$n.Length | Should -Be 0
            }
        }
    }
    It 'keeps a single entry an array' {
        $c = New-SensorChoice -NotCollected 'a' -HiddenSensors @('b') -HiddenPanels 'p301'
        foreach ($n in 'NotCollected', 'HiddenSensors', 'HiddenPanels') { Test-StringList $c.$n | Should -BeTrue -Because $n; $c.$n.Length | Should -Be 1 }
    }
    It 'sorts ordinally and removes duplicates, keeping names that differ only in case' {
        $c = New-SensorChoice -NotCollected 'b', 'a', 'B', 'b', '_', 'a'
        $c.NotCollected -join ',' | Should -BeExactly 'B,_,a,b'
    }
    It 'refuses <Why>' -ForEach @(
        @{ Why = 'an empty entry'; Entry = ''; Message = '*empty entry*' }
        @{ Why = 'a control character'; Entry = "a`tb"; Message = '*control character*' }
        @{ Why = 'an entry over 512 characters'; Entry = 'x' * 513; Message = '*longer than 512*' }
    ) {
        { New-SensorChoice -HiddenPanels 'ok', $Entry } | Should -Throw $Message
    }
    It 'takes 512 characters and 5000 entries, not 5001' {
        (New-SensorChoice -NotCollected ('x' * 512)).NotCollected[0].Length | Should -Be 512
        $many = [string[]](1..5000 | ForEach-Object { "s$_" })
        (New-SensorChoice -HiddenSensors ($many + 's1')).HiddenSensors.Length | Should -Be 5000       # the limit is of what is kept
        { New-SensorChoice -HiddenSensors ($many + 's5001') } | Should -Throw '*hiddenSensors has more than 5000*'
    }
}

Describe 'Read-SensorChoice and Write-SensorChoice' {
    It 'no file, or no folder, means nothing is off' {
        foreach ($path in (Join-Path $Dir 'none.json'), (Join-Path $Dir 'no-such-folder\sensor-choices.json')) {
            $c = Read-SensorChoice -Path $path
            foreach ($n in 'NotCollected', 'HiddenSensors', 'HiddenPanels') { Test-StringList $c.$n | Should -BeTrue -Because $n; $c.$n.Length | Should -Be 0 }
        }
    }
    It 'reads <Name>' -ForEach $script:Valid {
        $c = Read-SensorChoice -Path (New-ChoiceFile $Text)
        Test-StringList $c.NotCollected | Should -BeTrue
        $c.NotCollected -join ',' | Should -BeExactly ($NotCollected -join ',')
    }
    It 'throws a readable error for <Name>' -ForEach $script:Invalid {
        $path = New-ChoiceFile $Text
        { Read-SensorChoice -Path $path } | Should -Throw "The sensor choices in $path cannot be used: *"
    }
    It 'a path that cannot be read is an error, never nothing off' {
        { Read-SensorChoice -Path $Dir } | Should -Throw '*cannot be used*'      # a folder
    }
    It 'reads a file with a BOM' {
        $path = Join-Path $Dir 'bom.json'
        [IO.File]::WriteAllText($path, '{"schemaVersion":1,"notCollected":["a"],"hiddenSensors":[],"hiddenPanels":[]}', (New-Object Text.UTF8Encoding $true))
        (Read-SensorChoice -Path $path).NotCollected | Should -BeExactly 'a'
    }
    It 'refuses a file over 32 MiB without reading it' {
        $path = Join-Path $Dir 'huge.json'
        $s = [IO.File]::Create($path); $s.SetLength(32MB + 1); $s.Dispose()
        { Read-SensorChoice -Path $path } | Should -Throw '*larger than 32 MiB*'
        Remove-Item -LiteralPath $path
    }
    It 'writes UTF-8 without a BOM, LF line ends and [] for an empty list' {
        $path = Join-Path $Dir 'empty.json'
        Write-SensorChoice -Path $path -Choice (New-SensorChoice)
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[0] | Should -Be ([byte][char]'{')
        $Utf8.GetString($bytes) | Should -BeExactly "{`n  `"schemaVersion`": 1,`n  `"notCollected`": [],`n  `"hiddenSensors`": [],`n  `"hiddenPanels`": []`n}`n"
    }
    It 'writes a single entry as a list, sorted, and replaces the file leaving nothing behind' {
        $folder = Join-Path $Dir 'data'
        $path = Join-Path $folder 'sensor-choices.json'
        Write-SensorChoice -Path $path -Choice (New-SensorChoice -NotCollected 'old')
        # By hand: written sorted and once each, however the object came to be.
        Write-SensorChoice -Path $path -Choice ([pscustomobject]@{ NotCollected = @('b', 'a', 'b'); HiddenSensors = @('s'); HiddenPanels = $null })
        [IO.File]::ReadAllText($path) | Should -BeExactly "{`n  `"schemaVersion`": 1,`n  `"notCollected`": [`n    `"a`",`n    `"b`"`n  ],`n  `"hiddenSensors`": [`n    `"s`"`n  ],`n  `"hiddenPanels`": []`n}`n"
        @(Get-ChildItem -LiteralPath $folder -Force).Name | Should -Be 'sensor-choices.json'
    }
    It 'reads back exactly what it wrote: quotes, backslashes, non-ASCII and every reading id of the fixture' {
        $fixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\sensor-choices.json')) | ConvertFrom-Json
        $ids = [string[]]@($fixture.readings.id) + @('2026-01-01T00:00:00Z', 'a\"b\', ([string][char]0x00fc))
        $choice = New-SensorChoice -NotCollected $ids -HiddenSensors $ids -HiddenPanels 'device|drive|drive[a]|celsius'
        $path = Join-Path $Dir 'round.json'
        Write-SensorChoice -Path $path -Choice $choice
        $read = Read-SensorChoice -Path $path
        $read.NotCollected -join "`n" | Should -BeExactly ($choice.NotCollected -join "`n")
        $read.HiddenPanels | Should -BeExactly 'device|drive|drive[a]|celsius'
    }
    It 'reads back the largest lists (more than the 2 MB Windows PowerShell serialises)' {
        $ids = [string[]](1..5000 | ForEach-Object { "$_".PadRight(512, 'x') })
        $path = Join-Path $Dir 'large.json'
        Write-SensorChoice -Path $path -Choice (New-SensorChoice -NotCollected $ids)
        (Read-SensorChoice -Path $path).NotCollected.Length | Should -Be 5000
    }
    It 'writes nothing when the choices are invalid or are not choices' {
        $path = Join-Path $Dir 'kept.json'
        Write-SensorChoice -Path $path -Choice (New-SensorChoice -NotCollected 'kept')
        { Write-SensorChoice -Path $path -Choice ([pscustomobject]@{ NotCollected = @("a`nb"); HiddenSensors = @(); HiddenPanels = @() }) } | Should -Throw '*control character*'
        { Write-SensorChoice -Path $path -Choice ([pscustomobject]@{ Excluded = @('a') }) } | Should -Throw '*no NotCollected*'
        (Read-SensorChoice -Path $path).NotCollected | Should -BeExactly 'kept'
    }
}

Describe 'Get-SensorChoiceId' {
    It 'gives <Key> the id the collector gives it' -ForEach $script:Readings {
        Get-SensorChoiceId -Reading $Reading | Should -BeExactly $Reading.id
    }
    It 'names a kind of game reading (ProcessReadings, which has no key) as the collector names every game''s' {
        $fixture = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\sensor-choices.json')) | ConvertFrom-Json
        foreach ($r in $fixture.processReadings) { Get-SensorChoiceId -Reading $r | Should -BeExactly $r.id }
    }
    It 'is the metricKey of every reading of a profile as SensorProfile reads it' {
        Import-Module (Join-Path $Repo 'src\scripts\SensorProfile.psm1') -Force
        $readings = (Read-SensorProfile -Path (Join-Path $Repo 'examples\sensor-profile-lhm.json')).Readings
        $readings.Count | Should -BeGreaterThan 100
        @($readings | Where-Object { (Get-SensorChoiceId -Reading $_) -cne $_.metricKey }).Count | Should -Be 0
    }
    It 'refuses what is not a reading' {
        { Get-SensorChoiceId -Reading ([pscustomobject]@{ sensor = 'cpu' }) } | Should -Throw '*no metricKey*'
    }
}
