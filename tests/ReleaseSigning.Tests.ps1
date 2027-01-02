# The signed release (docs/development.md#releases): the shape of the workflows that sign and publish, and every check on a
# signed file (tools/SignedMsi.psm1). Nothing here uses the network, the project's signing identity or a real GitHub: files
# are signed with a certificate made for the test, which no certificate store ever holds, so Windows trusts none of them.
# No package is installed and no setup script is run.
BeforeDiscovery {
    $wf = Join-Path (Split-Path -Parent $PSScriptRoot) '.github\workflows'
    $script:Workflows = @(Get-ChildItem $wf -File | Where-Object Extension -in '.yml', '.yaml' | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    # As in Msi.Tests.ps1: CI must run these, there a missing tool fails instead of skipping.
    $script:CanBuild = $env:GITHUB_ACTIONS -eq 'true' -or [bool](Get-Command dotnet -ErrorAction SilentlyContinue)
    $script:HasPwsh = $env:GITHUB_ACTIONS -eq 'true' -or [bool](Get-Command pwsh -ErrorAction SilentlyContinue)
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'tools\Release.psm1') -Force
    Import-Module (Join-Path $script:Repo 'tools\Msi.psm1') -Force
    Import-Module (Join-Path $script:Repo 'tools\SignedMsi.psm1') -Force
    $script:Utf8 = New-Object Text.UTF8Encoding $false
    $script:Folders = New-Object System.Collections.Generic.List[string]
    function New-Folder([string]$Name) { $d = New-TestDirectory $Name; $script:Folders.Add($d); $d }
    $script:Text = @{}
    foreach ($n in 'release', 'signed-msi', 'signing-pilot') { $script:Text[$n] = [IO.File]::ReadAllText((Join-Path $script:Repo ".github\workflows\$n.yml")).Replace("`r`n", "`n") }

    function ConvertFrom-WorkflowText([string]$Text) {
        <#
        The block-style YAML the workflows use, flattened to an ordered list of @{ Path; Value }:
        'jobs.sign.permissions.id-token' = 'write', 'jobs.sign.steps[0].uses' = 'owner/repo@sha'. Block scalars
        (run: |) keep their text. Windows PowerShell has no YAML parser; a construct this one does not know
        (tabs, anchors, a quoted or odd key, a multi-line plain value) throws, so it cannot hide anything.
        #>
        $out = New-Object System.Collections.Generic.List[object]
        $stack = New-Object System.Collections.Generic.List[object]       # @{ Indent; Path; Item }
        $lines = $Text.Replace("`r`n", "`n").Split("`n"); $n = 0
        while ($n -lt $lines.Count) {
            $line = $lines[$n]; $n++
            if ($line -match '^\s*(#.*)?$') { continue }
            if ($line -match "`t" -or $line -notmatch '^( *)(- )?(.*)$') { throw "line ${n}: not understood: $line" }
            $indent = $Matches[1].Length; $dash = [bool]$Matches[2]; $body = $Matches[3]
            while ($stack.Count -and ($stack[$stack.Count - 1].Indent -gt $indent -or ($stack[$stack.Count - 1].Indent -eq $indent -and -not ($dash -and -not $stack[$stack.Count - 1].Dash)))) { $stack.RemoveAt($stack.Count - 1) }
            $parent = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
            $base = if ($parent) { $parent.Path } else { '' }
            if ($dash) {
                if (-not $parent) { throw "line ${n}: a list outside a key" }
                $base = "$base[$($parent.Next)]"; $parent.Next++
                $stack.Add(@{ Indent = $indent; Path = $base; Next = 0; Dash = $true })
                $indent += 2
                if ($body -notmatch '^[A-Za-z0-9_-]+:( |$)') { $out.Add([pscustomobject]@{ Path = $base; Value = ($body -replace '\s+#.*$', '').Trim("'", '"') }); continue }
            }
            if ($body -notmatch '^([A-Za-z0-9_-]+):(?: +(.*))?$') { throw "line ${n}: not understood: $line" }
            $path = $(if ($base) { "$base." }) + $Matches[1]; $value = "$($Matches[2])"
            if ($value -match '^[|>][+-]?\s*$') {
                $block = @()
                while ($n -lt $lines.Count -and ($lines[$n] -match '^\s*$' -or $lines[$n] -match "^ {$($indent + 1),}")) { $block += $lines[$n].Trim(); $n++ }
                $out.Add([pscustomobject]@{ Path = $path; Value = ($block -join "`n").Trim() }); continue
            }
            if ($value -match '^[&*!]') { throw "line ${n}: YAML anchors and tags are not understood" }
            if ($value -notmatch '^[''"]') { $value = ($value -replace '(^|\s+)#.*$', '').Trim() }
            $out.Add([pscustomobject]@{ Path = $path; Value = $value })
            $stack.Add(@{ Indent = $indent; Path = $path; Next = 0; Dash = $false })
        }
        , $out.ToArray()
    }
    function Get-Value($Yaml, [string]$Path) { $h = @($Yaml | Where-Object { $_.Path -ceq $Path }); if ($h.Count -eq 1) { $h[0].Value } elseif ($h.Count) { throw "$Path is given twice" } }
    function Get-Child($Yaml, [string]$Path) {
        # The keys right below a path, in order ('' = the top level).
        $prefix = if ($Path) { "$Path." } else { '' }
        @($Yaml | Where-Object { $_.Path.StartsWith($prefix, [StringComparison]::Ordinal) -and $_.Path.Substring($prefix.Length) -match '^[A-Za-z0-9_-]+$' } | ForEach-Object { $_.Path.Substring($prefix.Length) })
    }

    function Get-Under($Yaml, [string]$Path) { @($Yaml | Where-Object { $_.Path.StartsWith("$Path.", [StringComparison]::Ordinal) } | ForEach-Object { "$($_.Path.Substring($Path.Length + 1))=$($_.Value)" }) }
    function Get-StepUse($Yaml, [string]$Job) { @($Yaml | Where-Object { $_.Path -match "^jobs\.$Job\.steps\[\d+\]\.(uses|run)$" } | ForEach-Object { if ($_.Path -like '*.run') { 'run' } else { ($_.Value -split '@')[0] } }) }
    function Compare-Design($Problems, [string]$What, $Got, $Want) { if ((@($Got) -join ' | ') -cne (@($Want) -join ' | ')) { $Problems.Add("$What is '$(@($Got) -join ' | ')', not '$(@($Want) -join ' | ')'") } }
    function Get-CommonProblem($Yaml) {
        # What no job of the three workflows may have.
        foreach ($x in $Yaml) {
            if ($x.Path -match '\.(continue-on-error|container|services|strategy|defaults|secrets)$') { "$($x.Path) is not part of the design" }
            if ($x.Value -match 'secrets\.|GITHUB_TOKEN|write-all') { "$($x.Path) uses a stored secret or a wide token" }
            if ($x.Path -match '\.run$' -and $x.Value.Contains('${{')) { "$($x.Path) puts an expression into a script (pass it through env)" }
            if ($x.Path -match '\.uses$' -and $x.Value -like 'actions/checkout@*') {
                $step = $x.Path -replace '\.uses$', ''
                if ((Get-Value $Yaml "$step.with.persist-credentials") -cne 'false') { "$step keeps the token in the checkout" }
            }
        }
    }

    function Get-SignedMsiWorkflowProblem([string]$Text) {
        <# Every way the text departs from the reviewed design of signed-msi.yml; none = as designed. #>
        try { $y = ConvertFrom-WorkflowText $Text } catch { return "unreadable: $_" }
        $p = New-Object System.Collections.Generic.List[string]
        Compare-Design $p 'top level' (Get-Child $y '') @('name', 'on', 'permissions', 'jobs')
        Compare-Design $p 'trigger' (@(Get-Child $y 'on') + "$(Get-Value $y 'on')") @('workflow_call', '')
        Compare-Design $p 'default permissions' (@(Get-Value $y 'permissions') + @(Get-Child $y 'permissions')) '{}'
        Compare-Design $p 'jobs' (Get-Child $y 'jobs') @('sign-scripts', 'build', 'sign-msi', 'verify')
        $want = @{ 'sign-scripts' = 'id-token=write'; build = 'contents=read'; 'sign-msi' = 'id-token=write'; verify = 'contents=read' }
        foreach ($j in $want.Keys) { Compare-Design $p "$j permissions" (@(Get-Value $y "jobs.$j.permissions" | Where-Object { $_ }) + @(Get-Under $y "jobs.$j.permissions")) $want[$j] }
        Compare-Design $p 'environments' @($y | Where-Object { $_.Path -match '^jobs\.[^.]+\.environment' } | ForEach-Object { "$($_.Path)=$($_.Value)" }) @('jobs.sign-scripts.environment=release-signing', 'jobs.sign-msi.environment=release-signing')
        Compare-Design $p 'order' @(foreach ($j in 'sign-scripts', 'build', 'sign-msi', 'verify') { "$j<$(Get-Value $y "jobs.$j.needs")" }) @('sign-scripts<', 'build<sign-scripts', 'sign-msi<build', 'verify<[sign-scripts, build, sign-msi]')
        Compare-Design $p 'conditions' @(foreach ($j in 'sign-scripts', 'build', 'sign-msi', 'verify') { "$j=$(Get-Value $y "jobs.$j.if")" }) @("sign-scripts=github.ref == 'refs/heads/master'", 'build=', "sign-msi=github.ref == 'refs/heads/master'", 'verify=')
        Compare-Design $p 'step conditions' @($y | Where-Object { $_.Path -match '\.steps\[\d+\]\.if$' } | ForEach-Object Path) @()
        foreach ($x in @(Get-CommonProblem $y)) { $p.Add($x) }

        foreach ($s in @(
            @{ Job = 'sign-scripts'; From = 'unsigned-scripts'; To = 'signed-scripts'; Expected = '${{ inputs.scripts-sha256 }}'; Pattern = "'[A-Za-z0-9._/-]+\.(ps1|psm1|psd1)|app/wintelefluxana\.exe|collector/Wtf\.Collector\.exe'"
               What = @('files-folder-filter=ps1,psm1,psd1,exe', 'files-folder-recurse=true'); Description = @('description=wintelefluxana', 'description-url=https://github.com/Berman510/wintelefluxana', 'timeout=900') }
            @{ Job = 'sign-msi'; From = 'unsigned-msi'; To = 'signed-msi'; Expected = '${{ needs.build.outputs.msi-sha256 }}'; Pattern = "'wintelefluxana-[0-9]+\.[0-9]+\.[0-9]+\.msi'"
               What = @('files-folder-filter=msi'); Description = @('description=wintelefluxana setup', 'description-url=https://github.com/Berman510/wintelefluxana') })) {
            $j = "jobs.$($s.Job)"
            Compare-Design $p "$($s.Job) steps" (Get-StepUse $y $s.Job) @('actions/download-artifact', 'run', 'azure/login', 'azure/artifact-signing-action', 'run', 'actions/upload-artifact')
            Compare-Design $p "$($s.Job) input" (Get-Under $y "$j.steps[0].with") @("name=$($s.From)", 'path=signing')
            Compare-Design $p "$($s.Job) check" (Get-Under $y "$j.steps[1].env") @("EXPECTED=$($s.Expected)", "PATTERN=$($s.Pattern)")
            Compare-Design $p "$($s.Job) signing inputs" (Get-Under $y "$j.steps[3].with") (@('endpoint=https://wus2.codesigning.azure.net/', 'signing-account-name=wtfa', 'certificate-profile-name=wtfa-public'
                'files-folder=${{ github.workspace }}\signing\files') + $s.What + @('file-digest=SHA256', 'timestamp-rfc3161=http://timestamp.acs.microsoft.com', 'timestamp-digest=SHA256') + $s.Description +
                @('exclude-environment-credential=true', 'cache-dependencies=false'))
            Compare-Design $p "$($s.Job) result" (Get-Under $y "$j.steps[5].with") @("name=$($s.To)", 'path=signing', 'if-no-files-found=error')
            foreach ($r in 1, 4) {
                $run = "$(Get-Value $y "$j.steps[$r].run")"
                if ($run -match '(?i)\btools\b|\bsrc\b|\btests\b|&|dotnet|\bgit\b|\bgh\b|\bnpm\b|\baz\b|Invoke-|Import-|Start-|https?:') { $p.Add("$($s.Job) runs more than a hash check: $($Matches[0])") }
                Compare-Design $p "$($s.Job) step $r" $run "$(Get-Value $y "jobs.sign-scripts.steps[$r].run")"
            }
            $check = "$(Get-Value $y "$j.steps[1].run")"
            foreach ($need in "if (`$env:EXPECTED -cnotmatch '^[0-9a-f]{64}`$') { throw", 'if ($list -cne $env:EXPECTED) { throw', 'if (-not $want.Count -or $files.Count -ne $want.Count) { throw',
                'if ($hash -cne $want[$name]) { throw', '($env:PATTERN)$") { throw', 'Get-ChildItem $root -Recurse -File -Force') { if (-not $check.Contains($need)) { $p.Add("the check before signing lacks: $need") } }
        }
        # The identity's ids only where a signing job logs in.
        foreach ($x in $y) { if ($x.Value -match 'vars\.' -and $x.Path -notmatch '^jobs\.sign-(scripts|msi)\.steps\[2\]\.with\.') { $p.Add("$($x.Path) uses a repository variable") } }
        # The results, the package and the release's files, are kept only by the last job, right after its check.
        $v = @($y | Where-Object { $_.Path -match '^jobs\.verify\.steps\[\d+\]\.(uses|run)$' } | ForEach-Object Value)
        if ($v.Count -lt 3 -or $v[-1] -notlike 'actions/upload-artifact@*' -or $v[-2] -notlike 'actions/upload-artifact@*' -or -not $v[-3].StartsWith('.\tools\Complete-SignedMsi.ps1 ')) { $p.Add('the results are not kept right after Complete-SignedMsi.ps1') }
        Compare-Design $p 'results' @($y | Where-Object { $_.Path -match '^jobs\.verify\.steps\[\d+\]\.with\.path$' } | Select-Object -Last 2 | ForEach-Object Value) @('handoff/verified', 'handoff/release')
        foreach ($x in @($y | Where-Object { $_.Path -match '\.with\.name$' -and $_.Value -match '^(verified-msi|release-files)' -and $_.Path -notlike 'jobs.verify.*' })) { $p.Add("$($x.Path): only the verify job makes the results") }
        # The programs are checked against the commit the release is made from.
        foreach ($j in 'build', 'verify') { if (-not @($y | Where-Object { $_.Path -match "^jobs\.$j\.steps\[\d+\]\.run$" -and $_.Value.Contains(' -Sha $env:SHA ') }).Count) { $p.Add("the $j job does not check the commit of the programs") } }
        Compare-Design $p 'commit' @($y | Where-Object { $_.Path -match '\.env\.SHA$' } | ForEach-Object Value) @('${{ inputs.sha }}', '${{ inputs.sha }}')
        if ($Text -match 'gh release|action-gh-release|Publish-Release|gh api|attest') { $p.Add('it can publish') }
        $p.ToArray()
    }

    function Get-ReleaseWorkflowProblem([string]$Text) {
        <# The same for release.yml: who can sign, who can publish, and when. #>
        try { $y = ConvertFrom-WorkflowText $Text } catch { return "unreadable: $_" }
        $p = New-Object System.Collections.Generic.List[string]
        Compare-Design $p 'triggers' (Get-Child $y 'on') @('push', 'workflow_run', 'workflow_dispatch')
        Compare-Design $p 'default permissions' (Get-Under $y 'permissions') 'contents=read'
        Compare-Design $p 'jobs' (Get-Child $y 'jobs') @('prepare', 'msi', 'publish')
        Compare-Design $p 'prepare permissions' (Get-Under $y 'jobs.prepare.permissions') @('contents=write', 'actions=read')
        Compare-Design $p 'msi permissions' (Get-Under $y 'jobs.msi.permissions') @('contents=read', 'id-token=write')
        Compare-Design $p 'publish permissions' (Get-Under $y 'jobs.publish.permissions') @('contents=write', 'actions=read', 'id-token=write', 'attestations=write')
        Compare-Design $p 'msi job' (Get-Value $y 'jobs.msi.uses') './.github/workflows/signed-msi.yml'
        Compare-Design $p 'needs' @(foreach ($j in 'prepare', 'msi', 'publish') { "$j<$(Get-Value $y "jobs.$j.needs")" }) @('prepare<', 'msi<prepare', 'publish<[prepare, msi]')
        Compare-Design $p 'when it signs' (Get-Value $y 'jobs.msi.if') "needs.prepare.outputs.action != '' && needs.prepare.outputs.action != 'skip' && needs.prepare.outputs.msi == 'sign'"
        Compare-Design $p 'when it publishes' ("$(Get-Value $y 'jobs.publish.if')" -replace '\s+', ' ') ("!cancelled() && needs.prepare.result == 'success' && needs.prepare.outputs.action != '' && needs.prepare.outputs.action != 'skip' && " +
            "(needs.prepare.outputs.msi == 'none' || needs.prepare.outputs.msi == 'reuse' || (needs.prepare.outputs.msi == 'sign' && needs.msi.result == 'success'))")
        foreach ($x in @(Get-CommonProblem $y)) { $p.Add($x) }
        foreach ($x in $y) { if ($x.Path -like '*.environment*' -or $x.Value -match 'azure/|vars\.|release-signing') { $p.Add("$($x.Path): the signing identity is used by signed-msi.yml alone") } }
        $run = @($y | Where-Object { $_.Path -match '^jobs\.prepare\.steps\[\d+\]\.run$' -and $_.Value -match 'Publish-Release\.ps1' } | ForEach-Object Value)
        if ($run.Count -ne 1 -or $run[0] -cnotmatch 'PrepareOnly = \$true' -or $run[0] -match 'gh release|Publish-Release\.ps1 (?!@o )') { $p.Add('the prepare job can publish') }
        $run = @($y | Where-Object { $_.Path -match '^jobs\.publish\.steps\[\d+\]\.run$' -and $_.Value -match 'Publish-Release\.ps1' } | ForEach-Object Value)
        if ($run.Count -ne 1 -or -not $run[0].Contains("PreparedDir = 'in\release'; PreparedSha256 = `$env:FILES") -or -not $run[0].Contains("if (`$env:MSI -ne 'none') { `$o.MsiDir")) { $p.Add('the publish job does not publish exactly the prepared files and the verified package') }
        # What could be published without the signed programs is never handed on when something is to be signed.
        $files = @($y | Where-Object { $_.Path -match '\.with\.name$' -and $_.Value -ceq 'release-files' -and $_.Path -like 'jobs.prepare.*' } | ForEach-Object { Get-Value $y ($_.Path -replace '\.with\.name$', '.if') })
        Compare-Design $p 'when prepare hands over the release files' $files "steps.prepare.outputs.action != 'skip' && steps.prepare.outputs.msi != 'sign'"
        Compare-Design $p 'the list of the published files' @($y | Where-Object { $_.Path -match '^jobs\.publish\..*\.env\.FILES$' } | ForEach-Object Value) '${{ needs.prepare.outputs.msi == ''sign'' && needs.msi.outputs.files-sha256 || needs.prepare.outputs.files-sha256 }}'
        # The Linux package needs no signature: prepare hands it over whenever it made one, and it is published as that list says.
        # A version that has one is not published without it (Publish-Release.ps1).
        $made = "steps.prepare.outputs.action != 'skip' && steps.prepare.outputs.linux-sha256 != ''"
        foreach ($j in @('prepare', $made, 'handoff/linux'), @('publish', "needs.prepare.outputs.linux-sha256 != ''", 'in/linux')) {
            $step = @($y | Where-Object { $_.Path -match '\.with\.name$' -and $_.Value -ceq 'linux-files' -and $_.Path -like "jobs.$($j[0]).*" } | ForEach-Object { $_.Path -replace '\.with\.name$' })
            Compare-Design $p "the Linux package in $($j[0])" @(foreach ($s in $step) { Get-Value $y "$s.if"; Get-Value $y "$s.with.path" }) $j[1, 2]
        }
        Compare-Design $p 'the list of the Linux package' @($y | Where-Object { $_.Path -match '^jobs\.publish\..*\.env\.LINUX$' } | ForEach-Object Value) '${{ needs.prepare.outputs.linux-sha256 }}'
        if ($run.Count -ne 1 -or -not $run[0].Contains("if (`$env:LINUX) { `$o.LinuxDir = 'in\linux'; `$o.LinuxSha256 = `$env:LINUX }")) { $p.Add('the publish job does not publish exactly the prepared Linux package') }
        if ("$(Get-Value $y 'jobs.prepare.if')" -cnotmatch "github\.event_name == 'workflow_dispatch' && github\.ref == 'refs/heads/master'") { $p.Add('it can be started from another branch') }
        $p.ToArray()
    }

    function Get-PilotWorkflowProblem([string]$Text) {
        <# The same for signing-pilot.yml: by hand, on master, and nothing in it can publish. #>
        try { $y = ConvertFrom-WorkflowText $Text } catch { return "unreadable: $_" }
        $p = New-Object System.Collections.Generic.List[string]
        Compare-Design $p 'top level' (Get-Child $y '') @('name', 'on', 'permissions', 'concurrency', 'jobs')
        Compare-Design $p 'trigger' (@(Get-Child $y 'on') + "$(Get-Value $y 'on')") @('workflow_dispatch', '')
        Compare-Design $p 'default permissions' (@(Get-Value $y 'permissions') + @(Get-Child $y 'permissions')) '{}'
        Compare-Design $p 'jobs' (Get-Child $y 'jobs') @('prepare', 'signed-msi')
        Compare-Design $p 'prepare permissions' (Get-Under $y 'jobs.prepare.permissions') 'contents=read'
        Compare-Design $p 'signing permissions' (Get-Under $y 'jobs.signed-msi.permissions') @('contents=read', 'id-token=write')
        Compare-Design $p 'signing job' (Get-Value $y 'jobs.signed-msi.uses') './.github/workflows/signed-msi.yml'
        foreach ($j in 'prepare', 'signed-msi') { Compare-Design $p "$j condition" (Get-Value $y "jobs.$j.if") "github.ref == 'refs/heads/master'" }
        Compare-Design $p 'version' @($y | Where-Object { $_.Path -match '\.env\.VERSION$' } | ForEach-Object Value) '0.0.${{ github.run_number }}'
        foreach ($x in @(Get-CommonProblem $y)) { $p.Add($x) }
        if (($Text -replace '(?m)^\s*#.*$', '') -match 'gh release|gh api|Publish-Release|attest|contents: write|github\.token|azure/|environment:') { $p.Add("it can publish or sign by itself: $($Matches[0])") }
        $p.ToArray()
    }
    function Get-UnpinnedAction([string]$Text) {
        # Every "uses:" names a full commit SHA with its version in a comment, or a workflow of this repository (at this commit).
        foreach ($l in $Text.Replace("`r`n", "`n").Split("`n")) {
            if ($l -match '^\s*(-\s+)?[\''"]?uses[\''"]?\s*:' -and $l -cnotmatch '^\s*(- )?uses: ([A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v\d+\.\d+\.\d+|\./\.github/workflows/[a-z-]+\.yml)$') { $l.Trim() }
        }
    }

    function New-TestCertificate([string]$Name = 'WTF Test') {
        # A code signing certificate that exists in this process only: in no store, trusted by nothing. Its second use is the
        # object id of an RFC 3161 timestamp: the tests ask no time server, and Test-Rfc3161Timestamp looks for that id.
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $q = [Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name", $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $use = New-Object Security.Cryptography.OidCollection; [void]$use.Add((New-Object Security.Cryptography.Oid '1.3.6.1.5.5.7.3.3')); [void]$use.Add((New-Object Security.Cryptography.Oid '1.3.6.1.4.1.311.3.3.1'))
        $q.CertificateExtensions.Add((New-Object Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension $use, $false))
        $c = $q.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
        New-Object Security.Cryptography.X509Certificates.X509Certificate2 ($c.Export('Pfx', 'x'), 'x')
    }
    $script:Certificate = New-TestCertificate
    function Add-TestSignature([string]$Path) { $null = Set-AuthenticodeSignature -LiteralPath $Path -Certificate $script:Certificate -HashAlgorithm SHA256 }
    function New-Tree([hashtable]$File) {
        $d = New-Folder 'relsign'
        foreach ($k in $File.Keys) { $to = Join-Path $d $k; [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to)); [IO.File]::WriteAllText($to, $File[$k], $script:Utf8) }
        $d
    }
}
AfterAll { foreach ($d in $script:Folders) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue } }

