# The optional PawnIO driver (src/scripts/PawnIO.psm1): asked for, installed through WinGet, checked, recorded, removed.
# Nothing here runs winget or touches a real PawnIO: the module's own lookups are mocked.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\PawnIO.psm1') -Force
    $script:Entry = [pscustomobject]@{ DisplayName = 'PawnIO'; Version = '2.2.0.0'; InstallLocation = 'C:\Program Files\PawnIO'; Key = 'HKEY_LOCAL_MACHINE\SOFTWARE\x\PawnIO' }
}

Describe 'Offering the PawnIO driver' {
    BeforeEach {
        $script:There = $false; $script:Code = 0; $script:Installs = $true
        Mock -ModuleName PawnIO Write-Host { }
        Mock -ModuleName PawnIO Get-PawnIOUninstallEntry { if ($script:There) { $script:Entry } }
        Mock -ModuleName PawnIO Test-PawnIOWinget { $true }
        Mock -ModuleName PawnIO Get-PawnIOSignatureProblem { '' }
        Mock -ModuleName PawnIO Invoke-PawnIOWinget { if ($script:Installs) { $script:There = $true }; $script:Code }
        Mock -ModuleName PawnIO Read-TuiMenu { throw 'asked' }
    }
    It 'already installed: says and does nothing, and records nothing as ours' {
        $script:There = $true
        $r = Invoke-PawnIOOffer -CanPrompt -AllowInstall
        $r.Message | Should -Be ''; $r.Installed | Should -BeNullOrEmpty
        Should -Invoke -ModuleName PawnIO Invoke-PawnIOWinget -Times 0
    }
    It 'asks first; yes installs the official package, with its own setup window, and records the entry that appeared' {
        Mock -ModuleName PawnIO Read-TuiMenu { 0 }
        $r = Invoke-PawnIOOffer -CanPrompt
        $r.Installed.Key | Should -Be $script:Entry.Key; $r.Declined | Should -BeFalse
        Should -Invoke -ModuleName PawnIO Invoke-PawnIOWinget -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join ' ') -eq 'install --id namazso.PawnIO --exact --source winget --interactive' }
    }
    It '<answer>: nothing is installed, the install goes on, and the next upgrade does not ask again' -ForEach @(@{ answer = 'no'; pick = 1 }, @{ answer = 'Esc'; pick = $null }) {
        $script:Pick = $pick
        Mock -ModuleName PawnIO Read-TuiMenu { $script:Pick }
        $r = Invoke-PawnIOOffer -CanPrompt
        $r.Declined | Should -BeTrue; $r.Message | Should -Match '-InstallPawnIO'
        Mock -ModuleName PawnIO Read-TuiMenu { throw 'asked again' }
        (Invoke-PawnIOOffer -CanPrompt -Declined).Declined | Should -BeTrue
        Should -Invoke -ModuleName PawnIO Invoke-PawnIOWinget -Times 0
    }
    It 'without a console: only with -InstallPawnIO, also after an earlier no' {
        (Invoke-PawnIOOffer).Message | Should -Match '-InstallPawnIO'
        Should -Invoke -ModuleName PawnIO Invoke-PawnIOWinget -Times 0
        $r = Invoke-PawnIOOffer -AllowInstall -Declined
        $r.Installed | Should -Not -BeNullOrEmpty; $r.Declined | Should -BeFalse
    }
    It '-WhatIf lists it and does nothing' {
        $r = Invoke-PawnIOOffer -CanPrompt -AllowInstall -Plan
        $r.Planned | Should -Match 'PawnIO'
        (Invoke-PawnIOOffer -Plan).Planned | Should -Match 'PawnIO'
        $no = Invoke-PawnIOOffer -Plan -Declined
        $no.Planned | Should -Be '' -Because 'after a no it is not installed'; $no.Message | Should -Match '-InstallPawnIO'
        Should -Invoke -ModuleName PawnIO Invoke-PawnIOWinget -Times 0
    }
    It 'a failed or cancelled install, or no WinGet, is told and does not throw: the driver is optional' {
        $script:Installs = $false; $script:Code = -1978335212
        $r = Invoke-PawnIOOffer -AllowInstall
        $r.Message | Should -Match 'was not installed .*The install goes on'; $r.Installed | Should -BeNullOrEmpty
        Mock -ModuleName PawnIO Invoke-PawnIOWinget { throw 'winget broke' }
        (Invoke-PawnIOOffer -AllowInstall).Message | Should -Match 'winget broke.*The install goes on'
        Mock -ModuleName PawnIO Test-PawnIOWinget { $false }
        (Invoke-PawnIOOffer -AllowInstall).Message | Should -Match 'WinGet .*not available'
    }
    It 'a restart that Windows asks for is said' {
        $script:Code = 3010
        (Invoke-PawnIOOffer -AllowInstall).Message | Should -Match 'restart before it works.*rescan-hardware'
    }
    It 'warns when what was installed does not carry the author''s signature' {
        Mock -ModuleName PawnIO Get-PawnIOSignatureProblem { 'x.dll is not validly signed by namazso.eu' }
        $r = Invoke-PawnIOOffer -AllowInstall
        $r.Message | Should -Match 'not validly signed'
        $r.Installed.Key | Should -Be $script:Entry.Key -Because 'the installer put it there, so the uninstaller can offer to remove it'
    }
}

