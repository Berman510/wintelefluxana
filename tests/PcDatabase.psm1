# Which PC is this (docs/data-model.md), against a real InfluxDB: used by Invoke-Integration.ps1 for 1.x, 2.x and 3.x. Made-up data only.
Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Influx.psm1')
Import-Module (Join-Path $PSScriptRoot '..\src\scripts\PcIdentity.psm1')

function Test-PcDatabase {
    <#
    Registers made-up PCs in an empty database and reads them back the way setup does. -Connection: as Connect-WtfInflux gives it, with the
    empty database. Throws what is wrong; returns a short text.
    #>
    param([Parameter(Mandatory)]$Connection)
    $assert = { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
    $reader = New-PcReader -Url $Connection.Url -Database $Connection.Database -Headers $Connection.Headers
    $writer = { param([string[]]$Lines) Write-WtfPoint -Connection $Connection -Lines ($Lines -join "`n") }.GetNewClosure()
    $major = $Connection.Major
    $now = [DateTime]::UtcNow
    $uuid = @{ SystemUuid = '4C4C4544-0051-3610-8052-B4C04F4D3132' }; $text = Get-PcHardwareText @uuid

    if ($major -ne 3) {      # InfluxDB 3 makes a database with its first point
        $empty = Read-PcDatabase -Reader $reader -Major $major
        & $assert $empty.readable "an empty database: $($empty.problem)"
        & $assert (-not $empty.registrations.Count -and -not $empty.names.Count -and -not $empty.keys.Key) 'an empty database knows something'
    }
    # Two installs that make the key at the same moment: the second starts from "none" too.
    $none = { param([string]$Query) if ($Query -match 'wtf_pc_key') { [pscustomobject]@{ } } else { & $reader $Query } }.GetNewClosure()
    $first = Initialize-PcKey -Reader $none -Writer $writer -Major $major -HostName 'IT-FIRST-PC' -WaitMilliseconds 0
    $second = Initialize-PcKey -Reader $none -Writer $writer -Major $major -HostName 'IT-SECOND-PC' -WaitMilliseconds 0
    $both = Initialize-PcKey -Reader $reader -Writer $writer -Major $major -HostName 'IT-THIRD-PC' -WaitMilliseconds 0
    & $assert ($first.Key -cne $second.Key -and $both.Key -ceq $first.Key -and $both.All.Count -eq 2) 'two keys: the first one made is not the one chosen'

    # A PC registered with the later key, a renamed one, and data from before registrations.
    $id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'
    $mark = Get-PcHardwareMark -Key $second.Key -Text $text
    & $writer @(ConvertTo-PcRegistrationLine -Id $id -SystemName 'IT-OLD-NAME' -Version '2.2.0' -HostName 'IT-OLD-NAME' -Timestamp $now.AddDays(-5))
    & $writer @(ConvertTo-PcRegistrationLine -Id $id -SystemName 'IT-OLD-NAME' -Hardware $mark -Model 'AMD Ryzen 7 9800X3D; NVIDIA GeForce RTX 5090' -Version '2.2.0' -Key $second.Key -KeyCreated $second.Created -HostName 'IT-DECK' -Timestamp $now.AddDays(-2))
    & $writer @(
        ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags @{ host = 'IT-DECK' } -Fields @{ readings = [long]10 } -Timestamp $now.AddDays(-2)
        ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags @{ host = 'IT-DECK'; sensor = 'cpu' } -Fields @{ value = 1.5 } -Timestamp $now.AddDays(-2)
        ConvertTo-LineProtocol -Measurement 'internal_agent' -Tags @{ host = 'IT-BEFORE-PC' } -Fields @{ metrics_gathered = [long]10 } -Timestamp $now.AddSeconds(-20)
        ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags @{ host = 'IT-BEFORE-PC'; sensorName = 'CPU [#0]: AMD Ryzen 7 9800X3D: Enhanced'; readingName = 'x' } -Fields @{ temperature = 50.0 } -Timestamp $now.AddSeconds(-20)
        ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags @{ host = 'IT-BEFORE-PC'; sensorName = 'dGPU [#0]: NVIDIA GeForce RTX 5090: Example'; readingName = 'x' } -Fields @{ temperature = 50.0 } -Timestamp $now.AddSeconds(-20))

    $db = Read-PcDatabase -Reader $reader -Major $major -SystemName 'it-before-pc' -Gpu 'NVIDIA GeForce RTX 5090'
    & $assert $db.readable "the database could not be read: $($db.problem)"
    $known = @(Get-KnownPc -Database $db -Now $now)
    $say = ($known | ForEach-Object { "$($_.Name) $($_.LastSeen)" }) -join ', '
    & $assert ((@($known | ForEach-Object Name) -join ' ') -ceq 'IT-BEFORE-PC IT-DECK IT-OLD-NAME') "the PCs it knows: $say"
    $before = $known[0]; $deck = $known[1]
    & $assert ($before.Running -and -not $before.Registered -and $before.Cpu -ceq 'AMD Ryzen 7 9800X3D' -and $before.Gpu -ceq 'NVIDIA GeForce RTX 5090') "the PC from before registrations: $($before | ConvertTo-Json -Compress)"
    & $assert ($deck.Id -ceq $id -and $deck.Hardware -ceq $mark -and $deck.Platform -ceq 'windows' -and -not $deck.Running -and $deck.Current -and -not $known[2].Current) "the registered PC: $($deck | ConvertTo-Json -Compress -Depth 4)"
    & $assert ([Math]::Abs(($deck.LastSeen - $now.AddDays(-2)).TotalSeconds) -lt 2) "last seen $($deck.LastSeen.ToString('o')), not two days before $($now.ToString('o'))"

    # After a reinstall: no ID, another PC name, the same hardware.
    $here = @{ id = $null; name = $null; systemName = 'IT-NEW-NAME'; newId = New-PcId; platform = 'windows'; hardware = @($db.keys.All | ForEach-Object { Get-PcHardwareMark -Key $_ -Text $text }); cpu = ''; gpu = '' }
    $d = Resolve-PcIdentity -Here $here -Database $db -Now $now
    & $assert ($d.action -ceq 'continue' -and $d.name -ceq 'IT-DECK' -and $d.id -ceq $id) "after a reinstall: $($d | ConvertTo-Json -Compress)"
    "$($known.Count) PCs, the reinstalled one found as $($d.name)"
}

Export-ModuleMember -Function Test-PcDatabase