Describe 'The signing workflow (signed-msi.yml) keeps its reviewed shape' {
    It 'has nothing to report as it is' { @(Get-SignedMsiWorkflowProblem $script:Text['signed-msi']) | Should -BeNullOrEmpty }
    It 'reports <Name>' -ForEach @(
        @{ Name = 'a trigger of its own'; From = "on:`n  workflow_call:"; To = "on:`n  workflow_dispatch:`n  workflow_call:" }
        @{ Name = 'wider default permissions'; From = 'permissions: {}'; To = 'permissions: write-all' }
        @{ Name = 'a signing job without the approval'; From = "    environment: release-signing`n"; To = '' }
        @{ Name = 'another environment'; From = 'environment: release-signing '; To = 'environment: other ' }
        @{ Name = 'an identity for the build job'; From = "      contents: read`n    outputs:`n      msi-sha256: `${{ steps.build"; To = "      contents: read`n      id-token: write`n    outputs:`n      msi-sha256: `${{ steps.build" }
        @{ Name = 'an identity for the verify job'; From = "      contents: read`n    outputs:`n      msi-sha256: `${{ steps.verify"; To = "      contents: read`n      id-token: write`n    outputs:`n      msi-sha256: `${{ steps.verify" }
        @{ Name = 'write access for a signing job'; From = "    permissions:`n      id-token: write`n"; To = "    permissions:`n      id-token: write`n      contents: write`n" }
        @{ Name = 'signing on another branch'; From = "    needs: build`n    if: github.ref == 'refs/heads/master'"; To = "    needs: build`n    if: always()" }
        @{ Name = 'a checkout in a signing job'; From = "      - uses: azure/login@"; To = "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`n        with:`n          persist-credentials: false`n      - uses: azure/login@" }
        @{ Name = 'signing without the check of the list'; From = 'if ($list -cne $env:EXPECTED) { throw'; To = 'if ($list -cne $list) { throw' }
        @{ Name = 'signing without the check of each file'; From = 'if ($hash -cne $want[$name]) { throw'; To = 'if ($false) { throw' }
        @{ Name = 'repository code in a signing job'; From = 'Write-Host "$($files.Count) files, all as listed"'; To = '.\tools\x.ps1' }
        @{ Name = 'signing whatever is there'; From = 'files-folder-filter: ps1,psm1,psd1,exe'; To = 'files-folder-filter: ps1,psm1,psd1,exe,dll' }
        @{ Name = 'signing any program'; From = 'app/wintelefluxana\.exe'; To = '.*\.exe' }
        @{ Name = 'a package whose programs may be of any commit'; From = '-Version $env:VERSION -Sha $env:SHA -HandoffDir'; To = '-Version $env:VERSION -HandoffDir' }
        @{ Name = 'release files made before the package is checked'; From = 'path: handoff/release'; To = 'path: in/payload' }
        @{ Name = 'no timestamp server'; From = "          timestamp-rfc3161: http://timestamp.acs.microsoft.com`n"; To = '' }
        @{ Name = 'signing tools from a shared cache'; From = 'cache-dependencies: false'; To = 'cache-dependencies: true' }
        @{ Name = 'another certificate profile'; From = 'certificate-profile-name: wtfa-public'; To = 'certificate-profile-name: other' }
        @{ Name = 'a stored secret'; From = 'client-id: ${{ vars.AZURE_CLIENT_ID }}'; To = 'client-id: ${{ secrets.AZURE_CLIENT_ID }}' }
        @{ Name = 'the package signed before it is built'; From = "    needs: build`n"; To = '' }
        @{ Name = 'keeping the package without the check'; From = '.\tools\Complete-SignedMsi.ps1 -Payload'; To = 'Write-Host -Payload' }
        @{ Name = 'ignored failures'; From = "    needs: [sign-scripts, build, sign-msi]`n"; To = "    needs: [sign-scripts, build, sign-msi]`n    continue-on-error: true`n" }
        @{ Name = 'a token left in the checkout'; From = 'persist-credentials: false'; To = 'persist-credentials: true' }
        @{ Name = 'another job'; From = "  verify:`n    name:"; To = "  extra:`n    runs-on: windows-latest`n  verify:`n    name:" }
        @{ Name = 'YAML the test cannot read'; From = "    needs: sign-scripts`n"; To = "    <<: *anchor`n    needs: sign-scripts`n" }
    ) {
        $changed = $script:Text['signed-msi'].Replace($From, $To)
        $changed | Should -Not -BeExactly $script:Text['signed-msi'] -Because 'the text to loosen must still be in the workflow'
        @(Get-SignedMsiWorkflowProblem $changed).Count | Should -BeGreaterThan 0
    }
}

