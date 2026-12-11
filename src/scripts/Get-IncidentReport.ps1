<#
.SYNOPSIS
Builds an incident report for a crash, freeze or reboot: what was recorded around that time,
and what it is (and is not) consistent with.

.DESCRIPTION
Collects, for one PC and a time window around the incident:
- data coverage (can the data be trusted for that window?), and whether Windows restarted;
- Windows events (GPU driver faults, timeouts, WHEA, unexpected restarts, app crashes);
- peaks and lows: temperatures, power, 12 V rails, commit charge, VRAM, throttling, PCIe recoveries, WireView;
- configuration changes and notes in the 7 days before;
then applies documented rules to list findings. Each finding separates EVIDENCE (measured) from
INFERENCE (what it is consistent with). It never claims a definite cause.

Data quality is reported, not hidden: failed queries, row limits that were reached, and coverage
for each source (Telegraf and HWiNFO, by their polling intervals). GPU values say which GPU.

Output: Markdown (and JSON) report; -Bundle adds a ZIP with the events as CSV and a manifest of
the files with SHA-256 hashes. -Redact removes the host name, user names in paths, e-mail/IP
addresses, GPU UUIDs and drive serial numbers from every output, for sharing in a forum or issue;
the result is checked for leftovers before anything is written.

.EXAMPLE
.\scripts\Get-IncidentReport.ps1 -Time '2026-12-08 21:14'
.\scripts\Get-IncidentReport.ps1 -Time '2026-12-08 21:14' -Before 30 -After 5 -Redact -Bundle
.\scripts\Get-IncidentReport.ps1 -Start '2026-12-08 20:00' -End '2026-12-08 22:00' -HostName GAMING-PC
#>
[CmdletBinding(DefaultParameterSetName = 'Around')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Around')][datetime]$Time,
    [Parameter(ParameterSetName = 'Around')][ValidateRange(1, 1440)][int]$Before = 15,    # minutes before -Time
    [Parameter(ParameterSetName = 'Around')][ValidateRange(0, 1440)][int]$After = 5,      # minutes after -Time
    [Parameter(Mandatory, ParameterSetName = 'Range')][datetime]$Start,
    [Parameter(Mandatory, ParameterSetName = 'Range')][datetime]$End,
    [string]$HostName = $env:COMPUTERNAME,
    [string]$OutDir,                         # default: %ProgramData%\wintelefluxana\incidents (admin-only) for an install, else .\output\incidents
    [switch]$Redact,
    [string[]]$RedactWords = @(),            # more words to redact (with -Redact): Export-Diagnostics passes this PC's identifiers
    [switch]$OmitFreeText,                   # leave out event messages and the titles and text of changes and notes (shareable exports)
    [switch]$Bundle,
    [ValidateRange(1, 3600)][int]$IntervalSeconds,            # Telegraf interval (default: from the install, else 10 s)
    [ValidateRange(0.1, 600)][double]$HwinfoIntervalSeconds,  # HWiNFO interval (default: from the install, else 1 s)
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Incident.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force
if ($PSCmdlet.ParameterSetName -eq 'Around') { $Start = $Time.AddMinutes(-$Before); $End = $Time.AddMinutes($After); $focus = $Time } else { $focus = $null }
if ($End -le $Start) { throw '-End must be after -Start.' }
if (-not $OutDir) {
    # Reports of an installed copy go to an admin-only folder: the setup folder's output is readable by every user.
    $mfDefault = try { Read-WtfManifest } catch { $null }
    $installRoot = if ($mfDefault -and $mfDefault.paths -and $mfDefault.paths.installRoot) { [IO.Path]::GetFullPath("$($mfDefault.paths.installRoot)").TrimEnd('\') + '\' } else { $null }
    if ($installRoot -and ([IO.Path]::GetFullPath($PSScriptRoot) + '\').StartsWith($installRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $OutDir = Join-Path "$($mfDefault.paths.dataRoot)" 'incidents'
        $why = New-ProtectedInstallDirectory -Path $OutDir
        if ($why) { throw "The reports folder $OutDir is not protected: $why. Pass -OutDir." }
    } else { $OutDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'output\incidents' }
}
$conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token

$iso = { param([datetime]$d) "'" + $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + "'" }
$h = ConvertTo-InfluxQLString $HostName
$win = """host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End)"
# Every query is named: a FAILED query is reported as such (value unknown), never as "no data".
$failed = New-Object System.Collections.Generic.List[string]
function Q([string]$name, [string]$q) { try { Invoke-WtfQuery -Connection $conn -Query $q } catch { $failed.Add($name); Write-Verbose "Query $name failed ($q): $_"; $null } }
function V([string]$name, [string]$q) { $r = Q $name $q; if ($r -and $r.series) { $v = $r.series[0].values[0][1]; if ($null -ne $v) { return [math]::Round([double]$v, 2) } }; $null }
function ToLocal($t) { if ($t -is [datetime]) { $t.ToLocalTime() } else { [datetime]::Parse("$t", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } }
function ToUtc($t) { if ($t -is [datetime]) { $t.ToUniversalTime() } else { [DateTimeOffset]::Parse("$t", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } }

# Polling intervals: parameters, else the install manifest (readable when elevated), else defaults.
$mf = try { Read-WtfManifest } catch { $null }
if (-not $IntervalSeconds) { $IntervalSeconds = if ($mf -and $mf.settings.interval) { [math]::Max(1, [int](ConvertTo-IntervalSeconds $mf.settings.interval)) } else { 10 } }
if (-not $HwinfoIntervalSeconds) { $HwinfoIntervalSeconds = if ($mf -and $mf.settings.hwinfoInterval) { ConvertTo-IntervalSeconds $mf.settings.hwinfoInterval } else { 1 } }

Write-Host "Collecting data for $HostName, $($Start.ToString('yyyy-MM-dd HH:mm')) - $($End.ToString('HH:mm'))..."
# ---- coverage per source (Telegraf's own system metrics, and HWiNFO), by polling interval
$coverageDetail = New-Object System.Collections.Generic.List[string]
$coverageBySource = [ordered]@{}
foreach ($src in @(
        @{ Name = 'Windows (Telegraf)'; Iv = [double]$IntervalSeconds; Q = "SELECT count(""System_Up_Time"") FROM ""win_system"" WHERE $win GROUP BY time(__IV__) fill(none)" }
        @{ Name = 'HWiNFO'; Iv = [double]$HwinfoIntervalSeconds; Q = "SELECT count(""temp"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /^CPU \[#0\]: / AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/ GROUP BY time(__IV__) fill(none)" })) {
    $ms = [int][math]::Round($src.Iv * 1000)
    $r = Q "coverage $($src.Name)" ($src.Q -replace '__IV__', "${ms}ms")
    if ($failed -contains "coverage $($src.Name)") { $coverageDetail.Add("$($src.Name): unknown (query failed)"); continue }
    $buckets = @(ConvertFrom-InfluxSeries $r | Where-Object { $_.count -gt 0 } | ForEach-Object { ToUtc $_.time })
    $c = Get-BucketCoverage -BucketTimes $buckets -Start $Start -End $End -IntervalSec $src.Iv
    $coverageBySource[$src.Name] = $c
    $coverageDetail.Add("$($src.Name): $($c.coverage_pct)% of $($src.Iv) s intervals$(if ($c.largest_gap_s -gt 2 * $src.Iv) { ", largest gap $($c.largest_gap_s) s" })")
}
$coverage = if ($coverageBySource.Count) { ($coverageBySource.Values | ForEach-Object { $_.coverage_pct } | Measure-Object -Minimum).Minimum } else { $null }

$restarted = $false
$up = Q 'uptime' "SELECT ""System_Up_Time"" FROM ""win_system"" WHERE ""host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End.AddMinutes(30))"
if ($up -and $up.series) {
    $prev = $null
    foreach ($row in $up.series[0].values) { $v = [double]$row[1]; if ($null -ne $prev -and $v -lt $prev - 60) { $restarted = $true; break }; $prev = $v }
}
# ---- events (window, plus 2 minutes after for boot events). Crash-related sources get their own
# query and a larger limit, so a burst of ordinary application errors cannot push them out.
$truncated = @{}
$evWin = """host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End.AddMinutes(2))"
$keySources = '"Source" =~ /^(nvlddmkm|amdkmdag|amdwddmg|igfx|igfxn|Display|Microsoft-Windows-WHEA-Logger|Microsoft-Windows-Kernel-Power|EventLog|Microsoft-Windows-Kernel-General|User32|Microsoft-Windows-WER-SystemErrorReporting|BugCheck|Application Error|Application Hang)$/'
$rows = @()
foreach ($part in @(@{ Name = 'events (crash-related)'; Where = $keySources; Limit = 1000 }, @{ Name = 'events (other)'; Where = ($keySources -replace '=~', '!~'); Limit = 300 })) {
    $got = @(ConvertFrom-InfluxSeries (Q $part.Name "SELECT ""Source"", ""EventID"", ""LevelText"", ""Message"" FROM ""win_eventlog"" WHERE $evWin AND $($part.Where) ORDER BY time ASC LIMIT $($part.Limit + 1)"))
    if ($got.Count -gt $part.Limit) { $truncated[$part.Name] = $part.Limit; $got = @($got | Select-Object -First $part.Limit) }
    $rows += $got
}
$events = @($rows | ForEach-Object {
    [pscustomobject]@{ Time = ToLocal $_.time; Source = "$($_.Source)"; EventID = "$($_.EventID)"; Level = "$($_.LevelText)"; Category = (Get-IncidentEventCategory -Source "$($_.Source)" -EventId "$($_.EventID)"); Message = "$($_.Message)" }
} | Sort-Object Time)

# ---- metrics. GPU values are queried per GPU and attributed to the GPU they came from.
$gpu = '"sensorName" =~ /^d?GPU \[#\d+\]: /'; $cpu = '"sensorName" =~ /^CPU \[#0\]: /'
$mb = '"sensorName" =~ /\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5})/'
$metrics = @{}; $attribution = @{}; $gpuSensors = @{}
function Read-GpuValue([string]$key, [string]$q, [switch]$Lowest) {
    # Per-sensor query; keeps the extreme value and which sensor (GPU) it came from.
    $r = Q $key "$q GROUP BY ""sensorName"""
    $best = $null
    foreach ($s in @(if ($r) { $r.series })) {
        if (-not $s -or $null -eq $s.values[0][1]) { continue }
        $v = [math]::Round([double]$s.values[0][1], 2); $name = "$($s.tags.sensorName)" -replace ':\s*$', ''
        $gpuSensors[$name] = $true
        if ($null -eq $best -or ($Lowest -and $v -lt $best.V) -or (-not $Lowest -and $v -gt $best.V)) { $best = @{ V = $v; S = $name } }
    }
    if ($best) { $metrics[$key] = $best.V; $attribution[$key] = $best.S }
}
Read-GpuValue gpu_temp_max_c "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Temperature'"
Read-GpuValue gpu_hotspot_max_c "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU Hot ?Spot Temperature$/"
Read-GpuValue gpu_memjunction_max_c "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Memory Junction Temperature'"
Read-GpuValue gpu_power_max_w "SELECT max(""power"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/"
Read-GpuValue gpu_12v_min_v "SELECT min(""volt"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU 12VHPWR Voltage$|^GPU 16-pin HVPWR Voltage$|^GPU PCIe \+12V Input Voltage$/" -Lowest
Read-GpuValue vram_max_pct "SELECT max(""usage"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Memory Usage'"
Read-GpuValue gpu_thermal_limit_pct "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'Performance Limit - Thermal'"
$more = [ordered]@{
    cpu_temp_max_c     = "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/"
    board_12v_min_v    = "SELECT min(""volt"") FROM ""hwinfo"" WHERE $win AND $mb AND ""readingName"" =~ /^\+?12V$/"
    commit_max_pct     = "SELECT max(""other"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /^System: / AND ""readingName"" = 'Virtual Memory Load'"
    cpu_throttle_pct   = "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $win AND $cpu AND ""readingName"" =~ /^Thermal Throttling \(HTC\)$|^Core Thermal Throttling$|^Package\/Ring Thermal Throttling$/"    # Intel: package/ring flag (per-core flags are in the dashboard)
    pcie_under_load    = "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $win"
    pcie_other         = "SELECT sum(""recoveries"") - sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $win"
    wireview_pin_max_a = "SELECT max(""current"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /(?i)wireview/ AND ""readingName"" =~ /(?i)pin/"
}
foreach ($k in $more.Keys) { $v = V $k $more[$k]; if ($null -ne $v) { $metrics[$k] = $v } }
# NVIDIA power limit / slowdown temperature: only used for the GPU they belong to. nvidia-smi and
# HWiNFO number GPUs differently, so they are paired by name, and only when the pairing is unique.
$nv = Q 'nvidia_smi limits' "SELECT last(""power_limit""), last(""temperature_slow_threshold"") FROM ""nvidia_smi"" WHERE $win GROUP BY ""name"""
$nvSeries = @(@(if ($nv) { $nv.series }) | Where-Object { $_ })
foreach ($s in $nvSeries) {
    $match = @($gpuSensors.Keys | Where-Object { $_ -like "*$($s.tags.name)*" })
    $twins = @($nvSeries | Where-Object { $_.tags.name -eq $s.tags.name })
    if ($match.Count -ne 1 -or $twins.Count -ne 1) { continue }
    if ($attribution['gpu_power_max_w'] -eq $match[0] -and $null -ne $s.values[0][1]) { $metrics['gpu_power_limit_w'] = [math]::Round([double]$s.values[0][1], 1) }
    if ($attribution['gpu_temp_max_c'] -eq $match[0] -and $null -ne $s.values[0][2]) { $metrics['gpu_slowdown_c'] = [math]::Round([double]$s.values[0][2], 1) }
}
# Sampled FPS: one application, never an average across apps (same rule as benchmarks).
$r = Q 'sampled_fps' "SELECT mean(""other""), count(""other"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /^PresentMon \[.+\.exe\]$/ AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName"""
$apps = @(foreach ($row in @(ConvertFrom-InfluxSeries $r)) { if ("$($row.sensorName)" -match '^PresentMon \[(.+)\.exe\]$') { [pscustomobject]@{ App = $Matches[1]; Samples = $row.count; Fps = $row.mean } } })
$app = Select-BenchmarkApp -Apps $apps -ExcludePattern ((Get-DefaultPresentMonExclude) -join '|')
if ($app) { $metrics['sampled_fps_avg'] = [math]::Round([double]$app.Fps, 2); $attribution['sampled_fps_avg'] = "$($app.App).exe" }

# ---- changes in the 7 days before
$chWin = """host"" = $h AND time >= $(& $iso $Start.AddDays(-7)) AND time <= $(& $iso $End)"
$changes = @(ConvertFrom-InfluxSeries (Q 'changes' "SELECT ""title"", ""text"", ""category"", ""kind"" FROM ""wtf_annotation"" WHERE $chWin ORDER BY time DESC LIMIT 101") | ForEach-Object {
    [pscustomobject]@{ Time = ToLocal $_.time; Title = "$($_.title)"; Text = "$($_.text)"; Category = "$($_.category)"; Kind = "$($_.kind)" }
})
if ($changes.Count -gt 100) { $truncated['changes'] = 100; $changes = @($changes | Select-Object -First 100) }
if ($OmitFreeText) {
    # Messages, and the titles and text people or programs wrote, are free text: no rule can make them safe to share.
    $events = @($events | ForEach-Object { $_.Message = ''; $_ })
    $changes = @($changes | ForEach-Object { $_.Title = '(title not exported)'; $_.Text = ''; $_ })
}
$findings = Get-IncidentFindings -Events $events -Metrics $metrics -CoveragePct $coverage -Coverage @($coverageDetail) -Restarted $restarted -Changes $changes `
    -QueryFailed @($failed) -Truncated $truncated -Attribution $attribution

# ---- redaction: every free-text field, in every output (Markdown, JSON, CSV, ZIP)
$redactWords = @()
if ($Redact) {
    $serials = @(try { Get-CimInstance Win32_DiskDrive -ErrorAction Stop | ForEach-Object { "$($_.SerialNumber)".Trim(' ', '.', '_') } } catch { @() }) | Where-Object { $_.Length -ge 4 }
    $redactWords = @(@($HostName, $env:COMPUTERNAME, $env:USERNAME) + $serials + @($RedactWords)) | Where-Object { $_ } | Select-Object -Unique
    $events = @($events | ForEach-Object { $_.Message = Protect-IncidentText $_.Message -Words $redactWords; $_ })
    $changes = @($changes | ForEach-Object { $_.Title = Protect-IncidentText $_.Title -Words $redactWords; $_.Text = Protect-IncidentText $_.Text -Words $redactWords; $_ })
    $findings = @($findings | ForEach-Object {
        $_.Title = Protect-IncidentText $_.Title -Words $redactWords
        $_.Evidence = @($_.Evidence | ForEach-Object { Protect-IncidentText $_ -Words $redactWords }); $_ })
    foreach ($k in @($attribution.Keys)) { $attribution[$k] = Protect-IncidentText $attribution[$k] -Words $redactWords }
}
$shownHost = if ($Redact) { '<redacted>' } else { $HostName }

# ---- render
$md = New-Object Collections.Generic.List[string]
$md.Add("# Incident report: $shownHost")
$md.Add('')
$md.Add("- Window: $($Start.ToString('yyyy-MM-dd HH:mm:ss')) to $($End.ToString('yyyy-MM-dd HH:mm:ss')) (local time)$(if ($focus) { "; incident at $($focus.ToString('HH:mm:ss'))" })")
$md.Add("- Telemetry coverage: $(if ($null -ne $coverage) { "$coverage%" } else { 'unknown' }) (lowest source): $($coverageDetail -join '; ')$(if ($restarted) { '; **Windows restarted** in or shortly after the window' })")
if ($failed.Count) { $md.Add("- **Queries failed:** $($failed -join ', ') (those values are unknown)") }
if ($truncated.Count) { $md.Add("- **Row limits reached:** $(($truncated.Keys | Sort-Object | ForEach-Object { "$_ (first $($truncated[$_]))" }) -join ', ')") }
$md.Add("- Generated $((Get-Date).ToString('yyyy-MM-dd HH:mm')) by wintelefluxana $(Get-WtfVersion)$(if ($Redact) { '; redacted' })")
$md.Add('')
$md.Add('> Evidence = what was measured. Inference = what that is consistent with. Neither is a diagnosis: use them to decide what to test next.')
$md.Add('')
$md.Add('## Findings')
$md.Add('')
foreach ($x in $findings) {
    $md.Add("### [$($x.Severity.ToUpper())] $($x.Title)")
    $md.Add(''); $md.Add('**Evidence**'); $md.Add('')
    foreach ($e in $x.Evidence) { $md.Add("- $e") }
    $md.Add(''); $md.Add("**Inference:** $($x.Inference)")
    if (@($x.NextSteps).Count) { $md.Add(''); $md.Add('**Next steps**'); $md.Add(''); foreach ($s in $x.NextSteps) { $md.Add("- $s") } }
    $md.Add('')
}
$md.Add('## Measurements in the window'); $md.Add('')
if ($metrics.Count) {
    $md.Add('| Measurement | Value | Source |'); $md.Add('|---|---:|---|')
    foreach ($k in ($metrics.Keys | Sort-Object)) { $md.Add("| $k | $($metrics[$k]) | $(if ($attribution.ContainsKey($k)) { $attribution[$k] -replace '\|', '/' }) |") }
} else { $md.Add('No HWiNFO measurements in this window.') }
$md.Add(''); $md.Add("## Windows events ($($events.Count))"); $md.Add('')
if ($events.Count) {
    $md.Add('| Time | Category | Source | ID | Level | Message |'); $md.Add('|---|---|---|---|---|---|')
    foreach ($e in $events) { $msg = (("$($e.Message)" -replace '\s+', ' ') -replace '\|', '/'); if ($msg.Length -gt 160) { $msg = $msg.Substring(0, 157) + '...' }; $md.Add("| $($e.Time.ToString('HH:mm:ss')) | $($e.Category) | $($e.Source) | $($e.EventID) | $($e.Level) | $msg |") }
} else { $md.Add('None recorded.') }
$md.Add(''); $md.Add("## Configuration changes and notes, 7 days before ($($changes.Count))"); $md.Add('')
if ($changes.Count) { foreach ($c in $changes) { $md.Add("- $($c.Time.ToString('yyyy-MM-dd HH:mm')) [$($c.Kind)/$($c.Category)] $($c.Title)$(if ($c.Text) { ": $($c.Text)" })") } } else { $md.Add('None recorded.') }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$base = Join-Path $OutDir ('incident-{0}-{1:yyyyMMdd-HHmm}' -f $(if ($Redact) { 'redacted' } else { $HostName -replace '[^A-Za-z0-9_-]', '_' }), $(if ($focus) { $focus } else { $Start }))
$utf8 = New-Object Text.UTF8Encoding $false
$files = [ordered]@{}
$files["$base.md"] = ($md -join "`n") + "`n"
$json = [ordered]@{ host = $shownHost; start = $Start.ToString('o'); end = $End.ToString('o'); incident = $(if ($focus) { $focus.ToString('o') }); coveragePct = $coverage
    coverage = @($coverageDetail); queriesFailed = @($failed); truncated = $truncated; restarted = $restarted; metrics = $metrics; attribution = $attribution
    events = $events; changes = $changes; findings = $findings; redacted = [bool]$Redact; version = (Get-WtfVersion) }
$files["$base.json"] = $json | ConvertTo-Json -Depth 6
if ($Bundle) {
    $files["$base-events.csv"] = (@($events | Select-Object @{ n = 'Time'; e = { $_.Time.ToString('o') } }, Category, Source, EventID, Level, Message | ConvertTo-Csv -NoTypeInformation) -join "`r`n") + "`r`n"
}
# A redacted report is checked as a whole before anything is written: nothing is kept if it leaks.
if ($Redact) {
    foreach ($p in @($files.Keys)) {
        $leaks = @(Find-UnredactedText -Text $files[$p] -Words $redactWords)
        if ($leaks.Count) { throw "Redaction check failed for $(Split-Path -Leaf $p) ($($leaks -join ', ')); no report written. Please report this as a bug." }
    }
}
foreach ($p in $files.Keys) { [IO.File]::WriteAllText($p, $files[$p], $utf8) }
$outputs = @($files.Keys)
if ($Bundle) {
    # The bundle lists its contents with hashes, so a recipient can see what it holds and that it is complete.
    $bundleManifest = [ordered]@{ product = 'wintelefluxana'; kind = 'incident-report'; version = (Get-WtfVersion); generated = (Get-Date).ToString('o'); redacted = [bool]$Redact
        files = @($files.Keys | ForEach-Object { [ordered]@{ name = (Split-Path -Leaf $_); bytes = (Get-Item -LiteralPath $_).Length; sha256 = (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant() } }) }
    $mfPath = "$base-manifest.json"
    [IO.File]::WriteAllText($mfPath, ($bundleManifest | ConvertTo-Json -Depth 4), $utf8)
    Compress-Archive -LiteralPath (@($files.Keys) + $mfPath) -DestinationPath "$base.zip" -Force
    [IO.File]::Delete($mfPath)
    $outputs += "$base.zip"
}
Write-Host ''
foreach ($x in $findings) { Write-Host ("[{0}] {1}" -f $x.Severity.ToUpper(), $x.Title) -ForegroundColor $(switch ($x.Severity) { 'high' { 'Red' } 'medium' { 'Yellow' } default { 'Gray' } }) }
Write-Host ''; $outputs | ForEach-Object { Write-Host "Written: $_" }
if (-not $Redact) { Write-Host 'Before sharing the report, create it with -Redact.' -ForegroundColor DarkGray }
