# The filter that closes the port InfluxDB uses for backup and restore (src/scripts/PortFilter.psm1). Nothing here changes a
# filter: what it does to connections is proved on a CI machine only (Invoke-LocalStackTest.ps1). Here: that the compiled
# structures have the sizes Windows uses, what is asked for, and that the command in the docs names the same objects.
BeforeAll {
    $script:Repo = Split-Path $PSScriptRoot -Parent
    $script:Source = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\scripts\PortFilter.psm1'))
    Import-Module (Join-Path $script:Repo 'src\scripts\PortFilter.psm1') -Force
    $null = InModuleScope PortFilter { Initialize-PortFilter }
    $script:Type = 'Wtf.PortFilter' -as [type]
    $script:Keys = foreach ($n in 'connect', 'accept', 'subLayer', 'provider') { "$($script:Type.GetField($n, [Reflection.BindingFlags]'NonPublic, Static').GetValue($null))" }
}

Describe 'The filter that closes a port (PortFilter.psm1)' {
    It '<Name> has the size it has in the Windows headers' -ForEach @(
        # x64 and ARM64, x86: fwpmtypes.h
        @{ Name = 'Filter'; Size = 200, 152 }, @{ Name = 'Condition'; Size = 40, 28 }, @{ Name = 'SubLayer'; Size = 72, 44 }, @{ Name = 'Provider'; Size = 64, 40 }
    ) {
        [Runtime.InteropServices.Marshal]::SizeOf([type]$script:Type.GetNestedType($Name, 'NonPublic')) | Should -Be $Size[[int]([IntPtr]::Size -eq 4)]
    }
    It 'has four objects, with GUIDs of their own' { $script:Keys | Should -HaveCount 4; @($script:Keys | Select-Object -Unique) | Should -HaveCount 4 }
    It 'never deletes what it does not name by these GUIDs, and changes nothing outside a transaction' {
        @([regex]::Matches($script:Source, 'Fwpm\w*Delete\w*\(engine, ref (\w+)\)') | ForEach-Object { $_.Groups[1].Value }) | Should -Be @('connect', 'accept', 'subLayer', 'provider')
        $script:Source | Should -Not -Match 'DeleteById|SecurityInfo|EngineSetOption'
        @([regex]::Matches($script:Source, 'Check\(FwpmTransactionBegin0')) | Should -HaveCount 2
    }
    It 'refuses a port that is none' { { Set-PortFilter -Port 0 } | Should -Throw; { Set-PortFilter -Port 65536 } | Should -Throw }
    It 'says whether a program answers on a port' {
        $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0; $l.Start(); $port = $l.LocalEndpoint.Port
        try { Test-LocalPort -Port $port | Should -BeTrue } finally { $l.Stop() }
        Test-LocalPort -Port $port | Should -BeFalse
    }
}

Describe 'The command that removes it without WTFA''s folder (docs/troubleshooting.md)' {
    BeforeAll {
        $script:Command = [regex]::Match([IO.File]::ReadAllText((Join-Path $script:Repo 'docs\troubleshooting.md')), '(?s)## The port of InfluxDB that setup closes.*?```powershell\r?\n(.*?)```').Groups[1].Value
    }
    It 'is PowerShell, and names the same objects in the order they can be deleted in' {
        $script:Command | Should -Match 'FwpmEngineOpen0'
        $errors = $null; $null = [Management.Automation.Language.Parser]::ParseInput($script:Command, [ref]$null, [ref]$errors); $errors | Should -BeNullOrEmpty
        @([regex]::Matches($script:Command, '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}') | ForEach-Object Value) | Should -Be $script:Keys
    }
}