Describe 'Removing the programs the installer added (uninstall.ps1)' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        Import-Module (Join-Path $script:Repo 'src\scripts\HWiNFO.Setup.psm1') -Force
        Import-Module (Join-Path $script:Repo 'src\scripts\Uninstall.psm1') -Force
        # The uninstaller's own functions, without running the uninstaller.
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo 'src\uninstall.ps1'), [ref]$null, [ref]$null)
        foreach ($n in 'Get-Component', 'Remove-AddedProgram') {
            . ([scriptblock]::Create($ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }.GetNewClosure(), $true).Extent.Text))
        }
        function Info([string]$m) { $script:Said.Add($m) }
        function Invoke-Removal {
            [CmdletBinding(SupportsShouldProcess)] param([hashtable]$choice)
            $components = foreach ($p in $script:Programs.GetEnumerator()) { [pscustomobject]@{ Id = $p.Key; Hwinfo = $p.Value; Folders = @() } }
            $KeepFiles = $false; $keptPath = 'kept.json'
            $null = $components, $KeepFiles, $keptPath, $choice, $WhatIfPreference       # read by the function, through its caller's scope
            Remove-AddedProgram 'C:\pf' $TestDrive '2.0.0'
        }
    }
    BeforeEach {
        $script:Said = New-Object Collections.Generic.List[string]; $script:Written = $null
        $script:Programs = [ordered]@{
            hwinfo = [pscustomobject]@{ id = 'REALiX.HWiNFO'; key = 'K\H'; installLocation = 'C:\H'; version = '8' }
            pawnio = [pscustomobject]@{ id = 'namazso.PawnIO'; key = 'K\P'; installLocation = 'C:\P'; version = '2' } }
        $script:Left = @('hwinfo', 'pawnio')
        $entry = { param($id) if ($id -in $script:Left) { $p = $script:Programs[$id]; [pscustomobject]@{ Key = $p.key; InstallLocation = $p.installLocation; Version = $p.version } } }
        $script:EntryOf = $entry
        Mock Get-HwinfoUninstallEntry { & $script:EntryOf 'hwinfo' }
        Mock Get-PawnIOUninstallEntry { & $script:EntryOf 'pawnio' }
        Mock Uninstall-HwinfoPackage { $script:Left = @($script:Left | Where-Object { $_ -ne 'hwinfo' }); [pscustomobject]@{ Ok = $true; Message = 'gone' } }
        Mock Uninstall-PawnIOPackage { $script:Left = @($script:Left | Where-Object { $_ -ne 'pawnio' }); [pscustomobject]@{ Ok = $true; Message = 'gone' } }
        Mock Write-RestrictedFile { $script:Written = $Content | ConvertFrom-Json }
        Mock Write-Host { }
    }
    It 'removes neither unless it was chosen, and only the chosen one' {
        Invoke-Removal @{ hwinfo = 'keep'; pawnio = 'keep' } | Should -BeTrue
        Should -Invoke Uninstall-HwinfoPackage -Times 0; Should -Invoke Uninstall-PawnIOPackage -Times 0
        Invoke-Removal @{ hwinfo = 'keep'; pawnio = 'remove' } | Should -BeTrue
        Should -Invoke Uninstall-HwinfoPackage -Times 0; Should -Invoke Uninstall-PawnIOPackage -Times 1 -Exactly
        $script:Written | Should -BeNullOrEmpty
    }
    It '-WhatIf removes nothing' {
        Invoke-Removal @{ hwinfo = 'remove'; pawnio = 'remove' } -WhatIf | Should -BeTrue
        Should -Invoke Uninstall-HwinfoPackage -Times 0; Should -Invoke Uninstall-PawnIOPackage -Times 0
    }
    It 'both failed: the run fails, and one record names both for a later try' {
        Mock Uninstall-HwinfoPackage { [pscustomobject]@{ Ok = $false; Message = 'cancelled' } }
        Mock Uninstall-PawnIOPackage { [pscustomobject]@{ Ok = $true; Message = 'says it is gone, but its entry is still there' } }
        Invoke-Removal @{ hwinfo = 'remove'; pawnio = 'remove' } | Should -BeFalse
        $script:Written.hwinfo.id | Should -Be 'REALiX.HWiNFO'; $script:Written.pawnio.id | Should -Be 'namazso.PawnIO'
        @($script:Written.kept) | Should -Be @('hwinfo', 'pawnio')
        ($script:Said -join ' ') | Should -Match '-RemoveHWiNFO.*-RemovePawnIO'
    }
}

