<#
.SYNOPSIS
Optional Grafana alert rules for the conditions that matter for a gaming PC: crash-related
Windows events, temperatures at their limit, 12 V rail dips, PCIe recoveries under load and
telemetry being dropped. Writes a Grafana provisioning file, or pushes the rules to Grafana.

.DESCRIPTION
Nothing is alerted unless you set this up: alerting is opt-in. Rules are per PC (one alert per
host). No data means OK, because a PC that is off is not a problem; a missing data source or
a failing query shows as an error in Grafana. The exception is the opt-in 'collector offline'
rule (-ExpectOnline), for PCs that should always be on.

One set of rules covers 1.x and 2.0 PCs on the same server. Where the two store a reading
differently (1.x in hwinfo, 2.0 in wtf_sensor and wtf_collector_health) there is a second rule,
titled "(2.0)", with the same thresholds; -Exclude takes both out by the one name. The event and
Telegraf rules read the same data for both. 'pcie-under-load' has no 2.0 rule: 2.0 does not record it.

Rules go to the "wintelefluxana" folder, group "PC health", and use Grafana's default
notification policy: configure where alerts go (e-mail, Discord, Home Assistant webhook...) in
Grafana under Alerting > Contact points. See docs/alerting.md.

Two ways to install:
- File: -OutFile writes a provisioning file; copy it to Grafana's provisioning\alerting folder
  and restart Grafana. Provisioned rules are read-only in the UI; change them here.
- API: -GrafanaUrl pushes the rules (folder + rule group, replaced as a whole on every run). They
  stay editable in the UI. Needs a service-account token with the Editor role (-GrafanaToken) or
  an admin login (-GrafanaCredential).