Describe 'The Release workflow signs and publishes only what it should' {
    It 'has nothing to report as it is' { @(Get-ReleaseWorkflowProblem $script:Text['release']) | Should -BeNullOrEmpty }
    It 'reports <Name>' -ForEach @(
        @{ Name = 'signing for a merge that releases nothing'; From = "needs.prepare.outputs.action != '' && needs.prepare.outputs.action != 'skip' && needs.prepare.outputs.msi == 'sign'"; To = "needs.prepare.outputs.msi == 'sign'" }
        @{ Name = 'publishing after a rejected or failed signing'; From = "(needs.prepare.outputs.msi == 'sign' && needs.msi.result == 'success')"; To = "needs.prepare.outputs.msi == 'sign'" }
        @{ Name = 'publishing after a failed preparation'; From = "!cancelled() && needs.prepare.result == 'success' &&"; To = '!cancelled() &&' }
        @{ Name = 'publishing before the signing'; From = 'needs: [prepare, msi]'; To = 'needs: prepare' }
        @{ Name = 'a prepare job that publishes'; From = 'PrepareOnly = $true; '; To = '' }
        @{ Name = 'handing on a ZIP without the signed programs'; From = "        if: steps.prepare.outputs.action != 'skip' && steps.prepare.outputs.msi != 'sign'"; To = "        if: steps.prepare.outputs.action != 'skip'" }
        @{ Name = 'publishing what was built before the signing'; From = "needs.prepare.outputs.msi == 'sign' && needs.msi.outputs.files-sha256 || needs.prepare.outputs.files-sha256"; To = 'needs.prepare.outputs.files-sha256' }
        @{ Name = 'an identity for the prepare job'; From = "    permissions:`n      contents: write          # only"; To = "    permissions:`n      id-token: write`n      contents: write          # only" }
        @{ Name = 'publishing without handing over the package'; From = "if (`$env:MSI -ne 'none') { "; To = "if (`$false) { " }
        @{ Name = 'a Linux package nobody hands over'; From = "          name: linux-files`n          path: handoff/linux"; To = "          name: linux-files`n          path: dist" }
        @{ Name = 'publishing without the Linux package'; From = "if (`$env:LINUX) { "; To = "if (`$false) { " }
        @{ Name = 'a Linux package with a list of its own'; From = 'LINUX: ${{ needs.prepare.outputs.linux-sha256 }}'; To = 'LINUX: ${{ github.sha }}' }
        @{ Name = 'the signing environment on another job'; From = "    name: Publish`n"; To = "    name: Publish`n    environment: release-signing`n" }
        @{ Name = 'a start by hand from any branch'; From = "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/master')"; To = "github.event_name == 'workflow_dispatch'" }
        @{ Name = 'a pull request trigger'; From = "on:`n  push:"; To = "on:`n  pull_request:`n  push:" }
    ) {
        $changed = $script:Text['release'].Replace($From, $To)
        $changed | Should -Not -BeExactly $script:Text['release'] -Because 'the text to loosen must still be in the workflow'
        @(Get-ReleaseWorkflowProblem $changed).Count | Should -BeGreaterThan 0
    }
    It 'attests the package with the other files' { $script:Text['release'] | Should -Match "(?s)subject-path: \|.*dist/wintelefluxana-\*\.msi.*README quick start" }
    It 'attests the Linux package and its SBOM too' {
        $script:Text['release'] | Should -Match "(?s)subject-path: \|.*dist/wintelefluxana-linux-x64\.tar\.gz.*README quick start"
        'dist/wintelefluxana-linux-x64.sbom.cdx.json' | Should -BeLike 'dist/wintelefluxana-*.sbom.cdx.json'; $script:Text['release'] | Should -Match '(?m)^\s+dist/wintelefluxana-\*\.sbom\.cdx\.json$'
    }
    It 'uploads the hidden files a release has, for the package' {
        foreach ($n in 'release', 'signing-pilot') { $script:Text[$n] | Should -Match 'path: handoff/payload\n\s+include-hidden-files: true' }
    }
}

