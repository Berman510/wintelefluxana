# What a 2.0 reading may say (docs/data-model.md): the components, the units and the checks of tag keys and values.
# Every one of them ends up in InfluxQL. Dot-sourced by DashboardKit.psm1 (Test-TransitionMap) and SensorProfile.psm1
# (Test-SensorProfile), so a transition map and a sensor profile are held to the same lists.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The two lists are used by the modules that dot-source this file.')]
param()

$ReadingComponents = @('cpu', 'gpu', 'board', 'memory', 'dimm', 'drive', 'system', 'network', 'addon', 'psu', 'battery', 'other')
$ReadingUnits = @('none', 'celsius', 'volt', 'ampere', 'watt', 'rpm', 'mhz', 'percent', 'bytes', 'bytes_per_second', 'ms', 's', 'fps', 'count')

function Get-ReadingTagProblem {
    <#
    Why a reading's tags (a JSON object) cannot be used, one message per problem. A key is used as an InfluxQL
    identifier, so only letters, digits and _, and none of -Reserved; a value is non-empty text without -Control
    characters (it is used as a quoted string, which the query builders escape).
    #>
    param($Tags, [string[]]$Reserved, [string]$Control = '[\x00-\x1f]')
    foreach ($p in $Tags.PSObject.Properties) {
        if ($p.Name -cnotmatch '^[A-Za-z][A-Za-z0-9_]{0,63}\z') { "tag key '$($p.Name)' is not a plain name (letters, digits, _)" }
        elseif ($Reserved -contains $p.Name) { "tag key '$($p.Name)' is reserved" }
        if (-not ($p.Value -is [string]) -or $p.Value -eq '' -or $p.Value -match $Control) { "tag '$($p.Name)' has no text value" }
    }
}
