<#
.SYNOPSIS
Adds a note ("undervolted the GPU", "reseated the RAM") as a marker on every dashboard graph.

.DESCRIPTION
Writes a "wtf_annotation" point (kind=manual) for this PC: a blue marker on every graph and a row
in the "Configuration changes" table, so later you can see whether a problem started, or stopped,
after something you did. Connection settings come from the install (or pass them).

.EXAMPLE
.\scripts\Add-Annotation.ps1 'Curve Optimizer -15 all cores'
.\scripts\Add-Annotation.ps1 -Title 'Reseated GPU' -Text 'Moved to the top slot, new 12V-2x6 cable' -Category hardware
.\scripts\Add-Annotation.ps1 'Crash in Starfield' -Time '2026-12-08 21:14' -Category incident
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][ValidateLength(1, 200)][string]$Title,
    [string]$Text = '',
    [ValidateSet('note', 'overclock', 'hardware', 'driver', 'gpu-driver', 'bios', 'memory', 'windows', 'software', 'game', 'incident', 'fix', 'power-limit', 'other')][string]$Category = 'note',
    [datetime]$Time,                    # default: now
    [string]$HostName,                  # default: this PC, as Telegraf names it
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
if (-not $HostName) { $HostName = Get-WtfHostName }
$conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token
$ts = if ($PSBoundParameters.ContainsKey('Time')) { $Time } else { Get-Date }
$line = ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ host = $HostName; kind = 'manual'; category = $Category }) `
    -Fields ([ordered]@{ title = $Title; text = $Text }) -Timestamp $ts
Write-WtfPoint -Connection $conn -Lines $line
Write-Host ("Annotation added for {0} at {1:yyyy-MM-dd HH:mm:ss}: {2}" -f $HostName, $ts, $Title)