Describe 'The signing pilot cannot publish' {
    It 'has nothing to report as it is' { @(Get-PilotWorkflowProblem $script:Text['signing-pilot']) | Should -BeNullOrEmpty }
    It 'reports <Name>' -ForEach @(
        @{ Name = 'write access'; From = "      contents: read`n    outputs:"; To = "      contents: write`n    outputs:" }
        @{ Name = 'another branch'; From = "    needs: prepare`n    if: github.ref == 'refs/heads/master'"; To = "    needs: prepare" }
        @{ Name = 'a push trigger'; From = "on:`n  workflow_dispatch:"; To = "on:`n  push:`n  workflow_dispatch:" }
        @{ Name = 'the version of a release'; From = '0.0.${{ github.run_number }}'; To = '1.14.0' }
        @{ Name = 'a call of Publish-Release.ps1'; From = '          .\tools\Build-Release.ps1'; To = "          .\tools\Publish-Release.ps1`n          .\tools\Build-Release.ps1" }
        @{ Name = 'an attestation'; From = "      contents: read`n      id-token: write "; To = "      contents: read`n      attestations: write`n      id-token: write " }
    ) {
        $changed = $script:Text['signing-pilot'].Replace($From, $To)
        $changed | Should -Not -BeExactly $script:Text['signing-pilot'] -Because 'the text to loosen must still be in the workflow'
        @(Get-PilotWorkflowProblem $changed).Count | Should -BeGreaterThan 0
    }
    It 'makes a package no release run takes: its version is no release''s, and its workflow is not the Release workflow' {
        Test-ReleaseHasMsi '0.0.12' | Should -BeFalse
        $name = Get-ReleaseMsiArtifactName -Version 0.0.12 -Sha abc
        $run = [pscustomobject]@{ id = 1; event = 'workflow_dispatch'; head_branch = 'master'; path = '.github/workflows/signing-pilot.yml'; repository = @{ full_name = 'o/r' }; head_repository = @{ full_name = 'o/r' } }
        Select-ReleaseMsiArtifact -Name $name -Artifacts @([pscustomobject]@{ id = 5; name = $name; expired = $false; workflow_run = @{ id = 1 } }) -Runs $run -Repository o/r -Branch master | Should -BeNullOrEmpty
    }
}

Describe 'Every workflow' {
    It '<Name> pins every action to a full commit SHA with its version' -ForEach $script:Workflows { @(Get-UnpinnedAction ([IO.File]::ReadAllText($Path))) | Should -BeNullOrEmpty }
    It 'counts tags, branches, short SHAs, a missing version and other local paths as not pinned' {
        $sha = 'a' * 40
        foreach ($bad in 'azure/login@v3', 'azure/login@master # v3.1.1', 'azure/login@dd104cc # v3.1.1', "azure/login@$sha", './local-action', 'o/r/.github/workflows/x.yml@master') { @(Get-UnpinnedAction "      - uses: $bad") | Should -HaveCount 1 -Because $bad }
        @(Get-UnpinnedAction "      - uses: azure/login@$sha # v3.1.1") | Should -BeNullOrEmpty
    }
    It '<Name> has no signing identity unless it signs' -ForEach $script:Workflows {
        $t = [IO.File]::ReadAllText($Path) -replace '(?m)(^|\s)#.*$', ''        # what it does, not what its comments say
        if ($Name -eq 'signed-msi.yml') { $t | Should -Match 'environment: release-signing'; return }
        $t | Should -Not -Match '(?i)release-signing|azure/|vars\.AZURE_|aws-actions/|google-github-actions/|write-all|pull_request_target'
        # GitHub's OIDC token: the release's build provenance (Sigstore), and the two callers of the signing workflow.
        if ($Name -notin 'release.yml', 'signing-pilot.yml') { $t | Should -Not -Match 'id-token' }
    }
    It 'signs the programs and the package with the same action, account and profile' {
        foreach ($pattern in 'uses: azure/login@.*', 'uses: azure/artifact-signing-action@.*', 'endpoint: .*', 'signing-account-name: .*', 'certificate-profile-name: .*', 'timestamp-rfc3161: .*') {
            $have = @([regex]::Matches($script:Text['signed-msi'], $pattern) | ForEach-Object Value)
            $have | Should -HaveCount 2; @($have | Select-Object -Unique) | Should -HaveCount 1
        }
    }
}

