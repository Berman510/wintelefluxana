<#
.SYNOPSIS
Optional Grafana alert rules for the conditions that matter for a gaming PC: crash-related
Windows events, temperatures at their limit, 12 V rail dips, PCIe recoveries under load and
telemetry being dropped. Writes a Grafana provisioning file, or pushes the rules to Grafana.

.DESCRIPTION
Nothing is alerted unless you set this up: alerting is opt-in. Rules are per PC (one alert per
host). No data means OK, because a PC that is off is not a problem; a missing data source or
a failing query shows as an error in Grafana.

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
    [ValidateSet('gpu-driver-fault', 'hardware-error', 'unexpected-restart', 'gpu-hot', 'cpu-hot', 'rail-12v', 'pcie-under-load', 'wireview-pin', 'telemetry-dropped')]
    [string[]]$Exclude = @(),
    [ValidateRange(60, 120)][double]$GpuHotC = 100,
    [ValidateRange(60, 115)][double]$CpuHotC = 95,
    [ValidateRange(10, 12)][double]$Rail12vMinV = 11.4,
    [ValidateRange(5, 12)][double]$WireViewPinA = 9.2,
    [switch]$WireView                              # add the WireView pin-current rule (needs a WireView Pro II)
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
$folderUid = 'wintelefluxana'; $folderTitle = 'wintelefluxana'; $group = 'PC health'

# ------------------------------------------------------------------ API connection (to resolve the datasource uid first)
$headers = @{}
if ($PSCmdlet.ParameterSetName -eq 'Api') {
    $GrafanaUrl = (Protect-Url $GrafanaUrl).TrimEnd('/')
    if ($GrafanaToken) { $headers.Authorization = 'Bearer ' + (ConvertFrom-SecureStringPlain $GrafanaToken) }
    elseif ($GrafanaCredential) { $headers.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($GrafanaCredential.UserName):$(ConvertFrom-SecureStringPlain $GrafanaCredential.Password)")) }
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
                  [string]$For, [string]$Severity, [string]$Summary, [string]$Description) {
    [ordered]@{
        uid = "wtf-$Id"; title = $Title; condition = 'C'
        data = @(
            [ordered]@{ refId = 'A'; relativeTimeRange = [ordered]@{ from = $RangeSeconds; to = 0 }; datasourceUid = $DatasourceUid
                model = [ordered]@{ refId = 'A'; query = $Query; rawQuery = $true; resultFormat = 'time_series'; intervalMs = 30000; maxDataPoints = 43200 } }
            [ordered]@{ refId = 'B'; datasourceUid = '__expr__'; model = [ordered]@{ refId = 'B'; type = 'reduce'; expression = 'A'; reducer = $Reducer; settings = [ordered]@{ mode = 'dropNN' } } }
            [ordered]@{ refId = 'C'; datasourceUid = '__expr__'; model = [ordered]@{ refId = 'C'; type = 'threshold'; expression = 'B'
                conditions = @([ordered]@{ evaluator = [ordered]@{ type = $Op; params = @($Threshold) } }) } }
        )
        noDataState = 'OK'; execErrState = 'Error'; for = $For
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
    180 'min' 'gt' ($GpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: GPU hot spot/memory at {{ $values.B }} C' "The GPU hot spot or memory junction stayed at or above $GpuHotC C. Check fans, airflow and thermal paste/pads."))
$rules.Add((New-Rule 'cpu-hot' 'CPU at its temperature limit' "SELECT max(""temp"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""sensorName"" =~ /^CPU \[#\d+\]: / AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/ GROUP BY time(30s), ""host"" fill(none)" `
    180 'min' 'gt' ($CpuHotC - 0.01) '2m' 'warning' '{{ $labels.host }}: CPU at {{ $values.B }} C' "The CPU stayed at or above $CpuHotC C. Many CPUs throttle there by design; check cooling if it is new."))
$rules.Add((New-Rule 'rail-12v' '12 V rail below the ATX limit' "SELECT min(""volt"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""volt"" > 1 AND (""readingName"" =~ /^\+?12V$/ OR ""readingName"" =~ /^GPU 12VHPWR Voltage$|^GPU 16-pin HVPWR Voltage$|^GPU PCIe \+12V Input Voltage$/) GROUP BY ""host""" `
    120 'min' 'lt' $Rail12vMinV '0s' 'warning' '{{ $labels.host }}: 12 V dropped to {{ $values.B }} V' "A 12 V reading went below $Rail12vMinV V. Can point at a PSU or cable struggling under load; board sensor accuracy varies."))
$rules.Add((New-Rule 'pcie-under-load' 'PCIe link recoveries under load' "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE `$timeFilter AND $hostF GROUP BY ""host""" `
    600 'sum' 'gt' 0 '0s' 'warning' '{{ $labels.host }}: {{ $values.B }} PCIe recoveries under load' 'The GPU PCIe link recovered while the GPU was busy at full link speed. A lead, not proof: reseat the GPU, check risers, or try a lower PCIe generation.'))
$rules.Add((New-Rule 'telemetry-dropped' 'Telemetry being dropped' "SELECT spread(""metrics_dropped"") FROM ""internal_write"" WHERE `$timeFilter AND $hostF GROUP BY ""host""" `
    900 'max' 'gt' 0 '0s' 'warning' '{{ $labels.host }}: Telegraf dropped {{ $values.B }} metrics' 'The Telegraf buffer overflowed (InfluxDB unreachable for longer than the buffer covers). See docs/operations.md.'))
if ($WireView) {
    $rules.Add((New-Rule 'wireview-pin' 'GPU power connector pin above its rating' "SELECT max(""current"") FROM ""hwinfo"" WHERE `$timeFilter AND $hostF AND ""sensorName"" =~ /(?i)wireview/ AND ""readingName"" =~ /(?i)pin/ GROUP BY time(10s), ""host"" fill(none)" `
        60 'min' 'gt' $WireViewPinA '30s' 'critical' '{{ $labels.host }}: connector pin at {{ $values.B }} A' "A 12V-2x6 pin carried more than $WireViewPinA A for 30 s. Informational: monitoring does not replace the device's own protection. Power down and inspect the cable."))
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