Describe 'PawnIO''s signature and entry' {
    It 'refuses a missing folder, a missing library, an unsigned one, and one signed by somebody else' {
        Get-PawnIOSignatureProblem -InstallLocation '' | Should -Match 'not recorded'
        $d = Join-Path $TestDrive 'pawn'; [void][IO.Directory]::CreateDirectory($d)
        Get-PawnIOSignatureProblem -InstallLocation $d | Should -Match 'is missing'
        [IO.File]::WriteAllText((Join-Path $d 'PawnIOLib.dll'), 'x')
        Get-PawnIOSignatureProblem -InstallLocation $d | Should -Match 'not validly signed'
        $other = Get-ChildItem $PSHOME -Filter '*.exe' | Where-Object { (Get-AuthenticodeSignature $_.FullName).Status -eq 'Valid' } | Select-Object -First 1
        $other | Should -Not -BeNullOrEmpty
        Copy-Item -LiteralPath $other.FullName -Destination (Join-Path $d 'PawnIOLib.dll') -Force
        Get-PawnIOSignatureProblem -InstallLocation $d | Should -Match 'not validly signed by namazso\.eu'
    }
    It 'reads the entry from the registry; none is not an error' {
        $k = 'HKCU:\Software\wtf-test-' + [guid]::NewGuid().ToString('N')
        @(Get-PawnIOUninstallEntry -Keys $k) | Should -HaveCount 0
        New-Item -Path $k | Out-Null
        try {
            Set-ItemProperty $k DisplayVersion '2.2.0.0'; Set-ItemProperty $k InstallLocation 'C:\P'
            $e = Get-PawnIOUninstallEntry -Keys $k
            $e.Version | Should -Be '2.2.0.0'; $e.InstallLocation | Should -Be 'C:\P'; $e.Key | Should -Match '^HKEY_CURRENT_USER\\'
        } finally { Remove-Item $k }
    }
}

Describe 'Which winget.exe runs elevated (Get-WingetPath)' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        $script:Apps = Join-Path $TestDrive 'WindowsApps'
        $script:Signed = Get-ChildItem $env:SystemRoot\System32\WindowsPowerShell\v1.0 -Filter 'powershell.exe'
        function New-AppInstaller([string]$Name, [string]$Version = '1.30.0.0', [string]$Family = 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe', [string]$Root = $script:Apps, [switch]$Planted) {
            $dir = Join-Path $Root $Name; [void][IO.Directory]::CreateDirectory($dir); $exe = Join-Path $dir 'winget.exe'
            if ($Planted) { [IO.File]::WriteAllText($exe, 'not signed') } else { Copy-Item -LiteralPath $script:Signed.FullName -Destination $exe -Force }
            [pscustomobject]@{ PackageFamilyName = $Family; Version = $Version; InstallLocation = $dir }
        }
        Mock -ModuleName Wtf.Common Get-AuthenticodeSignature {
            $bad = [IO.File]::ReadAllBytes($LiteralPath).Length -lt 100
            [pscustomobject]@{ Status = $(if ($bad) { 'NotSigned' } else { 'Valid' }); SignerCertificate = [pscustomobject]@{ Subject = $script:Subject } }
        }
    }
    BeforeEach { $script:Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond' }
    It 'the newest App Installer''s own, in WindowsApps' {
        $new = New-AppInstaller 'b' '1.30.0.0'
        Get-WingetPath -Package (New-AppInstaller 'a' '1.9.0.0'), $new -AppsRoot $Apps | Should -Be (Join-Path $new.InstallLocation 'winget.exe')
    }
    It 'not one outside WindowsApps, of another publisher, unsigned, or signed by somebody else' {
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'x' -Root (Join-Path $TestDrive 'user')) | Should -BeNullOrEmpty
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'y' -Family 'Microsoft.DesktopAppInstaller_abcdefghjkmnp') | Should -BeNullOrEmpty
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'z' -Planted) | Should -BeNullOrEmpty
        $script:Subject = 'CN=Somebody, O=Not Microsoft Corporation'
        Get-WingetPath -AppsRoot $Apps -Package (New-AppInstaller 'w') | Should -BeNullOrEmpty
    }
    It 'without App Installer: none, and running it fails instead of trying PATH' {
        Get-WingetPath -Package @() -AppsRoot $Apps | Should -BeNullOrEmpty
        Mock -ModuleName Wtf.Common Get-WingetPath { $null }
        { Invoke-Winget -Arguments 'list' } | Should -Throw '*not available*'
    }
    It 'no script starts winget by its bare name, which PATH would resolve' {
        $hits = foreach ($f in Get-ChildItem (Join-Path $script:Repo 'src') -Recurse -Include *.ps1, *.psm1) {
            $ast = [Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and ("$($n.GetCommandName())" -match '^winget(\.exe)?$' -or $n.Extent.Text -match '^(Get-Command|gcm|Start-Process)\b.*\bwinget') }, $true) | ForEach-Object { "$($f.Name):$($_.Extent.StartLineNumber)" }
        }
        @($hits) | Should -HaveCount 0
    }
}