Describe 'The steps that run a tool of the repository (run as GitHub runs them)' {
    BeforeDiscovery {
        # Windows PowerShell steps that call .\tools\...ps1 and go on from its result.
        $script:ToolSteps = foreach ($n in 'release', 'signed-msi') {
            $lines = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot "..\.github\workflows\$n.yml"))
            foreach ($i in 0..($lines.Count - 1)) { if ($lines[$i] -match '^\s*(?:else \{ )?\.\\tools\\([\w-]+)\.ps1') { @{ Workflow = $n; Tool = $Matches[1]; Line = $lines[$i].Trim() } } }
        }
    }
    BeforeAll {
        function Invoke-ToolStep([string]$Workflow, [string]$Line, [string]$Tool, [string]$Body) {
            $yaml = ConvertFrom-WorkflowText $script:Text[$Workflow]
            $run = @($yaml | Where-Object { $_.Path -like '*.run' -and ($_.Value -split "`n") -ccontains $Line })
            $run | Should -HaveCount 1
            $d = New-Folder 'toolstep'; [void][IO.Directory]::CreateDirectory("$d\tools")
            [IO.File]::WriteAllText("$d\tools\$Tool.ps1", $Body, $script:Utf8)
            # What GitHub puts around the text of a step with "shell: powershell".
            [IO.File]::WriteAllText("$d\step.ps1", "`$ErrorActionPreference = 'stop'`n$($run[0].Value)`nif ((Test-Path -LiteralPath variable:\LASTEXITCODE)) { exit `$LASTEXITCODE }", $script:Utf8)
            $saved = $env:RUN_ID; $env:RUN_ID = $(if ($Line -like 'else*') { '5' } else { '0' })
            Push-Location $d; $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $o = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$d\step.ps1" 2>&1 | Out-String; [pscustomobject]@{ Code = $LASTEXITCODE; Text = $o } }
            finally { $ErrorActionPreference = $eap; Pop-Location; $env:RUN_ID = $saved }
        }
    }
    It '<Workflow>: <Tool> that worked is a success, whatever its last git or gh call answered; one that threw is not (<Line>)' -ForEach $script:ToolSteps {
        $ok = Invoke-ToolStep $Workflow $Line $Tool "& `$env:ComSpec /c exit 1`n'tool done'"      # as git merge-base --is-ancestor: 1 = no
        $ok.Text | Should -Match 'tool done'; $ok.Code | Should -Be 0 -Because $ok.Text
        (Invoke-ToolStep $Workflow $Line $Tool "throw 'refused'").Code | Should -Not -Be 0
        (Invoke-ToolStep $Workflow $Line $Tool 'exit 3').Code | Should -Not -Be 0
    }
}

Describe 'The check inside the signing jobs (run as the workflow runs it)' -Skip:(-not $script:HasPwsh) {
    BeforeAll {
        $y = ConvertFrom-WorkflowText $script:Text['signed-msi']
        $script:Check = Get-Value $y 'jobs.sign-scripts.steps[1].run'; $script:Record = Get-Value $y 'jobs.sign-scripts.steps[4].run'
        $script:Pattern = (Get-Value $y 'jobs.sign-scripts.steps[1].env.PATTERN').Trim("'"); $script:MsiPattern = (Get-Value $y 'jobs.sign-msi.steps[1].env.PATTERN').Trim("'")
        function Invoke-Step([string]$Script, [string]$Dir, [string]$Expected, [string]$Pattern = $script:Pattern) {
            [IO.File]::WriteAllText("$Dir\step.ps1", $Script, $script:Utf8)
            $saved = $env:EXPECTED, $env:PATTERN, $env:GITHUB_OUTPUT
            $env:EXPECTED = $Expected; $env:PATTERN = $Pattern; $env:GITHUB_OUTPUT = "$Dir\output.txt"
            Push-Location $Dir
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $o = & pwsh -NoProfile -NonInteractive -File "$Dir\step.ps1" 2>&1 | Out-String; [pscustomobject]@{ Code = $LASTEXITCODE; Text = $o } }
            finally { $ErrorActionPreference = $eap; Pop-Location; $env:EXPECTED, $env:PATTERN, $env:GITHUB_OUTPUT = $saved }
        }
        function New-SigningInput([hashtable]$File = @{ 'a.ps1' = "1`n"; 'msi\scripts\b.psm1' = "2`n" }) {
            $d = New-Folder 'step'
            [pscustomobject]@{ Dir = $d; Sha = New-Handoff -Source (New-Tree $File) -Destination "$d\signing" }
        }
    }
    It 'accepts exactly what the job before made, and records the signed files so that the next job accepts them' {
        $i = New-SigningInput
        $r = Invoke-Step $script:Check $i.Dir $i.Sha
        $r.Code | Should -Be 0 -Because $r.Text
        [IO.File]::AppendAllText("$($i.Dir)\signing\files\a.ps1", "signed`n")
        (Invoke-Step $script:Record $i.Dir '').Code | Should -Be 0
        [IO.File]::ReadAllText("$($i.Dir)\output.txt") -match 'signed-sha256=([0-9a-f]{64})' | Should -BeTrue
        Get-HandoffProblem -Path "$($i.Dir)\signing" -ListSha256 $Matches[1] | Should -BeNullOrEmpty
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'no hash from the job before'; Do = { param($i) $i.Sha = '' } }
        @{ Name = 'another list'; Do = { param($i) $i.Sha = 'a' * 64 } }
        @{ Name = 'a changed file'; Do = { param($i) [IO.File]::WriteAllText("$($i.Dir)\signing\files\a.ps1", 'x') } }
        @{ Name = 'one file more'; Do = { param($i) [IO.File]::WriteAllText("$($i.Dir)\signing\files\c.ps1", 'x') } }
        @{ Name = 'one file less'; Do = { param($i) [IO.File]::Delete("$($i.Dir)\signing\files\a.ps1") } }
    ) {
        $i = New-SigningInput; & $Do $i
        $r = Invoke-Step $script:Check $i.Dir $i.Sha
        $r.Code | Should -Not -Be 0; $r.Text | Should -Not -Match 'all as listed'
    }
    It 'takes the two programs at their place and no other, and in the other job only a package' {
        $i = New-SigningInput @{ 'a.ps1' = "1`n"; 'app\wintelefluxana.exe' = 'x'; 'collector\Wtf.Collector.exe' = 'y' }
        $r = Invoke-Step $script:Check $i.Dir $i.Sha; $r.Code | Should -Be 0 -Because $r.Text
        foreach ($other in 'a.exe', 'app\other.exe', 'wintelefluxana.exe', 'x\app\wintelefluxana.exe', 'app\wintelefluxana.exe.exe', 'collector\lib.dll') {
            $i = New-SigningInput @{ 'a.ps1' = "1`n"; $other = 'x' }
            (Invoke-Step $script:Check $i.Dir $i.Sha).Code | Should -Not -Be 0 -Because $other
        }
        $i = New-SigningInput @{ 'wintelefluxana-1.14.0.msi' = 'x' }
        (Invoke-Step $script:Check $i.Dir $i.Sha $script:MsiPattern).Code | Should -Be 0
        $i = New-SigningInput
        (Invoke-Step $script:Check $i.Dir $i.Sha $script:MsiPattern).Code | Should -Not -Be 0
    }
}

Describe 'Handing files to the next job' {
    BeforeEach { $script:h = Join-Path (New-Folder 'handoff') 'h'; $script:sha = New-Handoff -Source (New-Tree @{ 'b.txt' = 'b'; 'x\.env.example' = 'a' }) -Destination $script:h }
    It 'lists every file, hidden ones too, in one order' {
        ([IO.File]::ReadAllText("$script:h\files.sha256").Split("`n") | Where-Object { $_ } | ForEach-Object { $_.Substring(66) }) | Should -Be @('b.txt', 'x/.env.example')
        Assert-Handoff -Path $script:h -ListSha256 $script:sha -What files | Should -Be "$script:h\files"
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'an empty hash'; Do = { $script:sha = '' }; Say = 'gave no hash' }
        @{ Name = 'another list'; Do = { $script:sha = 'b' * 64 }; Say = 'its list is' }
        @{ Name = 'a changed file'; Do = { [IO.File]::WriteAllText("$script:h\files\b.txt", 'c') }; Say = 'b.txt is not the listed file' }
        @{ Name = 'one file more'; Do = { [IO.File]::WriteAllText("$script:h\files\c.txt", 'c') }; Say = 'c.txt, which is not listed' }
        @{ Name = 'one file less'; Do = { [IO.File]::Delete("$script:h\files\b.txt") }; Say = '2 files are listed, 1 are there' }
    ) { & $Do; { Assert-Handoff -Path $script:h -ListSha256 $script:sha -What files } | Should -Throw "*$Say*" }
}