.EXAMPLE
.\scripts\New-GrafanaAlerts.ps1 -DatasourceUid wintelefluxana-pc-metrics -OutFile .\output\wintelefluxana-alerts.yaml
.\scripts\New-GrafanaAlerts.ps1 -GrafanaUrl http://192.168.1.10:3000 -GrafanaToken (Read-Host -AsSecureString) -Datasource 'PC Metrics'
.\scripts\New-GrafanaAlerts.ps1 -GrafanaUrl http://127.0.0.1:3000 -GrafanaCredential (Get-Credential admin) -Exclude telemetry-dropped
#>
[CmdletBinding(DefaultParameterSetName = 'File')]
param(
    [Parameter(ParameterSetName = 'File', Mandatory)][string]$OutFile,
    [Parameter(ParameterSetName = 'File', Mandatory)][Parameter(ParameterSetName = 'Api')][string]$DatasourceUid,
    [Parameter(ParameterSetName = 'Api', Mandatory)][string]$GrafanaUrl,
    [Parameter(ParameterSetName = 'Api')][securestring]$GrafanaToken,
    [Parameter(ParameterSetName = 'Api')][pscredential]$GrafanaCredential,
    [Parameter(ParameterSetName = 'Api')][string]$Datasource = 'PC Metrics',     # name, used to look up the uid
    [string]$HostRegex = '.*',                    # limit to some PCs, e.g. '^GAMING-PC$'
    [ValidateSet('gpu-driver-fault', 'hardware-error', 'unexpected-restart', 'gpu-hot', 'cpu-hot', 'rail-12v', 'pcie-under-load', 'wireview-pin', 'telemetry-dropped',
        'input-errors', 'hwinfo-stopped', 'collector-offline')]
    [string[]]$Exclude = @(),
    [ValidateRange(60, 120)][double]$GpuHotC = 100,
    [ValidateRange(60, 115)][double]$CpuHotC = 95,
    [ValidateRange(10, 12)][double]$Rail12vMinV = 11.4,
    [ValidateRange(5, 12)][double]$WireViewPinA = 9.2,
    [switch]$WireView,                             # add the WireView pin-current rule (needs a WireView Pro II)
    [switch]$ExpectOnline                          # add 'collector offline': for PCs that should always be on (with -HostRegex)
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
$folderUid = 'wintelefluxana'; $folderTitle = 'wintelefluxana'; $group = 'PC health'

# ------------------------------------------------------------------ API connection (to resolve the datasource uid first)
$headers = @{}
if ($PSCmdlet.ParameterSetName -eq 'Api') {
    $GrafanaUrl = (Protect-Url $GrafanaUrl).TrimEnd('/')
    if ($GrafanaToken) { $headers.Authorization = 'Bearer ' + (ConvertFrom-SecureStringPlain $GrafanaToken) }
    elseif ($GrafanaCredential) {
        $u = [uri]$GrafanaUrl      # as New-GrafanaConnection: a token can be withdrawn, a password is worth more
        if ($u.Scheme -ne 'https' -and -not ($u.IsLoopback -or $u.Host -eq 'localhost')) { throw "A Grafana password is sent only over https (or to this PC); $($u.GetLeftPart([UriPartial]::Authority)) is http. Use https, or a service-account token." }
        $headers.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($GrafanaCredential.UserName):$(ConvertFrom-SecureStringPlain $GrafanaCredential.Password)"))
    }
    else { throw 'Pass -GrafanaToken (service account token, Editor role) or -GrafanaCredential.' }
    if (-not $DatasourceUid) {
        try { $DatasourceUid = (Invoke-RestMethod -Uri "$GrafanaUrl/api/datasources/name/$([uri]::EscapeDataString($Datasource))" -Headers $headers -TimeoutSec 30).uid }
        catch { throw "No datasource named '$Datasource' in Grafana (pass -Datasource or -DatasourceUid): $($_.Exception.Message)" }
    }
}

# ------------------------------------------------------------------ rules
$hostF = '"host" =~ /' + $HostRegex.Replace('/', '\/') + '/'
$gpu = '"sensorName" =~ /^d?GPU \[#\d+\]: /'
$crashEvents = @{
    'gpu-driver-fault'   = '"Source" =~ /^(nvlddmkm|amdkmdag|amdwddmg|Display)$/'
    'hardware-error'     = '"Source" = ''Microsoft-Windows-WHEA-Logger'''
    'unexpected-restart' = '("Source" = ''Microsoft-Windows-Kernel-Power'' AND "EventID" = ''41'') OR ("Source" = ''EventLog'' AND "EventID" = ''6008'')'
}
function New-Rule([string]$Id, [string]$Title, [string]$Query, [int]$RangeSeconds, [string]$Reducer, [string]$Op, [double]$Threshold,
                  [string]$For, [string]$Severity, [string]$Summary, [string]$Description, [string]$NoData = 'OK', [int]$IntervalMs = 30000,
                  [string]$UidSuffix = '') {     # a 2.0 rule: a uid of its own under the same rule name (-Exclude, notification policies)
    [ordered]@{
        uid = "wtf-$Id$UidSuffix"; title = $Title; condition = 'C'
        data = @(
            [ordered]@{ refId = 'A'; relativeTimeRange = [ordered]@{ from = $RangeSeconds; to = 0 }; datasourceUid = $DatasourceUid
                model = [ordered]@{ refId = 'A'; query = $Query; rawQuery = $true; resultFormat = 'time_series'; intervalMs = $IntervalMs; maxDataPoints = 43200 } }
            [ordered]@{ refId = 'B'; datasourceUid = '__expr__'; model = [ordered]@{ refId = 'B'; type = 'reduce'; expression = 'A'; reducer = $Reducer; settings = [ordered]@{ mode = 'dropNN' } } }
            [ordered]@{ refId = 'C'; datasourceUid = '__expr__'; model = [ordered]@{ refId = 'C'; type = 'threshold'; expression = 'B'
                conditions = @([ordered]@{ evaluator = [ordered]@{ type = $Op; params = @($Threshold) } }) } }
        )
        noDataState = $NoData; execErrState = 'Error'; for = $For
        annotations = [ordered]@{ summary = $Summary; description = $Description }
        labels = [ordered]@{ severity = $Severity; source = 'wintelefluxana'; rule = $Id }
        isPaused = $false
    }
}
$rules = New-Object Collections.Generic.List[object]
$rules.Add((New-Rule 'gpu-driver-fault' 'GPU driver fault or timeout' "SELECT count(""Message"") FROM ""win_eventlog"" WHERE `$timeFilter AND $hostF AND ($($crashEvents['gpu-driver-fault'])) GROUP BY ""host""" `
    600 'sum' 'gt' 0 '0s' 'critical' '{{ $labels.host }}: GPU driver fault or timeout ({{ $values.B }} in 10 min)' 'The GPU driver reset or reported an error (nvlddmkm/amdkmdag/Display). Common with an unstable GPU overclock/undervolt or a driver/game bug. Open the dashboard at this time, or run Get-IncidentReport.ps1.'))
$rules.Add((New-Rule 'hardware-error' 'Hardware error (WHEA)' "SELECT count(""Message"") FROM ""win_eventlog"" WHERE `$timeFilter AND $hostF AND $($crashEvents['hardware-error']) GROUP BY ""host""" `
    600 'sum' 'gt' 0 '0s' 'warning' '{{ $labels.host }}: WHEA hardware error ({{ $values.B }} in 10 min)' 'Windows logged a hardware error. Often CPU/memory/fabric instability (EXPO/XMP, PBO/Curve Optimizer) or PCIe. One corrected error is not proof of a fault; repeated ones deserve a look.'))
$rules.Add((New-Rule 'unexpected-restart' 'Unexpected restart' "SELECT count(""Message"") FROM ""win_eventlog"" WHERE `$timeFilter AND $hostF AND ($($crashEvents['unexpected-restart'])) GROUP BY ""host""" `
    900 'sum' 'gt' 0 '0s' 'critical' '{{ $labels.host }}: restarted unexpectedly' 'Windows recorded an unclean shutdown (Kernel-Power 41 / EventLog 6008): power loss, a hard hang or a forced power-off. Run Get-IncidentReport.ps1 for the minutes before.'))
$rules.Add((New-Rule 'gpu-hot' 'GPU hot spot or memory at its limit' "SELECT max(""temp"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND $gpu AND ""readingName"" =~ /^GPU Hot ?Spot Temperature$|^GPU Memory Junction Temperature$/ GROUP BY time(30s), ""host"" fill(none)" `
    180 'min' 'gt' ($GpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: GPU hot spot/memory at {{ $values.B }} C' "In every 30-second window of the last 3 minutes, the GPU hot spot or memory junction reached $GpuHotC C or more, and this held for 2 more minutes (about 5 minutes in all). $GpuHotC C is a typical limit, not necessarily this GPU's (set -GpuHotC; see docs/alerting.md). Check fans, airflow and thermal paste/pads."))
$rules.Add((New-Rule 'gpu-hot' 'GPU hot spot or memory at its limit (2.0)' "SELECT max(""value"") FROM ""wtf_sensor"" WHERE `$timeFilter AND $hostF AND ""component"" = 'gpu' AND ""reading"" =~ /^gpu_(hot_spot|memory_junction)_temperature`$/ GROUP BY time(30s), ""host"" fill(none)" `
    180 'min' 'gt' ($GpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: GPU hot spot/memory at {{ $values.B }} C' "In every 30-second window of the last 3 minutes, the GPU hot spot or memory junction reached $GpuHotC C or more, and this held for 2 more minutes (about 5 minutes in all). $GpuHotC C is a typical limit, not necessarily this GPU's (set -GpuHotC; see docs/alerting.md). Check fans, airflow and thermal paste/pads." -UidSuffix '-v2'))
$rules.Add((New-Rule 'cpu-hot' 'CPU at its temperature limit' "SELECT max(""temp"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""sensorName"" =~ /^CPU \[#\d+\]: / AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/ GROUP BY time(30s), ""host"" fill(none)" `
    180 'min' 'gt' ($CpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: CPU at {{ $values.B }} C' "In every 30-second window of the last 3 minutes, the CPU reached $CpuHotC C or more, and this held for 2 more minutes (about 5 minutes in all). Many CPUs run at their limit by design under full load; $CpuHotC C is a typical value, not necessarily this CPU's (set -CpuHotC; see docs/alerting.md). Check cooling if it is new."))
$rules.Add((New-Rule 'cpu-hot' 'CPU at its temperature limit (2.0)' "SELECT max(""value"") FROM ""wtf_sensor"" WHERE `$timeFilter AND $hostF AND ""component"" = 'cpu' AND ""reading"" = 'cpu_package_temperature' GROUP BY time(30s), ""host"" fill(none)" `
    180 'min' 'gt' ($CpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: CPU at {{ $values.B }} C' "In every 30-second window of the last 3 minutes, the CPU reached $CpuHotC C or more, and this held for 2 more minutes (about 5 minutes in all). Many CPUs run at their limit by design under full load; $CpuHotC C is a typical value, not necessarily this CPU's (set -CpuHotC; see docs/alerting.md). Check cooling if it is new." -UidSuffix '-v2'))
$rules.Add((New-Rule 'rail-12v' '12 V rail below the ATX limit' "SELECT min(""volt"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""volt"" > 1 AND (""readingName"" =~ /^\+?12V$/ OR ""readingName"" =~ /^GPU 12VHPWR Voltage$|^GPU 16-pin HVPWR Voltage$|^GPU PCIe \+12V Input Voltage$/) GROUP BY ""host""" `
    120 'min' 'lt' $Rail12vMinV '0s' 'warning' '{{ $labels.host }}: 12 V dropped to {{ $values.B }} V' "A 12 V reading went below $Rail12vMinV V. Can point at a PSU or cable struggling under load; board sensor accuracy varies."))
# 12 V readings in 2.0: the board's and a PSU's +12V, and the GPU's 12 V inputs.
$rules.Add((New-Rule 'rail-12v' '12 V rail below the ATX limit (2.0)' "SELECT min(""value"") FROM ""wtf_sensor"" WHERE `$timeFilter AND $hostF AND ""unit"" = 'volt' AND ""value"" > 1 AND (""rail"" = '12v' OR ""reading"" =~ /^(12v_voltage|gpu_12vhpwr_voltage|gpu_16_pin_hvpwr_voltage|gpu_pcie_12v_input_voltage)`$/) GROUP BY ""host""" `
    120 'min' 'lt' $Rail12vMinV '0s' 'warning' '{{ $labels.host }}: 12 V dropped to {{ $values.B }} V' "A 12 V reading went below $Rail12vMinV V. Can point at a PSU or cable struggling under load; board sensor accuracy varies." -UidSuffix '-v2'))
$rules.Add((New-Rule 'pcie-under-load' 'PCIe link recoveries under load' "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE `$timeFilter AND $hostF GROUP BY ""host""" `
    600 'sum' 'gt' 0 '0s' 'warning' '{{ $labels.host }}: {{ $values.B }} PCIe recoveries under load' 'The GPU PCIe link recovered while the GPU was busy at full link speed. A lead, not proof: reseat the GPU, check risers, or try a lower PCIe generation.'))
# Telegraf's counters restart from 0 when Telegraf restarts. Increases per minute
# (non_negative_difference) are summed, so a restart neither raises a false alarm nor hides drops.
$rules.Add((New-Rule 'telemetry-dropped' 'Telemetry being dropped' "SELECT non_negative_difference(max(""metrics_dropped"")) FROM ""internal_write"" WHERE `$timeFilter AND $hostF AND ""output"" =~ /^influxdb/ GROUP BY time(1m), ""host"", ""output"" fill(none)" `
    900 'sum' 'gt' 0 '0s' 'warning' '{{ $labels.host }}: Telegraf dropped {{ $values.B }} metrics' 'The Telegraf buffer overflowed in the last 15 minutes (InfluxDB unreachable for longer than the buffer covers): that data is lost. See docs/operations.md.' -IntervalMs 60000))
$rules.Add((New-Rule 'input-errors' 'Telegraf input failing' "SELECT non_negative_difference(max(""errors"")) FROM ""internal_gather"" WHERE `$timeFilter AND $hostF AND ""input"" != 'internal' GROUP BY time(1m), ""host"", ""input"", ""alias"" fill(none)" `
    900 'sum' 'gt' 2 '0s' 'warning' '{{ $labels.host }}: Telegraf input {{ $labels.input }} {{ $labels.alias }} reported {{ $values.B }} errors' 'A Telegraf input reported errors in the last 15 minutes, so its data may be missing. The reason is in C:\ProgramData\wintelefluxana\telegraf\logs\telegraf.log (lines with E!).' -IntervalMs 60000))
$rules.Add((New-Rule 'hwinfo-stopped' 'HWiNFO data stopped' "SELECT non_negative_difference(max(""metrics_gathered"")) FROM ""internal_gather"" WHERE `$timeFilter AND $hostF AND ""alias"" = 'hwinfo' GROUP BY time(1m), ""host"" fill(none)" `
    600 'sum' 'lt' 1 '5m' 'warning' '{{ $labels.host }}: no HWiNFO data while Telegraf runs' 'Telegraf is running but has received no HWiNFO readings for 10 minutes or more: HWiNFO is closed, its Shared Memory Support is off, or the free version switched it off after 12 hours. Temperatures, power and FPS are not being recorded.' -IntervalMs 60000))
# 2.0 can stop in two ways: the collector runs and writes no readings (its health line says so), or nothing at all
# arrives from it. A PC without the collector has neither series, so neither rule fires for it.
$rules.Add((New-Rule 'hwinfo-stopped' 'Sensor readings stopped (2.0)' "SELECT sum(""written"") FROM ""wtf_collector_health"" WHERE `$timeFilter AND $hostF GROUP BY time(1m), ""host"" fill(none)" `
    600 'sum' 'lt' 1 '5m' 'warning' '{{ $labels.host }}: the 2.0 collector writes no sensor readings' 'The sensor collector runs but has written no readings for 10 minutes or more. With HWiNFO as its source: HWiNFO is closed, its Shared Memory Support is off, or the free version switched it off after 12 hours. The reason is in C:\ProgramData\wintelefluxana\telegraf\logs\telegraf.log. Temperatures, power and FPS are not being recorded.' -IntervalMs 60000 -UidSuffix '-v2'))
$rules.Add((New-Rule 'hwinfo-stopped' 'Sensor collector stopped (2.0)' "SELECT non_negative_difference(max(""metrics_gathered"")) FROM ""internal_gather"" WHERE `$timeFilter AND $hostF AND ""alias"" = 'wtf' GROUP BY time(1m), ""host"" fill(none)" `
    600 'sum' 'lt' 1 '5m' 'warning' '{{ $labels.host }}: nothing from the 2.0 collector while Telegraf runs' 'Telegraf is running but has received nothing from the sensor collector for 10 minutes or more: the collector keeps ending or does not answer. See C:\ProgramData\wintelefluxana\telegraf\logs\telegraf.log. Temperatures, power and FPS are not being recorded.' -IntervalMs 60000 -UidSuffix '-v2-silent'))
if ($ExpectOnline) {
    # Opt-in: here, no data is the alert. fill(0) over 24 h gives each PC seen in that time a series,
    # so one PC going offline is noticed even while others report.
    $rules.Add((New-Rule 'collector-offline' 'Collector offline' "SELECT count(""metrics_gathered"") FROM ""internal_agent"" WHERE `$timeFilter AND $hostF GROUP BY time(5m), ""host"" fill(0)" `
        86400 'last' 'lt' 1 '10m' 'warning' '{{ $labels.host }}: no data for 10 minutes or more' 'Telegraf on this PC has sent nothing for at least 10 minutes: the PC is off or asleep, the wintelefluxana-telegraf service stopped, or the network or InfluxDB is down. Only for PCs that should always be on (-ExpectOnline).' -NoData 'Alerting' -IntervalMs 300000))
}
if ($WireView) {
    $rules.Add((New-Rule 'wireview-pin' 'GPU power connector pin above its rating' "SELECT max(""current"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""sensorName"" =~ /(?i)wireview/ AND ""readingName"" =~ /(?i)pin/ GROUP BY time(10s), ""host"" fill(none)" `
        60 'min' 'gt' $WireViewPinA '30s' 'critical' '{{ $labels.host }}: connector pin at {{ $values.B }} A' "A 12V-2x6 pin carried more than $WireViewPinA A for 30 s. Informational: monitoring does not replace the device's own protection. Power down and inspect the cable."))
    $rules.Add((New-Rule 'wireview-pin' 'GPU power connector pin above its rating (2.0)' "SELECT max(""value"") FROM ""wtf_sensor"" WHERE `$timeFilter AND $hostF AND ""unit"" = 'ampere' AND ""sensor"" =~ /(?i)wireview/ AND ""reading"" =~ /(?i)pin/ GROUP BY time(10s), ""host"" fill(none)" `
        60 'min' 'gt' $WireViewPinA '30s' 'critical' '{{ $labels.host }}: connector pin at {{ $values.B }} A' "A 12V-2x6 pin carried more than $WireViewPinA A for 30 s. Informational: monitoring does not replace the device's own protection. Power down and inspect the cable." -UidSuffix '-v2'))
}
$selected = @($rules | Where-Object { $_.labels.rule -notin $Exclude })
if (-not $selected.Count) { throw 'Every rule is excluded.' }

# ------------------------------------------------------------------ output
if ($PSCmdlet.ParameterSetName -eq 'File') {
    $doc = [ordered]@{ apiVersion = 1; groups = @([ordered]@{ orgId = 1; name = $group; folder = $folderTitle; interval = '1m'; rules = $selected }) }
    $full = [IO.Path]::GetFullPath($OutFile)
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $full))
    # JSON is valid YAML; Grafana's provisioning reader accepts it.
    $text = "# Generated by wintelefluxana (scripts\New-GrafanaAlerts.ps1). Copy to Grafana's provisioning\alerting folder and restart Grafana.`n" + ($doc | ConvertTo-Json -Depth 20) + "`n"
    [IO.File]::WriteAllText($full, $text, (New-Object Text.UTF8Encoding $false))
    Write-Host "Wrote $($selected.Count) alert rules to $full"
    return
}
try { $null = Invoke-RestMethod -Uri "$GrafanaUrl/api/folders/$folderUid" -Headers $headers -TimeoutSec 30 }
catch {
    if (-not $_.Exception.Response -or [int]$_.Exception.Response.StatusCode -ne 404) { throw }
    $null = Invoke-RestMethod -Method Post -Uri "$GrafanaUrl/api/folders" -Headers $headers -ContentType 'application/json' -Body (@{ uid = $folderUid; title = $folderTitle } | ConvertTo-Json) -TimeoutSec 30
}
foreach ($r in $selected) { $r.folderUID = $folderUid; $r.ruleGroup = $group; $r.orgID = 1 }
$body = [ordered]@{ title = $group; folderUid = $folderUid; interval = 60; rules = $selected } | ConvertTo-Json -Depth 20
$h = $headers.Clone(); $h['X-Disable-Provenance'] = 'true'     # keep the rules editable in the UI
$null = Invoke-RestMethod -Method Put -Uri "$GrafanaUrl/api/v1/provisioning/folder/$folderUid/rule-groups/$([uri]::EscapeDataString($group))" -Headers $h `
    -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 60
Write-Host "Pushed $($selected.Count) alert rules to $GrafanaUrl (folder '$folderTitle', group '$group')."
Write-Host 'Set where alerts are sent in Grafana: Alerting > Contact points, and the default notification policy.'
