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

Output: Markdown (and JSON) report; -Bundle adds a ZIP with the events as CSV. -Redact removes
the host name, user names in paths, e-mail/IP addresses, GPU UUIDs and drive serial numbers, for
sharing in a forum or issue.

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
    [string]$OutDir,                         # default: .\output\incidents next to the scripts
    [switch]$Redact,
    [switch]$Bundle,
    [ValidateRange(1, 3600)][int]$IntervalSeconds = 10,     # Telegraf interval, for the coverage estimate
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Incident.psm1') -Force
if ($PSCmdlet.ParameterSetName -eq 'Around') { $Start = $Time.AddMinutes(-$Before); $End = $Time.AddMinutes($After); $focus = $Time } else { $focus = $null }
if ($End -le $Start) { throw '-End must be after -Start.' }
if (-not $OutDir) { $OutDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'output\incidents' }
$conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token

$iso = { param([datetime]$d) "'" + $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + "'" }
$h = ConvertTo-InfluxQLString $HostName
$win = """host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End)"
function Q([string]$q) { try { Invoke-WtfQuery -Connection $conn -Query $q } catch { Write-Verbose "Query failed ($q): $_"; $null } }
function V([string]$q) { $r = Q $q; if ($r -and $r.series) { $v = $r.series[0].values[0][1]; if ($null -ne $v) { return [math]::Round([double]$v, 2) } }; $null }
function ToLocal($t) { if ($t -is [datetime]) { $t.ToLocalTime() } else { [datetime]::Parse("$t", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } }

Write-Host "Collecting data for $HostName, $($Start.ToString('yyyy-MM-dd HH:mm')) - $($End.ToString('HH:mm'))..."
# ---- coverage and restart
$expected = [math]::Max(1, [math]::Floor(($End - $Start).TotalSeconds / $IntervalSeconds))
$samples = V "SELECT count(""System_Up_Time"") FROM ""win_system"" WHERE $win"
$coverage = if ($null -ne $samples) { [math]::Min(100, [math]::Round(100 * $samples / $expected, 1)) } else { 0 }
$restarted = $false
$up = Q "SELECT ""System_Up_Time"" FROM ""win_system"" WHERE ""host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End.AddMinutes(30))"
if ($up -and $up.series) {
    $prev = $null
    foreach ($row in $up.series[0].values) { $v = [double]$row[1]; if ($null -ne $prev -and $v -lt $prev - 60) { $restarted = $true; break }; $prev = $v }
}
# ---- events (window, plus 2 minutes after for boot events)
$evWin = """host"" = $h AND time >= $(& $iso $Start) AND time <= $(& $iso $End.AddMinutes(2))"
$events = @(ConvertFrom-InfluxSeries (Q "SELECT ""Source"", ""EventID"", ""LevelText"", ""Message"" FROM ""win_eventlog"" WHERE $evWin ORDER BY time ASC LIMIT 500") | ForEach-Object {
    [pscustomobject]@{ Time = ToLocal $_.time; Source = "$($_.Source)"; EventID = "$($_.EventID)"; Level = "$($_.LevelText)"; Category = (Get-IncidentEventCategory -Source "$($_.Source)" -EventId "$($_.EventID)"); Message = "$($_.Message)" }
})
# ---- metrics
$gpu = '"sensorName" =~ /^d?GPU \[#\d+\]: /'; $cpu = '"sensorName" =~ /^CPU \[#0\]: /'
$mb = '"sensorName" =~ /\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5})/'
$metrics = @{
    gpu_temp_max_c        = V "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Temperature'"
    gpu_hotspot_max_c     = V "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU Hot ?Spot Temperature$/"
    gpu_memjunction_max_c = V "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Memory Junction Temperature'"
    gpu_power_max_w       = V "SELECT max(""power"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/"
    gpu_power_limit_w     = V "SELECT last(""power_limit"") FROM ""nvidia_smi"" WHERE $win"
    gpu_slowdown_c        = V "SELECT last(""temperature_slow_threshold"") FROM ""nvidia_smi"" WHERE $win"
    cpu_temp_max_c        = V "SELECT max(""temp"") FROM ""hwinfo"" WHERE $win AND $cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/"
    board_12v_min_v       = V "SELECT min(""volt"") FROM ""hwinfo"" WHERE $win AND $mb AND ""readingName"" =~ /^\+?12V$/"
    gpu_12v_min_v         = V "SELECT min(""volt"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" =~ /^GPU 12VHPWR Voltage$|^GPU 16-pin HVPWR Voltage$|^GPU PCIe \+12V Input Voltage$/"
    commit_max_pct        = V "SELECT max(""other"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /^System: / AND ""readingName"" = 'Virtual Memory Load'"
    vram_max_pct          = V "SELECT max(""usage"") FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'GPU Memory Usage'"
    gpu_thermal_limit_pct = V "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $win AND $gpu AND ""readingName"" = 'Performance Limit - Thermal'"
    cpu_throttle_pct      = V "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $win AND $cpu AND ""readingName"" =~ /^Thermal Throttling \(HTC\)$|^Core Thermal Throttling$/"
    pcie_under_load       = V "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $win"
    pcie_other            = V "SELECT sum(""recoveries"") - sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $win"
    wireview_pin_max_a    = V "SELECT max(""current"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /(?i)wireview/ AND ""readingName"" =~ /(?i)pin/"
    sampled_fps_avg       = V "SELECT mean(""other"") FROM ""hwinfo"" WHERE $win AND ""sensorName"" =~ /^PresentMon \[/ AND ""readingName"" = 'Framerate Presented (avg)'"
}
foreach ($k in @($metrics.Keys)) { if ($null -eq $metrics[$k]) { $metrics.Remove($k) } }
# ---- changes in the 7 days before
$chWin = """host"" = $h AND time >= $(& $iso $Start.AddDays(-7)) AND time <= $(& $iso $End)"
$changes = @(ConvertFrom-InfluxSeries (Q "SELECT ""title"", ""text"", ""category"", ""kind"" FROM ""wtf_annotation"" WHERE $chWin ORDER BY time DESC LIMIT 50") | ForEach-Object {
    [pscustomobject]@{ Time = ToLocal $_.time; Title = "$($_.title)"; Text = "$($_.text)"; Category = "$($_.category)"; Kind = "$($_.kind)" }
})
$findings = Get-IncidentFindings -Events $events -Metrics $metrics -CoveragePct $coverage -Restarted $restarted -Changes $changes

# ---- redaction
$redactWords = @()
if ($Redact) {
    $redactWords = @($HostName, $env:COMPUTERNAME, $env:USERNAME) | Where-Object { $_ } | Select-Object -Unique
    $events = @($events | ForEach-Object { $_.Message = Protect-IncidentText $_.Message -Words $redactWords; $_ })
    $changes = @($changes | ForEach-Object { $_.Title = Protect-IncidentText $_.Title -Words $redactWords; $_.Text = Protect-IncidentText $_.Text -Words $redactWords; $_ })
    $findings = @($findings | ForEach-Object { $_.Evidence = @($_.Evidence | ForEach-Object { Protect-IncidentText $_ -Words $redactWords }); $_ })
}
$shownHost = if ($Redact) { '<redacted>' } else { $HostName }

# ---- render
$md = New-Object Collections.Generic.List[string]
$md.Add("# Incident report: $shownHost")
$md.Add('')
$md.Add("- Window: $($Start.ToString('yyyy-MM-dd HH:mm:ss')) to $($End.ToString('yyyy-MM-dd HH:mm:ss')) (local time)$(if ($focus) { "; incident at $($focus.ToString('HH:mm:ss'))" })")
$md.Add("- Telemetry coverage: $coverage% of the window$(if ($restarted) { '; **Windows restarted** in or shortly after the window' })")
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
if ($metrics.Count) { $md.Add('| Measurement | Value |'); $md.Add('|---|---:|'); foreach ($k in ($metrics.Keys | Sort-Object)) { $md.Add("| $k | $($metrics[$k]) |") } }
else { $md.Add('No HWiNFO measurements in this window.') }
$md.Add(''); $md.Add("## Windows events ($($events.Count))"); $md.Add('')
if ($events.Count) {
    $md.Add('| Time | Category | Source | ID | Level | Message |'); $md.Add('|---|---|---|---|---|---|')
    foreach ($e in $events) { $msg = (("$($e.Message)" -replace '\s+', ' ') -replace '\|', '/'); if ($msg.Length -gt 160) { $msg = $msg.Substring(0, 157) + '...' }; $md.Add("| $($e.Time.ToString('HH:mm:ss')) | $($e.Category) | $($e.Source) | $($e.EventID) | $($e.Level) | $msg |") }
} else { $md.Add('None recorded.') }
$md.Add(''); $md.Add("## Configuration changes and notes, 7 days before ($($changes.Count))"); $md.Add('')
if ($changes.Count) { foreach ($c in $changes) { $md.Add("- $($c.Time.ToString('yyyy-MM-dd HH:mm')) [$($c.Kind)/$($c.Category)] $($c.Title)$(if ($c.Text) { ": $($c.Text)" })") } } else { $md.Add('None recorded.') }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$base = Join-Path $OutDir ('incident-{0}-{1:yyyyMMdd-HHmm}' -f $(if ($Redact) { 'redacted' } else { $HostName -replace '[^A-Za-z0-9_-]', '_' }), $(if ($focus) { $focus } else { $Start }))
[IO.File]::WriteAllText("$base.md", ($md -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
$json = [ordered]@{ host = $shownHost; start = $Start.ToString('o'); end = $End.ToString('o'); incident = $(if ($focus) { $focus.ToString('o') }); coveragePct = $coverage
    restarted = $restarted; metrics = $metrics; events = $events; changes = $changes; findings = $findings; redacted = [bool]$Redact; version = (Get-WtfVersion) }
[IO.File]::WriteAllText("$base.json", ($json | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))
$outputs = @("$base.md", "$base.json")
if ($Bundle) {
    $events | Select-Object @{ n = 'Time'; e = { $_.Time.ToString('o') } }, Category, Source, EventID, Level, Message | Export-Csv -LiteralPath "$base-events.csv" -NoTypeInformation -Encoding UTF8
    Compress-Archive -LiteralPath "$base.md", "$base.json", "$base-events.csv" -DestinationPath "$base.zip" -Force
    $outputs += "$base.zip"
}
Write-Host ''
foreach ($x in $findings) { Write-Host ("[{0}] {1}" -f $x.Severity.ToUpper(), $x.Title) -ForegroundColor $(switch ($x.Severity) { 'high' { 'Red' } 'medium' { 'Yellow' } default { 'Gray' } }) }
Write-Host ''; $outputs | ForEach-Object { Write-Host "Written: $_" }
if (-not $Redact) { Write-Host 'Before sharing the report, create it with -Redact.' -ForegroundColor DarkGray }