Describe 'Scripts that get a signature' {
    It 'every script of the release and the package can be signed: plain ASCII, no signature yet, a new line at the end' {
        $all = @(Get-ChildItem (Join-Path $script:Repo 'src'), (Join-Path $script:Repo 'msi\scripts') -Recurse -File -Include *.ps1, *.psm1, *.psd1 | Where-Object Name -ne 'get.ps1')
        $all.Count | Should -BeGreaterThan 40
        @(foreach ($f in $all) { $why = Get-UnsignableScriptProblem -Path $f.FullName; if ($why) { "$($f.Name): $why" } }) | Should -BeNullOrEmpty
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a character outside ASCII'; Text = "# caf$([char]0xE9)`n"; Say = 'not plain ASCII' }
        @{ Name = 'a byte order mark'; Text = "$([char]0xFEFF)1`n234"; Say = 'not plain ASCII' }
        @{ Name = 'a signature block already there'; Text = "1`r`n# SIG # Begin signature block`r`n"; Say = 'already' }
        @{ Name = 'no new line at the end'; Text = '12345'; Say = 'does not end with a new line' }
        @{ Name = 'too few bytes'; Text = "1`n"; Say = 'too short' }
    ) { Get-UnsignableScriptProblem -Path (Join-Path (New-Tree @{ 'a.ps1' = $Text }) 'a.ps1') | Should -Match $Say }
    It 'finds the scripts by extension, in every folder' {
        Get-SignableScript (New-Tree @{ 'a.ps1' = '1'; 'x\b.psm1' = '1'; 'x\c.PSD1' = '1'; 'd.txt' = '1'; 'e.ps1xml' = '1' }) | Should -Be @('a.ps1', 'x/b.psm1', 'x/c.PSD1')
    }
}

Describe 'A signed script is the unsigned one plus one signature block' {
    BeforeEach {
        $script:u = Join-Path (New-Tree @{ 'a.ps1' = "'one'`r`n'two'`r`n" }) 'a.ps1'; $script:s = "$script:u.signed.ps1"
        [IO.File]::Copy($script:u, $script:s); Add-TestSignature $script:s
        function Edit-Signed([scriptblock]$Change) { [IO.File]::WriteAllText($script:s, (& $Change ([IO.File]::ReadAllText($script:s))), $script:Utf8) }
    }
    It 'really signed, it is, for scripts with either line ending' {
        Get-SignedScriptProblem -Unsigned $script:u -Signed $script:s | Should -BeNullOrEmpty
        $lf = Join-Path (New-Tree @{ 'a.psm1' = "'one'`n'two'`n" }) 'a.psm1'; [IO.File]::Copy($lf, "$lf.psm1"); Add-TestSignature "$lf.psm1"
        Get-SignedScriptProblem -Unsigned $lf -Signed "$lf.psm1" | Should -BeNullOrEmpty
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'an unsigned script'; Change = { param($t) $t.Substring(0, $t.IndexOf("`r`n# SIG # Begin")) }; Say = 'carries no signature' }
        @{ Name = 'a change before the block'; Change = { param($t) $t.Replace("'one'", "'ONE'") }; Say = 'more than its signature' }
        @{ Name = 'code after the block'; Change = { param($t) $t + "'three'`r`n" }; Say = 'not one signature block' }
        @{ Name = 'code between the script and the block'; Change = { param($t) $t.Replace("`r`n# SIG # Begin", "'x'`r`n# SIG # Begin") }; Say = 'not one signature block' }
        @{ Name = 'code inside the block'; Change = { param($t) $t.Replace("# SIG # End", "'x'`r`n# SIG # End") }; Say = 'not one signature block' }
        @{ Name = 'a second block'; Change = { param($t) $t + $t.Substring($t.IndexOf("`r`n# SIG # Begin")) }; Say = 'not one signature block' }
    ) { Edit-Signed $Change; Get-SignedScriptProblem -Unsigned $script:u -Signed $script:s | Should -Match $Say }
}

Describe 'Whose signature a file must carry (Get-ReleaseSignatureProblem)' {
    BeforeAll {
        $script:Eku = '1.3.6.1.4.1.311.97.856232737.909828981.193357995.286753404'
        function New-Signature([string]$Subject = 'CN=Charles Berman, O=Charles Berman, C=US', [string]$Status = 'Valid', [string]$Eku = $script:Eku, [switch]$NoTimestamp) {
            $oids = New-Object Security.Cryptography.OidCollection
            foreach ($o in '1.3.6.1.5.5.7.3.3', '1.3.6.1.4.1.311.97.1.0', $Eku) { if ($o) { [void]$oids.Add((New-Object Security.Cryptography.Oid $o)) } }
            $ext = New-Object Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension $oids, $false
            [pscustomobject]@{ Status = $Status; SignerCertificate = [pscustomobject]@{ Subject = $Subject; Extensions = @($ext) }; TimeStamperCertificate = $(if (-not $NoTimestamp) { [pscustomobject]@{ Subject = 'CN=Time' } }) }
        }
    }
    It 'accepts a valid signature of the project with a timestamp' {
        Mock Get-AuthenticodeSignature -ModuleName SignedMsi { New-Signature }
        Get-ReleaseSignatureProblem -Path x | Should -BeNullOrEmpty
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a signature Windows does not trust'; With = @{ Status = 'UnknownError' }; Say = 'no valid signature' }
        @{ Name = 'a changed file'; With = @{ Status = 'HashMismatch' }; Say = 'no valid signature' }
        @{ Name = 'another name'; With = @{ Subject = 'CN=Charles Berman Ltd, C=US' }; Say = 'not by Charles Berman' }
        @{ Name = 'the same name from another signing identity'; With = @{ Eku = '1.3.6.1.4.1.311.97.1.2.3.4' }; Say = 'not by Charles Berman' }
        @{ Name = 'a signature without a timestamp'; With = @{ NoTimestamp = $true }; Say = 'timestamp' }
    ) {
        $sig = New-Signature @With
        Mock Get-AuthenticodeSignature -ModuleName SignedMsi { $sig }.GetNewClosure()
        Get-ReleaseSignatureProblem -Path x | Should -Match $Say
    }
    It 'refuses a file really signed by someone else' {
        $f = Join-Path (New-Tree @{ 'a.ps1' = "'one'`r`n" }) 'a.ps1'; Add-TestSignature $f
        Get-ReleaseSignatureProblem -Path $f | Should -Match 'no valid signature'
    }
}

Describe 'The package''s files: the release''s, with signed scripts (New-SignedPayload, Get-PackagedPayloadProblem)' {
    BeforeEach {
        $script:payload = New-Tree @{ 'a.ps1' = "'one'`r`n"; 'x\b.psm1' = "'two'`r`n"; 'x\.env.example' = 'e'; 'VERSION' = '1.14.0' }
        $script:signed = New-Tree @{ 'a.ps1' = "'one'`r`n"; 'x\b.psm1' = "'two'`r`n" }
        foreach ($f in 'a.ps1', 'x\b.psm1') { Add-TestSignature "$script:signed\$f" }
        $script:to = Join-Path (New-Folder 'merged') 'p'
        Mock Get-ReleaseSignatureProblem -ModuleName SignedMsi { '' }
    }
    It 'puts the signed scripts in place of the unsigned ones, and nothing else changes' {
        New-SignedPayload -Payload $script:payload -SignedScripts $script:signed -Destination $script:to | Should -Be 2
        Get-PackagedPayloadProblem -Packaged $script:to -Payload $script:payload | Should -BeNullOrEmpty
        (Get-FileHash "$script:to\a.ps1").Hash | Should -Be (Get-FileHash "$script:signed\a.ps1").Hash
        Should -Invoke Get-ReleaseSignatureProblem -ModuleName SignedMsi -Times 4 -Exactly      # each script, when merged and when packaged
    }
    It 'throws for <Name>' -ForEach @(
        @{ Name = 'a script that came back unsigned'; Do = { [IO.File]::Copy("$script:payload\a.ps1", "$script:signed\a.ps1", $true) } }
        @{ Name = 'a script that is missing'; Do = { [IO.File]::Delete("$script:signed\a.ps1") } }
        @{ Name = 'a file nobody sent to be signed'; Do = { [IO.File]::WriteAllText("$script:signed\c.ps1", 'x') } }
    ) { & $Do; { New-SignedPayload -Payload $script:payload -SignedScripts $script:signed -Destination $script:to } | Should -Throw }
    It 'throws for a script signed by someone else' {
        Mock Get-ReleaseSignatureProblem -ModuleName SignedMsi { 'it has no valid signature' }
        { New-SignedPayload -Payload $script:payload -SignedScripts $script:signed -Destination $script:to } | Should -Throw '*no valid signature*'
    }
    It 'finds <Name> in a package' -ForEach @(
        @{ Name = 'a file more'; Do = { [IO.File]::WriteAllText("$script:to\c.txt", 'x') }; Say = 'c.txt, which the release does not have' }
        @{ Name = 'a file less'; Do = { [IO.File]::Delete("$script:to\VERSION") }; Say = 'lacks VERSION' }
        @{ Name = 'a changed file'; Do = { [IO.File]::WriteAllText("$script:to\VERSION", '9') }; Say = 'VERSION: it is not the release' }
        @{ Name = 'an unsigned script'; Do = { [IO.File]::Copy("$script:payload\a.ps1", "$script:to\a.ps1", $true) }; Say = 'a.ps1: it carries no signature' }
        @{ Name = 'a script of another person'; Do = { Mock Get-ReleaseSignatureProblem -ModuleName SignedMsi { 'it is signed by X' } }; Say = 'a.ps1: it is signed by X' }
    ) {
        $null = New-SignedPayload -Payload $script:payload -SignedScripts $script:signed -Destination $script:to
        . $Do
        Get-PackagedPayloadProblem -Packaged $script:to -Payload $script:payload | Should -Match $Say
    }
}

Describe 'From the programs and scripts to the signed release (read, never installed)' -Skip:(-not $script:CanBuild) {
    BeforeAll {
        # The real files, scripts and package, and small programs in place of the app and the collector. The signing jobs' part is
        # done with the test's certificate; every other step is the tool the workflow runs.
        $script:v = '99.0.2'; $script:w = New-Folder 'signed-msi'
        $script:sha = "$(git -C $script:Repo rev-parse HEAD)".Trim()
        # In a process of its own, because the tools load the modules again, which would undo this file's mocks. -Trusted: there
        # the test's certificate counts as the project's, for files that really carry a signature made with it.
        [IO.File]::WriteAllText("$w\trust.ps1", @"
function global:Get-AuthenticodeSignature {
    param([string]`$LiteralPath)
    `$s = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath `$LiteralPath
    if ("`$(`$s.Status)" -eq 'HashMismatch' -or -not `$s.SignerCertificate -or `$s.SignerCertificate.Thumbprint -ne '$($script:Certificate.Thumbprint)') { return `$s }
    `$o = New-Object Security.Cryptography.OidCollection
    foreach (`$x in '1.3.6.1.5.5.7.3.3', '1.3.6.1.4.1.311.97.856232737.909828981.193357995.286753404') { [void]`$o.Add((New-Object Security.Cryptography.Oid `$x)) }
    [pscustomobject]@{ Status = 'Valid'; StatusMessage = ''; TimeStamperCertificate = [pscustomobject]@{ Subject = 'CN=Time' }
        SignerCertificate = [pscustomobject]@{ Subject = 'CN=Charles Berman, O=Charles Berman, C=US'; Extensions = @(New-Object Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension `$o, `$false) } }
}
"@, $script:Utf8)
        $script:Child = { param([string]$Command, [switch]$Trusted)
            $exe = (Get-Process -Id $PID).Path; $saved = $env:GITHUB_OUTPUT; $env:GITHUB_OUTPUT = "$script:w\output.txt"
            [IO.File]::WriteAllText("$script:w\child.ps1", "`$ErrorActionPreference = 'Stop'`n$(if ($Trusted) { ". '$script:w\trust.ps1'`n" })$Command", $script:Utf8)
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { (& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$script:w\child.ps1" 2>&1 | Out-String) -replace '\s+', ' ' } finally { $ErrorActionPreference = $eap; $env:GITHUB_OUTPUT = $saved } }
        function Get-Output([string]$Name) { @([regex]::Matches([IO.File]::ReadAllText("$script:w\output.txt"), "(?m)^\W?$Name=([0-9a-f]{64})\s*$"))[-1].Groups[1].Value }

        # Prepare
        & (Join-Path $script:Repo 'tools\Build-Release.ps1') -Version $v -OutDir "$w\release" -TestBuild 6>$null 3>$null | Out-Null
        $given = @{ AppPackage = New-SingleFileDouble -Dir "$w\given-app" -Kind app -Version $v -Commit $sha.Substring(0, 7)
            CollectorPackage = New-SingleFileDouble -Dir "$w\given-collector" -Kind collector -Version $v -Commit $sha.Substring(0, 7) }
        $script:in = & (Join-Path $script:Repo 'tools\New-MsiSigningInput.ps1') -ReleaseStage "$w\release\wintelefluxana-$v" -HandoffDir "$w\handoff" @given 6>$null
        $null = & (Join-Path $script:Repo 'tools\New-MsiSigningInput.ps1') -ReleaseStage "$w\release\wintelefluxana-$v" -HandoffDir "$w\plain" 6>$null
        # That script loaded the module again, so the names used from here on are the ones of this copy.
        Import-Module (Join-Path $script:Repo 'tools\SignedMsi.psm1') -Force
        $script:payload = "$w\handoff\payload\files"; $script:plain = "$w\plain\payload\files"
        # Approval 1
        Copy-Item "$w\handoff\scripts\files" "$w\sig" -Recurse
        $script:toSign = @(Get-SignableFile "$w\sig"); foreach ($f in $toSign) { Add-TestSignature "$w\sig\$f" }
        $script:signedSha = New-Handoff -Source "$w\sig" -Destination "$w\signed-scripts"
        # Build
        $script:buildLine = "& '$($script:Repo)\tools\Build-SignedMsi.ps1' -Payload '$w\handoff\payload' -PayloadSha256 $($in['payload-sha256']) -SignedScripts '$w\signed-scripts' -SignedScriptsSha256 $signedSha -Version $v"
        $script:buildSaid = & $Child "$buildLine -Sha $sha -HandoffDir '$w\built'" -Trusted
        if (-not (Test-Path "$w\built\msi")) { throw "the build job failed: $buildSaid" }
        $script:uSha = Get-Output 'msi-sha256'; $script:msi = "$w\built\msi\files\wintelefluxana-$v.msi"
        # Approval 2
        [void][IO.Directory]::CreateDirectory("$w\s"); $script:signedMsi = "$w\s\wintelefluxana-$v.msi"; [IO.File]::Copy($msi, $signedMsi); Add-TestSignature $signedMsi
        $script:sSha = New-Handoff -Source "$w\s" -Destination "$w\signed-msi"
        # Verify. The doubles do nothing, so their own smoke tests are left out.
        $script:completeLine = "& '$($script:Repo)\tools\Complete-SignedMsi.ps1' -Payload '$w\handoff\payload' -PayloadSha256 $($in['payload-sha256']) -UnsignedMsi '$w\built\msi' -UnsignedMsiSha256 $uSha -Version $v -Sha $sha -SkipSmokeTest"
        $script:completeSaid = & $Child "$completeLine -SignedMsi '$w\signed-msi' -SignedMsiSha256 $sSha -HandoffDir '$w\done'" -Trusted
        if (-not (Test-Path "$w\done\release")) { throw "the verify job failed: $completeSaid" }
        $script:zip = "$w\done\release\files\wintelefluxana-$v.zip"
        Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
        Expand-WtfZip -Path $zip -Destination "$w\zip"; $null = Expand-WtfMsi -Path $signedMsi -Destination "$w\installed"
        $script:Ask = { param([string]$Expression) (& $script:Child "Import-Module '$($script:Repo)\tools\SignedMsi.psm1'`n`$r = $Expression`n`"[`$r]`"" -Trusted).Trim() }
    }
    It 'sends every script and the two programs to be signed, and nothing else' {
        @($toSign | Where-Object { $_ -like '*.exe' }) | Should -Be @('app/wintelefluxana.exe', 'collector/Wtf.Collector.exe')
        @($toSign | Where-Object { $_ -notmatch '\.(ps1|psm1|psd1|exe)$' }) | Should -BeNullOrEmpty
        $toSign.Count | Should -Be (@(Get-SignableScript $payload).Count + 2)
    }
    It 'the results are the two the workflow keeps, each with its hash' {
        Get-HandoffProblem -Path "$w\done\verified" -ListSha256 (Get-Output 'msi-sha256') | Should -BeNullOrEmpty
        Get-HandoffProblem -Path "$w\done\release" -ListSha256 (Get-Output 'files-sha256') | Should -BeNullOrEmpty
        $names = @(Get-ChildItem "$w\done\release\files", "$w\done\verified\files" -File | ForEach-Object Name | Sort-Object)
        $names | Should -Be @(@(Get-ReleaseAssetName $v | Where-Object { $_ -notin @(Get-ReleaseLinuxName $v) }) + "wintelefluxana-$v.notes.md" | Sort-Object) -Because 'the prepare job hands over the Linux package'
    }
    It 'the ZIP and the package both have the signed <kind>, with every licence, as a package the installer takes as signed' -ForEach @(@{ kind = 'app'; exe = 'wintelefluxana.exe' }, @{ kind = 'collector'; exe = 'Wtf.Collector.exe' }) {
        foreach ($at in "$w\zip\wintelefluxana", "$w\installed") {
            (Get-FileHash "$at\$kind\$exe").Hash | Should -Be (Get-FileHash "$w\sig\$kind\$exe").Hash
            Test-CollectorPackage -Path "$at\$kind" -Kind $kind | Should -BeNullOrEmpty
            foreach ($f in 'THIRD-PARTY-NOTICES.txt', 'licenses\MPL-2.0.txt', 'licenses\LGPL-2.1.txt', 'licenses\HidSharp-LICENSE.txt') {
                foreach ($folder in $at, "$at\$kind") { (Get-FileHash "$folder\$f").Hash | Should -Be (Get-FileHash (Join-Path $script:Repo "src\$f")).Hash -Because "$folder\$f" }
            }
            foreach ($f in 'dotnet-LICENSE.txt', 'dotnet-THIRD-PARTY-NOTICES.txt') { "$at\$kind\licenses\$f" | Should -Exist }
        }
        & $Ask "`$(Import-Module '$w\zip\wintelefluxana\scripts\Wtf.Common.psm1'; `$c = Confirm-CollectorPackage -Path '$w\zip\wintelefluxana\$kind' -Kind $kind; `"`$(`$c.Trust)`$(`$c.Problem)`")" | Should -Be '[signed]' -Because 'no -AllowUntrusted switch was given'
        (Confirm-CollectorPackage -Path "$w\zip\wintelefluxana\$kind" -Kind $kind).Problem | Should -Match 'no valid signature' -Because 'here nothing makes the test certificate a trusted one'
    }
    It 'get.ps1, the SBOM and the notes are the ones of that ZIP' {
        $hash = (Get-FileHash $zip).Hash.ToLower()
        [IO.File]::ReadAllText("$w\done\release\files\get.ps1") | Should -Match "\`$ownSha256 = '$hash'"
        $bom = [IO.File]::ReadAllText("$w\done\release\files\wintelefluxana-$v.sbom.cdx.json") | ConvertFrom-Json
        $bom.metadata.component.hashes[0].content | Should -Be $hash
        @($bom.components | Where-Object name -eq 'wtf-app')[0].hashes[0].content | Should -Be (Get-FileHash "$w\sig\app\wintelefluxana.exe").Hash.ToLower()
        [IO.File]::ReadAllText("$w\done\release\files\wintelefluxana-$v.notes.md") | Should -Match "(?s)so are the programs, here and in the ZIP.*must equal: $hash"
    }
    It 'the files in the ZIP other than the programs are the ones of the build CI compares, scripts unsigned' {
        $before = Get-ChildItem "$w\release\wintelefluxana-$v" -Recurse -File -Force
        foreach ($f in $before) { (Get-FileHash -LiteralPath "$w\zip\wintelefluxana\$($f.FullName.Substring("$w\release\wintelefluxana-$v\".Length))").Hash | Should -Be (Get-FileHash -LiteralPath $f.FullName).Hash }
        @(Get-ChildItem "$w\zip\wintelefluxana" -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\wintelefluxana\\(app|collector)\\' }).Count | Should -Be @($before).Count
    }
    It 'a later attempt makes the same ZIP from the package that was kept' {
        $o = & $Child "& '$($script:Repo)\tools\Build-SignedRelease.ps1' -Msi '$w\done\verified\files\wintelefluxana-$v.msi' -Version $v -Program app, collector -OutDir '$w\again' -SkipSmokeTest" -Trusted
        "$w\again\wintelefluxana-$v.zip" | Should -Exist -Because $o
        foreach ($n in "wintelefluxana-$v.zip", 'get.ps1', "wintelefluxana-$v.sbom.cdx.json") { (Get-FileHash "$w\again\$n").Hash | Should -Be (Get-FileHash "$w\done\release\files\$n").Hash -Because $n }
    }
    It 'takes a package found from an earlier attempt without building its programs again, only for this commit and with both' {
        $check = "Get-ReleaseMsiProblem -Path '$signedMsi' -Payload '$plain' -Version $v"
        & $Ask "$check -Program app, collector -Sha $sha" | Should -Be '[]'
        & $Ask "$check -Program app, collector -Sha $('a' * 40)" | Should -Match "the app: it was built from commit '$($sha.Substring(0, 7))', not a{40}"
        & $Ask "$check -Program app -Sha $sha" | Should -Match 'it installs collector/.*which the release does not have'
        & $Ask "$check -Sha $sha" | Should -Match 'it installs app/.*which the release does not have'
    }
    It 'a program is known by what its signed executable says, not by its manifest' {
        Copy-Item "$w\installed\app" "$w\relabelled" -Recurse
        $m = "$w\relabelled\app-manifest.json"; [IO.File]::WriteAllText($m, [IO.File]::ReadAllText($m).Replace('"version": "99.0.2"', '"version": "99.0.3"'))
        & $Ask "Get-SignedProgramProblem -Package '$w\relabelled' -Kind app -Version 99.0.3 -Sha $sha" | Should -Match "says it is '99\.0\.2\+"
    }
    It 'a signed program that is not the built one plus a signature is refused, with a valid signature too' {
        $other = New-SingleFileDouble -Dir "$w\other-app" -Kind app -Version $v -Commit $sha.Substring(0, 7)      # another build: other bytes
        Add-TestSignature "$other\wintelefluxana.exe"
        Import-Module (Join-Path $script:Repo 'tools\CollectorPackage.psm1')
        $null = Write-CollectorManifest -Package $other -Version $v -Commit $sha.Substring(0, 7) -Runtime 'double single-file' -Kind app
        & $Ask "Get-SignedProgramProblem -Package '$other' -Kind app -Version $v -Sha $sha" | Should -Be '[]'
        & $Ask "Get-SignedProgramProblem -Package '$other' -Kind app -Version $v -Sha $sha -Unsigned '$payload\app'" | Should -Match 'not the built one with a signature added'
    }
    It 'a ZIP does not go with the package when <case>' -ForEach @(
        @{ case = 'it has no programs'; do = { param($d) foreach ($k in 'app', 'collector') { [IO.Directory]::Delete("$d\$k", $true) } }; say = "its programs are '', not 'app, collector'" }
        @{ case = 'one program is missing'; do = { param($d) [IO.Directory]::Delete("$d\collector", $true) }; say = "its programs are 'app', not 'app, collector'" }
        @{ case = 'its program is unsigned'; do = { param($d) [IO.Directory]::Delete("$d\app", $true); Copy-Item "$script:payload\app" "$d\app" -Recurse }; say = 'the app: it is not an app release this installer trusts' }
        @{ case = 'a script differs'; do = { param($d) [IO.File]::AppendAllText("$d\install.ps1", "#`n") }; say = 'install\.ps1: it differs from the unsigned script' }
        @{ case = 'it has a file more'; do = { param($d) [IO.File]::WriteAllText("$d\more.txt", 'x') }; say = 'it has more\.txt' }
        @{ case = 'it lacks a file'; do = { param($d) [IO.File]::Delete("$d\licenses\MPL-2.0.txt") }; say = 'it lacks licenses/MPL-2\.0\.txt' }
    ) {
        $d = "$w\zip-$([guid]::NewGuid().ToString('N').Substring(0, 6))"; Copy-Item "$w\zip" $d -Recurse
        & $do "$d\wintelefluxana"
        Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::CreateFromDirectory($d, "$d.zip")
        & $Ask "Get-ReleaseZipProblem -Zip '$d.zip' -Msi '$signedMsi' -Program app, collector" | Should -Match $say
    }
    It 'and the ZIP the workflow made does' { & $Ask "Get-ReleaseZipProblem -Zip '$zip' -Msi '$signedMsi' -Program app, collector" | Should -Be '[]' }
    It 'the signed package is the built one plus its signature, and each other pair is not' {
        Get-SignedMsiCopyProblem -Unsigned $msi -Signed $signedMsi | Should -BeNullOrEmpty
        Get-SignedMsiCopyProblem -Unsigned $msi -Signed $msi | Should -Match 'carries no signature'
        Get-SignedMsiCopyProblem -Unsigned $signedMsi -Signed $signedMsi | Should -Match 'already carries'
    }
    It 'a package with one changed value, then signed, is not the built one' {
        $x = "$w\changed.msi"; [IO.File]::Copy($msi, $x)
        $i = New-Object -ComObject WindowsInstaller.Installer
        $call = { param($o, $n, $a) $o.GetType().InvokeMember($n, 'InvokeMethod', $null, $o, [object[]]$a) }
        $db = & $call $i 'OpenDatabase' @($x, [int]1)
        $q = & $call $db 'OpenView' @("UPDATE ``Property`` SET ``Value``='x' WHERE ``Property``='ARPCONTACT' OR ``Property``='Manufacturer'")
        $null = & $call $q 'Execute' @(); $null = & $call $q 'Close' @(); $null = & $call $db 'Commit' @()
        foreach ($o in $q, $db, $i) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($o) }
        Add-TestSignature $x
        Get-SignedMsiCopyProblem -Unsigned $msi -Signed $x | Should -Match 'more than its signature'
    }
    It 'holds exactly the release''s files, with signed scripts and programs, and is this version''s product' {
        & $Ask "Get-ReleaseMsiProblem -Path '$signedMsi' -Payload '$payload' -Version $v -Sha $sha" | Should -Be '[]'
        & $Ask "Get-ReleaseMsiProblem -Path '$signedMsi' -Payload '$payload' -Version 99.0.3 -Sha $sha" | Should -Match 'ProductVersion'
        $other = "$w\other"; Copy-Item $payload $other -Recurse -Force; [IO.File]::AppendAllText("$other\LICENSE", 'x')
        & $Ask "Get-ReleaseMsiProblem -Path '$signedMsi' -Payload '$other' -Version $v -Sha $sha" | Should -Match 'LICENSE: it is not the release'
    }
    It 'is refused with a signature that is not the project''s' { Get-ReleaseMsiProblem -Path $signedMsi -Payload $payload -Version $v -Sha $sha | Should -Match 'no valid signature' }
    It 'the build job refuses programs and scripts someone else signed, and hands nothing over' {
        & $Child "$buildLine -Sha $sha -HandoffDir '$w\out1'" | Should -Match 'Not packaging the signed app: .*no valid signature'
        & $Child "$buildLine -Sha $('a' * 40) -HandoffDir '$w\out1'" -Trusted | Should -Match 'Not packaging the signed app: it was built from commit'
        Test-Path "$w\out1" | Should -BeFalse
    }
    It 'the last job refuses a package someone else signed, and one that is not the built one' {
        $line = "$completeLine -HandoffDir '$w\out2'"
        & $script:Child "$line -SignedMsi '$w\signed-msi' -SignedMsiSha256 $sSha" | Should -Match "not this release's: it has no valid signature"
        & $script:Child "$line -SignedMsi '$w\built\msi' -SignedMsiSha256 $uSha" -Trusted | Should -Match 'carries no signature'
        & $script:Child "$line -SignedMsi '$w\signed-msi' -SignedMsiSha256 $uSha" -Trusted | Should -Match 'not the ones the job before made'
        Test-Path "$w\out2" | Should -BeFalse
    }
}
