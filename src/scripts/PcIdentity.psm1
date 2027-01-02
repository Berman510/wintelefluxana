# Which PC is this: the name its data is stored under, the ID that says whose name it is, and the hardware mark that recognises a PC
# after a reinstall. The contract is docs/data-model.md (Which PC is this); tests/fixtures/pc-identity.json holds its cases, which the
# Linux setup passes too. Nothing in the first half of this file reads or writes anything: what it needs is given to it.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1')

$script:PcMaxName = 64
$script:PcRunningSeconds = 120       # values this young: something still sends under that name
$script:PcSharedDays = 3             # registrations are written every day: one this young is of an install that still runs
# Marks, IDs and keys as texts. A mark or key is 64 hexadecimal digits in lowercase.
$script:PcHex = '^[0-9a-f]{64}\z'
$script:PcUuid = '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z'
# How many days back an InfluxDB 3 is asked: the first step it allows. A registration comes once a day and is small, values come all the time.
$script:PcLookBackDays = @{ registrations = 365, 90, 30, 7, 3, 1; values = 30, 14, 7, 3, 1 }
$script:PcShownLength = 120       # of a text in the database, for people: a longer one is no name of a CPU or GPU

# ------------------------------------------------------------------ names
# Every setup, in whatever language it is written, has to come to the same answer. So capitals are those of the letters a to z only, and
# texts are compared character by character: PowerShell's own operators take some different texts for the same (an accented letter
# written as one character and as two).
function ConvertTo-PcFold {
    <# A text with A to Z in lowercase (-Upper: a to z in capitals); everything else stays as it is. #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [switch]$Upper)
    [regex]::Replace("$Text", $(if ($Upper) { '[a-z]+' } else { '[A-Z]+' }), [Text.RegularExpressions.MatchEvaluator] { param($m) if ($Upper) { $m.Value.ToUpperInvariant() } else { $m.Value.ToLowerInvariant() } })
}

function Test-PcSameName {
    <# Whether two names are the same. -IgnoreCapitals: also when they differ in the capitals of A to Z only. #>
    param([AllowEmptyString()][AllowNull()][string]$A, [AllowEmptyString()][AllowNull()][string]$B, [switch]$IgnoreCapitals)
    if ($IgnoreCapitals) { $A = ConvertTo-PcFold $A; $B = ConvertTo-PcFold $B }
    [string]::Equals($A, $B, [StringComparison]::Ordinal)
}

function New-PcId {
    <# A random ID for a new install. #>
    [guid]::NewGuid().ToString('D').ToLowerInvariant()
}

function Get-ProposedPcName {
    <#
    The name to propose: the system's own when nobody has it (-Taken: names in use, in any capitals), else the same with a hyphen and the
    first four characters of the ID, more of them while that is taken too. Each character that a name cannot have becomes a hyphen.
    #>
    param([AllowEmptyString()][string]$Name, [Parameter(Mandatory)][string]$Id, [AllowEmptyCollection()][string[]]$Taken = @())
    $trim = { param([string]$s) $s -replace '^[^\p{L}\p{N}]+|[^\p{L}\p{M}\p{N}]+$', '' }
    $used = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($t in $Taken) { [void]$used.Add((ConvertTo-PcFold $t)) }
    $free = { param([string]$n) -not $used.Contains((ConvertTo-PcFold $n)) }
    $base = & $trim ($Name -replace '[\uD800-\uDBFF][\uDC00-\uDFFF]|[^\p{L}\p{M}\p{N}_.-]', '-')
    if (-not $base) { $base = 'pc' }
    if ($base.Length -gt $script:PcMaxName) { $base = & $trim $base.Substring(0, $script:PcMaxName) }
    if (& $free $base) { return $base }
    $digits = $Id.Replace('-', '')
    foreach ($n in 4..$digits.Length) {
        $end = '-' + $digits.Substring(0, $n)
        $one = (& $trim $base.Substring(0, [Math]::Min($base.Length, $script:PcMaxName - $end.Length))) + $end
        if (& $free $one) { return $one }
    }
    $one
}

# ------------------------------------------------------------------ the hardware mark
function Get-PcHardwareText {
    <#
    What the hardware mark is made of, or nothing when this PC has no usable ID: the system's UUID, else the mainboard's serial number
    with its vendor and product. Firmware that was never given real values holds zeros, counting digits or texts such as
    "To be filled by O.E.M.", the same on thousands of PCs: those count as empty.
    #>
    param([AllowEmptyString()][AllowNull()][string]$SystemUuid, [AllowEmptyString()][AllowNull()][string]$BoardVendor,
        [AllowEmptyString()][AllowNull()][string]$BoardProduct, [AllowEmptyString()][AllowNull()][string]$BoardSerial)
    $uuid = ConvertTo-PcFold "$SystemUuid".Trim(" `t`r`n{}".ToCharArray())
    if ($uuid -cmatch $script:PcUuid) {
        # The first three groups are little-endian in the firmware's table, and old tables say nothing about it: systems read them
        # in one order or the other. Of the two readings the smaller text counts, so both give one mark.
        $g = $uuid -split '-'
        $swap = { param([string]$s) $b = @([regex]::Matches($s, '..') | ForEach-Object Value); [array]::Reverse($b); -join $b }
        $other = @((& $swap $g[0]), (& $swap $g[1]), (& $swap $g[2]), $g[3], $g[4]) -join '-'
        if ([string]::CompareOrdinal($other, $uuid) -lt 0) { $uuid = $other }
        $bare = $uuid.Replace('-', '')
        $placeholder = $bare -cmatch '^(..)\1{15}$' -or $uuid -cin '00020003-0004-0005-0006-000700080009', '12345678-1234-5678-90ab-cddeefaabbcc', '01234567-89ab-cdef-0123-456789abcdef'
        if (-not $placeholder) { return "wtf-pc-v1`nuuid`n$uuid" }
    }
    $text = { param([string]$s) (ConvertTo-PcFold ($s -creplace '[ \t\r\n\f\v]+', ' ') -Upper).Trim(' ') }
    $serial = & $text $BoardSerial
    $letters = $serial -creplace '[^A-Z0-9]', ''
    if ($letters.Length -lt 4 -or $letters -cmatch '^(.)\1*$' -or '0123456789'.Contains($letters) -or '1234567890'.Contains($letters) -or
        $letters -cmatch '^(NONE|DEFAULTSTRING|TOBEFILLEDBYOEM|TOBEFILLED|(SYSTEM|BASEBOARD|BOARD|CHASSIS)?SERIALNUMBER|NOT(APPLICABLE|SPECIFIED|AVAILABLE|DEFINED|SET)|UNKNOWN|INVALID|EMPTY|BLANK|NULL|UNDEFINED|OEM)$') { return }
    "wtf-pc-v1`nboard`n$(& $text $BoardVendor)`n$(& $text $BoardProduct)`n$serial"
}

function Get-PcHardwareMark {
    <# The hardware mark: HMAC-SHA-256 of Get-PcHardwareText with the database's key (64 hexadecimal digits). Nothing without a text. #>
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}\z')][string]$Key, [AllowEmptyString()][AllowNull()][string]$Text)
    if (-not $Text) { return }
    $bytes = [byte[]]@(for ($i = 0; $i -lt 64; $i += 2) { [Convert]::ToByte($Key.Substring($i, 2), 16) })
    $hmac = New-Object Security.Cryptography.HMACSHA256 (, $bytes)
    try { -join ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) } finally { $hmac.Dispose(); [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Select-PcKey {
    <#
    The database's key among the points that hold one (key, created): the one that was made first, and of two made in the same nanosecond
    the smaller text. So installs that each made one at the same moment choose the same. Returns Key ($null: none) and All, each once.
    #>
    param([AllowEmptyCollection()][AllowNull()][object[]]$Point = @())
    $first = @{}
    foreach ($p in @($Point | Where-Object { $_ })) {
        $key = ConvertTo-PcFold "$(Get-PcValue $p 'key')"; $made = 0L
        if ($key -cnotmatch $script:PcHex -or -not [long]::TryParse("$(Get-PcValue $p 'created')", [ref]$made) -or $made -lt 0) { continue }
        if (-not $first.ContainsKey($key) -or $made -lt $first[$key]) { $first[$key] = $made }
    }
    $all = @($first.Keys | Sort-Object @{ Expression = { $first[$_] } }, @{ Expression = { $_ } })
    [pscustomobject]@{ Key = $(if ($all.Count) { $all[0] } else { $null }); Created = $(if ($all.Count) { $first[$all[0]] } else { $null }); All = [string[]]$all }
}

# ------------------------------------------------------------------ CPU and GPU, to recognise a PC
function ConvertTo-PcPart {
    <# A CPU's or GPU's name without what differs between the programs that report it: marks, makers, clock, core count, "Processor". #>
    param([AllowEmptyString()][AllowNull()][string]$Name)
    $s = (ConvertTo-PcFold $Name) -creplace '\((r|tm|c)\)|[^\x20-\x7e]', ' ' -creplace ' @.*$', '' -creplace '\bwith radeon\b.*$', '' -creplace '\b[0-9]+-core\b', ' '
    (@($s -csplit '[^a-z0-9.]+' | Where-Object { $_ -and $_ -cnotin 'amd', 'ati', 'intel', 'nvidia', 'corporation', 'cpu', 'processor', 'graphics' }) -join ' ')
}

function Test-PcPartMatch {
    <# Whether the CPU and GPU that the stored data names are this PC's: at least one is named, and none differs. #>
    param([AllowNull()][string]$Cpu, [AllowNull()][string]$Gpu, [AllowNull()][string]$RecordedCpu, [AllowNull()][string]$RecordedGpu)
    $named = 0
    foreach ($x in @($Cpu, $RecordedCpu), @($Gpu, $RecordedGpu)) {
        $was = ConvertTo-PcPart $x[1]
        if (-not $was) { continue }
        if ((ConvertTo-PcPart $x[0]) -cne $was) { return $false }
        $named++
    }
    $named -gt 0
}

function Test-PcModelMatch {
    <# The same for the model of a registration (CPU and GPU, separated by a semicolon): at least one is named, and each of them is in this PC. #>
    param([AllowNull()][string]$Cpu, [AllowNull()][string]$Gpu, [AllowNull()][string]$Model)
    $mine = @($Cpu, $Gpu | ForEach-Object { ConvertTo-PcPart $_ } | Where-Object { $_ })
    $was = @("$Model" -split ';' | ForEach-Object { ConvertTo-PcPart $_ } | Where-Object { $_ })
    [bool]($was.Count -and -not @($was | Where-Object { $mine -cnotcontains $_ }).Count)
}

# ------------------------------------------------------------------ the decision
function Get-PcValue($Object, [string]$Name) {
    # A member of an object or a table, $null when it is not there: what the database holds can be anything.
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) { return $(if ($Object.Contains($Name)) { $Object[$Name] } else { $null }) }
    $p = $Object.PSObject.Properties[$Name]; if ($p) { $p.Value } else { $null }
}

function ConvertTo-PcTime($Value) {
    # A time in UTC from a date or an ISO 8601 text, in whole microseconds (what every language can hold), else $null.
    if ($Value -is [datetime]) { $d = $Value.ToUniversalTime(); return $d.AddTicks(-($d.Ticks % 10)) }
    $t = [DateTimeOffset]::MinValue
    $text = "$Value" -creplace '(\.[0-9]{6})[0-9]+', '$1'
    if ($text -cmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' -and [DateTimeOffset]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { return $t.UtcDateTime }
    $null
}

function ConvertTo-PcShownText {
    <#
    A text of the database for people. Whoever can write there can put anything in it, and setup's console has administrator rights:
    control characters (an escape sequence clears the screen), line breaks and everything else that is not seen become a space, and a long text is cut.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [int]$Length = $script:PcShownLength)
    $s = ("$Text" -creplace '[\p{C}\p{Z}\s]+', ' ').Trim(' ')
    if ($s.Length -gt $Length) { $s = $s.Substring(0, $Length).Trim(' ') }
    $s
}

function Get-KnownPc {
    <#
    The PCs a database knows, newest first: one entry for each name, from the registrations and from the names that data is stored under.
    What no setup would have written (a name or an ID that is not one) is left out. Registrations of one ID under several names are one
    PC that was renamed: only the entry of its newest name has Current.
    Name, Id, Platform (windows, linux, or other), Hardware (its mark), Model, Cpu and Gpu (of the data; all three as ConvertTo-PcShownText gives them), LastSeen (UTC or $null), Registered, Running (values of the
    last two minutes), Current, Registrations (every ID that registered the name, newest first).
    #>
    param([Parameter(Mandatory)][AllowNull()]$Database, [Parameter(Mandatory)][DateTime]$Now)
    $none = [DateTime]::MinValue
    $now = $Now.ToUniversalTime()
    $pcs = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $entry = { param([string]$n)
        if (-not $pcs.ContainsKey($n)) {
            $pcs[$n] = [pscustomobject]@{ Name = $n; Id = $null; Platform = $null; Hardware = $null; Model = $null; Cpu = $null; Gpu = $null; LastSeen = $null; Registered = $false; Running = $false; Current = $true; Registrations = @() }
        }
        $pcs[$n] }
    foreach ($r in @(Get-PcValue $Database 'registrations') | Where-Object { $_ }) {
        $name = "$(Get-PcValue $r 'host')"; $id = ConvertTo-PcFold "$(Get-PcValue $r 'id')"
        if ((Get-PcNameProblem $name) -or $id -cnotmatch $script:PcUuid) { continue }
        $mark = "$(Get-PcValue $r 'hardware')"; $system = "$(Get-PcValue $r 'platform')"
        $one = [pscustomobject]@{ Id = $id; Platform = $(if ($system -cin 'windows', 'linux', '') { $system } else { 'other' }); Hardware = $(if ($mark -cmatch $script:PcHex) { $mark } else { $null }); Model = (ConvertTo-PcShownText (Get-PcValue $r 'model')); Time = (ConvertTo-PcTime (Get-PcValue $r 'time')) }
        $e = & $entry $name
        $same = @($e.Registrations | Where-Object { $_.Id -ceq $id })
        if ($same.Count -and ($(if ($same[0].Time) { $same[0].Time } else { $none }) -ge $(if ($one.Time) { $one.Time } else { $none }))) { continue }
        $e.Registrations = @(@($e.Registrations | Where-Object { $_.Id -cne $id }) + $one | Sort-Object @{ Expression = { if ($_.Time) { $_.Time } else { $none } }; Descending = $true }, Id)
    }
    foreach ($n in @(Get-PcValue $Database 'names') | Where-Object { $_ }) {
        $name = "$(Get-PcValue $n 'host')"
        if (Get-PcNameProblem $name) { continue }
        $e = & $entry $name
        $e.LastSeen = ConvertTo-PcTime (Get-PcValue $n 'lastSeen')
        $e.Cpu = ConvertTo-PcShownText (Get-PcValue $n 'cpu'); $e.Gpu = ConvertTo-PcShownText (Get-PcValue $n 'gpu')
    }
    foreach ($e in $pcs.Values) {
        # Whether it still sends is told by its values alone: a registration is written by setup too.
        $e.Running = [bool]($e.LastSeen -and ($now - $e.LastSeen).TotalSeconds -le $script:PcRunningSeconds)
        if (-not $e.Registrations.Count) { continue }
        $r = $e.Registrations[0]
        $e.Registered = $true; $e.Id = $r.Id; $e.Platform = $r.Platform; $e.Hardware = $r.Hardware; $e.Model = $r.Model
        if (-not $e.LastSeen -or ($r.Time -and $r.Time -gt $e.LastSeen)) { $e.LastSeen = $r.Time }
    }
    $sorted = @($pcs.Values | Sort-Object @{ Expression = { if ($_.LastSeen) { $_.LastSeen } else { $none } }; Descending = $true }, @{ Expression = { [BitConverter]::ToString([Text.Encoding]::BigEndianUnicode.GetBytes($_.Name)) } })
    $seen = @{}
    foreach ($e in $sorted | Where-Object Registered) { if ($seen[$e.Id]) { $e.Current = $false } else { $seen[$e.Id] = $true } }
    $sorted
}

function Resolve-PcIdentity {
    <#
    .SYNOPSIS
    Under which name and ID this PC's data goes: one pure function of what is known here, what the database holds, the time, and whether
    somebody can be asked. The table, the reasons and the fields are in docs/data-model.md, the cases in tests/fixtures/pc-identity.json.

    .DESCRIPTION
    Here: id and name of the install on this PC (null without one; name: what it writes now; an id without a name was kept from an install
    that failed), systemName (the PC's own name), newId (the random ID a new registration gets), platform ('windows' or 'linux'), hardware
    (this PC's mark for every key in the database; none without a usable ID), cpu, gpu. Database: readable, failed (it can be read, but the
    look-up did not work), registrations (the points of wtf_pc), names (host, lastSeen, cpu, gpu of the data).

    Returns action:
      keep      go on with the name and ID of this install
      register  write this name with this ID
      continue  take over another name and its ID
      ask       somebody has to choose: one of options (PCs that can be continued), or a new name; selected is the preselected option
                ($null: the new name)
      stop      nobody can be asked, or what was given cannot be done
    and reason, name (with ask and stop: the new name to propose), id, options, selected, running (names among them that still get values),
    checked (false: the database was not searched), shared (another install registers the same name: both mix their data).
    #>
    param([Parameter(Mandatory)]$Here, [Parameter(Mandatory)][AllowNull()]$Database, [Parameter(Mandatory)][DateTime]$Now, [switch]$Attended, [string]$PcName, [string]$ContinuePc)
    $own = ConvertTo-PcFold "$(Get-PcValue $Here 'id')"; if ($own -cnotmatch $script:PcUuid) { $own = '' }
    $id = if ($own) { $own } else { "$(Get-PcValue $Here 'newId')" }
    $installed = "$(Get-PcValue $Here 'name')"; $system = "$(Get-PcValue $Here 'systemName')"; $platform = "$(Get-PcValue $Here 'platform')"
    $marks = @(Get-PcValue $Here 'hardware' | Where-Object { "$_" -cmatch $script:PcHex })
    $readable = [bool](Get-PcValue $Database 'readable')
    $pcs = @(if ($readable) { Get-KnownPc -Database $Database -Now $Now })
    $taken = [string[]]@($pcs | ForEach-Object Name)

    $isHere = { param($p) $installed -and (Test-PcSameName $p.Name $installed) }
    # What the install on this PC writes itself comes from here, not from elsewhere.
    $sends = { param($p) $p.Running -and -not (& $isHere $p) }
    $has = { param($p, [string]$pcId) [bool]@($p.Registrations | Where-Object { $_.Id -ceq $pcId }).Count }
    $answer = { param([string]$Action, [string]$Reason, [string]$Name, [string]$AnswerId = $id, $Options = @(), $Selected = $null)
        $of = @($pcs | Where-Object { Test-PcSameName $_.Name $Name })
        $running = @(@($Options) + @($of | Where-Object { $Action -eq 'continue' }) | Where-Object { $_ -and (& $sends $_) } | ForEach-Object Name)
        # Somebody else registers this name too, every day; or only somebody else did.
        $others = @($of | ForEach-Object Registrations | Where-Object { $_.Id -cne $AnswerId })
        $shared = $Action -eq 'keep' -and $others.Count -and (-not (& $has $of[0] $AnswerId) -or @($others | Where-Object { $_.Time -and ($Now.ToUniversalTime() - $_.Time).TotalDays -le $script:PcSharedDays }).Count)
        [pscustomobject][ordered]@{ action = $Action; reason = $Reason; name = $Name; id = $AnswerId; options = [string[]]@(@($Options) | Where-Object { $_ } | ForEach-Object Name)
            selected = $(if ($Selected) { $Selected.Name } else { $null }); running = [string[]]$running; checked = $readable; shared = [bool]$shared } }
    # The PCs of a name: the exact spelling first, then those in other capitals (not with -Exact).
    $find = { param([string]$n, [switch]$Exact) $pcs | Where-Object { Test-PcSameName $_.Name $n }; if (-not $Exact) { $pcs | Where-Object { -not (Test-PcSameName $_.Name $n) -and (Test-PcSameName $_.Name $n -IgnoreCapitals) } } }
    $propose = { param([string]$n) Get-ProposedPcName -Name $n -Id $id -Taken $taken }
    $known = @($pcs | Where-Object { $_.Current -and -not (& $isHere $_) })       # those this PC could continue
    # Whose hardware a registered PC has: this one's ("same"), another's ("other"), or nobody can tell ("unknown"), when either side has no mark.
    $whose = { param($p) if (-not $p.Hardware -or -not $marks.Count) { 'unknown' } elseif ($marks -ccontains $p.Hardware) { 'same' } else { 'other' } }
    # Whether a PC without such an answer looks like this one, by its CPU and GPU, and sends no more.
    $fits = { param($p)
        $here1 = @{ Cpu = (Get-PcValue $Here 'cpu'); Gpu = (Get-PcValue $Here 'gpu') }
        if (& $sends $p) { $false } elseif ($p.Registered) { $p.Platform -ceq $platform -and (Test-PcModelMatch @here1 -Model $p.Model) } else { Test-PcPartMatch @here1 -RecordedCpu $p.Cpu -RecordedGpu $p.Gpu } }
    # A question, or without somebody to ask the stop that says what to give.
    $choose = { param([string]$Reason, [string]$New, $Options, $Selected) if ($Attended) { & $answer 'ask' $Reason $New $id $Options $Selected } else { & $answer 'stop' $Reason $New $id $Options } }
    # A name that somebody registered, or that data is stored under ($There: what $find gave).
    $inUse = { param([string]$Name, $There)
        $of = @($There | Where-Object Registered)
        # With no hardware ID nothing tells whose it is: the other PCs are listed too.
        $rest = @(if (-not $marks.Count) { $known | Where-Object { $There -notcontains $_ } })
        $is = if ($of.Count) { & $whose $of[0] } else { 'unknown' }
        if ($is -eq 'unknown') { return (& $choose 'unregistered-data' (& $propose $Name) (@($There) + $rest) $(if (& $fits $There[0]) { $There[0] })) }
        & $choose $(if ($is -eq 'other') { 'name-taken' } else { 'other-platform' }) (& $propose $Name) (@($of) + $rest) $null }

    # ---- what was given
    if ($PcName -and (Get-PcNameProblem $PcName)) { return (& $answer 'stop' 'bad-name' (& $propose $system)) }
    if (-not $readable) {
        $why = if (Get-PcValue $Database 'failed') { 'look-up-failed' } else { 'not-checked' }
        if ($ContinuePc) { return (& $answer 'stop' $why (& $propose $system)) }
        if ($PcName) { return (& $answer 'register' 'not-checked' $PcName) }
        if ($installed) { return (& $answer $(if ($own) { 'keep' } else { 'register' }) 'not-checked' $installed) }
        if ($why -eq 'look-up-failed') { return (& $choose $why (& $propose $system) @() $null) }
        return (& $answer 'register' 'not-checked' $system)
    }
    if ($ContinuePc) {
        $there = @(& $find $ContinuePc)
        if (-not $there.Count -or ($there.Count -gt 1 -and -not (Test-PcSameName $there[0].Name $ContinuePc))) { return (& $answer 'stop' 'not-found' (& $propose $system) $id $known) }
        $of = if ($there[0].Registered) { $there[0].Id } else { $id }
        if ((& $isHere $there[0]) -and $of -ceq $own) { return (& $answer 'keep' 'own-id' $installed) }
        return (& $answer 'continue' 'given' $there[0].Name $of)
    }
    if ($PcName) {
        $itself = $installed -and (Test-PcSameName $PcName $installed)
        if ($itself -and $own) { return (& $answer 'keep' 'own-id' $installed) }
        $there = @(& $find $PcName -Exact:$itself)
        $mine = @($there | Where-Object { $own -and (& $has $_ $own) })
        if ($mine.Count) { return (& $answer 'continue' 'own-id' $mine[0].Name) }
        $of = @($there | Where-Object Registered)
        if ($itself -and -not $of.Count) { return (& $answer 'register' 'given' $PcName) }
        $is = if ($of.Count) { & $whose $of[0] } else { 'unknown' }
        if ($is -eq 'same' -and $of[0].Platform -ceq $platform) {
            if (& $sends $of[0]) { return (& $answer 'stop' 'still-running' (& $propose $PcName) $id $of[0]) }
            return (& $answer 'continue' 'same-hardware' $of[0].Name $of[0].Id)
        }
        if ($is -ne 'unknown') { return (& $answer 'stop' $(if ($is -eq 'other') { 'name-taken' } else { 'other-platform' }) (& $propose $PcName) $id $of) }
        if ($there.Count) { return (& $answer 'stop' 'unregistered-data' (& $propose $PcName) $id $there) }
        return (& $answer 'register' 'given' $PcName)
    }

    # ---- an install is here. InfluxDB keeps names in other capitals apart, and so do these installs already: only the exact spelling counts.
    if ($installed) {
        if ($own) { return (& $answer 'keep' 'own-id' $installed) }
        $there = @(& $find $installed -Exact | Where-Object Registered)
        if (-not $there.Count) { return (& $answer 'register' 'upgrade' $installed) }
        # It is registered with another ID. By this very PC (an ID that was lost): that ID again, and nothing else changes.
        if ((& $whose $there[0]) -eq 'same' -and $there[0].Platform -ceq $platform) { return (& $answer 'continue' 'same-hardware' $installed $there[0].Id) }
        return (& $inUse $installed $there)
    }
    $mine = @($pcs | Where-Object { $own -and (& $has $_ $own) })
    if ($mine.Count) { return (& $answer 'keep' 'own-id' $mine[0].Name) }

    # ---- nothing is here
    $same = @($known | Where-Object { (& $whose $_) -eq 'same' })
    $here1 = @($same | Where-Object { $_.Platform -ceq $platform }); $other = @($same | Where-Object { $_.Platform -cne $platform })
    if ($here1.Count) {
        $pick = @($here1 | Where-Object { Test-PcSameName $_.Name $system }) + $here1 | Select-Object -First 1
        if ($Attended) { return (& $answer 'ask' 'same-hardware' (& $propose $system) $id (@($here1) + $other) $(if (-not $pick.Running) { $pick })) }
        if ($here1.Count -gt 1 -and -not (Test-PcSameName $pick.Name $system)) { return (& $answer 'stop' 'several' (& $propose $system) $id $here1) }
        if ($pick.Running) { return (& $answer 'stop' 'still-running' (& $propose $system) $id $pick) }
        return (& $answer 'continue' 'same-hardware' $pick.Name $pick.Id)
    }
    if ($other.Count) { return (& $choose 'other-platform' (& $propose $system) $other $null) }
    $there = @(& $find $system)
    if ($there.Count) { return (& $inUse $system $there) }
    if (-not $marks.Count -and $known.Count -and $Attended) { return (& $answer 'ask' 'no-hardware-id' (& $propose $system) $id $known) }
    & $answer 'register' 'new' $system
}

function Get-PcChoice {
    <#
    For an install that is asked to continue another PC (the setup wizard, the settings window): the PCs it can choose from, as an answer
    of Resolve-PcIdentity with action "ask" and reason "choose"; name is then a free name of its own. Stops when the database cannot be
    read, or knows no other PC.
    #>
    param([Parameter(Mandatory)]$Here, [Parameter(Mandatory)][AllowNull()]$Database, [Parameter(Mandatory)][DateTime]$Now)
    $readable = [bool](Get-PcValue $Database 'readable'); $id = "$(Get-PcValue $Here 'id')"; $name = "$(Get-PcValue $Here 'name')"
    $pcs = @(if ($readable) { Get-KnownPc -Database $Database -Now $Now })
    $others = @($pcs | Where-Object { $_.Current -and -not (Test-PcSameName $_.Name $name) })
    [pscustomobject][ordered]@{ action = $(if ($others.Count) { 'ask' } else { 'stop' }); reason = $(if ($others.Count) { 'choose' } elseif ($readable) { 'no-other' } else { 'not-checked' })
        name = Get-ProposedPcName -Name "$(Get-PcValue $Here 'systemName')" -Id $(if ($id) { $id } else { "$(Get-PcValue $Here 'newId')" }) -Taken @($pcs | ForEach-Object Name); id = $id
        options = [string[]]@($others | ForEach-Object Name); selected = $null; running = [string[]]@($others | Where-Object Running | ForEach-Object Name); checked = $readable; shared = $false }
}

function Get-PcAnswer {
    <#
    The decision carried through: asks with -Attended (-Ask gets the question and the decision, and returns @{ ContinuePc } or @{ PcName }, or
    nothing when it is cancelled), asks again when the name typed is taken, and waits once when this PC's own last values may be all that
    is "still sending": until nothing new came for 2 minutes, or something does. -Again reads the database once more; -Say shows a line; -Choose: the person wants to pick another PC (Get-PcChoice);
    -Preview only looks: it does not wait.
    Returns Decision (its action is not "ask" any more), PcName (the name given, also by an answer), Cancelled, and Stop (why it stops, '' otherwise).
    #>
    param([Parameter(Mandatory)]$Here, [Parameter(Mandatory)]$Database, [string]$PcName, [string]$ContinuePc, [switch]$Attended, [switch]$Choose, [switch]$Preview,
        [scriptblock]$Ask, [scriptblock]$Again, [scriptblock]$Say = { }, [double]$WaitSeconds = $script:PcRunningSeconds + 1, [double]$PollSeconds = 10)
    $name = $PcName; $continue = $ContinuePc; $answered = $false; $waited = $false; $quiet = 0; $problem = "$(Get-PcValue $Database 'problem')"
    while ($true) {
        $now = [DateTime]::UtcNow.AddSeconds($quiet)
        $d = if ($Choose -and -not $answered) { Get-PcChoice -Here $Here -Database $Database -Now $now } else { Resolve-PcIdentity -Here $Here -Database $Database -Now $now -Attended:$Attended -PcName $name -ContinuePc $continue }
        if ($d.action -eq 'ask') {
            $known = @(Get-KnownPc -Database $Database -Now $now)
            $a = & $Ask (Get-PcQuestion -Decision $d -Known $known -Now $now -Problem $problem) $d
            if (-not $a) { return [pscustomobject]@{ Decision = $d; PcName = $name; Cancelled = $true; Stop = '' } }
            $name = "$(Get-PcValue $a 'PcName')"; $continue = "$(Get-PcValue $a 'ContinuePc')"; $answered = $true
            continue
        }
        if ($d.action -ne 'stop') { return [pscustomobject]@{ Decision = $d; PcName = $name; Cancelled = $false; Stop = '' } }
        if ($d.reason -eq 'still-running' -and -not $answered -and -not $waited -and -not $Preview -and $Again) {
            # Right after an uninstall or a failed install this PC's own last values look the same: they stop coming, another install's do not.
            # A collector may send only once a minute (-Interval), so one quiet look says nothing: 2 minutes without a new value do.
            & $Say "Values for $($d.options[0]) arrived within the last 2 minutes: waiting until nothing new came for 2 minutes, to see whether something still sends them"
            $last = { param($db) @(Get-KnownPc -Database $db -Now $now | Where-Object { Test-PcSameName $_.Name $d.options[0] } | ForEach-Object LastSeen)[0] }
            $before = & $last $Database; $waited = $true; $clock = [Diagnostics.Stopwatch]::StartNew()
            do {
                $left = $WaitSeconds - $clock.Elapsed.TotalSeconds
                Start-Sleep -Milliseconds ([int](1000 * [Math]::Max(0.0, [Math]::Min($PollSeconds, $left))))
                $over = $clock.Elapsed.TotalSeconds -ge $WaitSeconds -or ([DateTime]::UtcNow - $before).TotalSeconds -gt $script:PcRunningSeconds      # before the look: what comes later is not missed
                $new = & $Again
                $readable = [bool]($new -and (Get-PcValue $new 'readable'))
                if ($readable) { $Database = $new; if ((& $last $new) -gt $before) { break }; if ($over) { $quiet = $script:PcRunningSeconds + 1 } }
            } until ($over)
            continue
        }
        $why = Get-PcStopMessage -Decision $d -Given "$name$continue" -Problem $problem
        if (-not $answered) { return [pscustomobject]@{ Decision = $d; PcName = $name; Cancelled = $false; Stop = $why } }
        & $Say $why      # the name typed is another PC's: asked again
        $name = $PcName; $continue = $ContinuePc; $answered = $false
    }
}

function Get-PcOverview {
    <#
    What the database knows and what an install would do, for install.ps1 -ListPcs and the setup and settings windows (docs/app-design.md):
    checked (false: the database could not be read), present (the name this PC's data has until now, or would get), action and reason
    (Resolve-PcIdentity, with somebody to ask), name, running, shared; message (why it would stop, for a name or PC that was given);
    lookedBack (Read-PcDatabase); question (when action is "ask") and choose (the other PCs to continue, $null without one), each with title, text, selected, proposed,
    options (name, label, description) and new (label, description); and lines, the same for a console.
    #>
    param([Parameter(Mandatory)]$Here, [Parameter(Mandatory)]$Database, [string]$PcName, [string]$ContinuePc, [DateTime]$Now = [DateTime]::UtcNow)
    $readable = [bool](Get-PcValue $Database 'readable'); $problem = "$(Get-PcValue $Database 'problem')"
    $known = @(if ($readable) { Get-KnownPc -Database $Database -Now $Now })
    $back = Get-PcLookBackText (Get-PcValue $Database 'lookedBack')
    $plain = { param($d)
        $q = Get-PcQuestion -Decision $d -Known $known -Now $Now -Problem $problem
        if ($back -and $d.reason -eq 'choose') { $q.Text += " $back" }
        [pscustomobject][ordered]@{ title = $q.Title; text = $q.Text; selected = $d.selected; proposed = $d.name
            options = @($q.Options | ForEach-Object { [pscustomobject][ordered]@{ name = $_.Name; label = $_.Label; description = $_.Description } })
            new = [pscustomobject][ordered]@{ label = $q.New.Label; description = $q.New.Description } } }
    $d = Resolve-PcIdentity -Here $Here -Database $Database -Now $Now -Attended -PcName $PcName -ContinuePc $ContinuePc
    $c = Get-PcChoice -Here $Here -Database $Database -Now $Now
    $present = if ("$(Get-PcValue $Here 'name')") { "$(Get-PcValue $Here 'name')" } else { "$(Get-PcValue $Here 'systemName')" }
    $lines = New-Object Collections.Generic.List[string]
    if (Get-PcValue $Database 'failed') { $lines.Add("The PCs the database knows could not be looked up$(Get-PcProblemText $problem).") }
    elseif (-not $readable) { $lines.Add("No login here can read the database, so what it knows cannot be shown$(Get-PcProblemText $problem). Pass -ReadUsername and -ReadPassword (InfluxDB 1.x) or -ReadToken, or a Grafana token.") }
    elseif (-not @($known | Where-Object Current).Count) { $lines.Add('The database knows no PC yet.') }
    foreach ($p in $known | Where-Object Current) {
        $about = @("last seen $(Get-PcAgeText $p.LastSeen $Now)", $(if ($p.Model) { $p.Model } else { @($p.Cpu, $p.Gpu | Where-Object { $_ }) -join '; ' }), $(if (-not $p.Registered) { 'not registered' })) | Where-Object { $_ }
        $lines.Add("$($p.Name)$(if (Test-PcSameName $p.Name "$(Get-PcValue $Here 'name')") { ' (this PC)' }): $($about -join ', ')")
    }
    if ($back) { $lines.Add($back) }
    $message = if ($d.action -eq 'stop') { Get-PcStopMessage -Decision $d -Given "$PcName$ContinuePc" -Problem $problem } else { '' }
    $lines.Add($(switch ($d.action) {
                'ask' { "An install would ask. Without a console: $(Get-PcStopMessage -Decision $d -Problem $problem)" }
                'stop' { $message }
                'continue' { "An install would continue $($d.name)." }
                default { "This PC's data is stored as $($d.name)." } }))
    [pscustomobject][ordered]@{ checked = $readable; present = $present; action = $d.action; reason = $d.reason; name = $d.name; running = [string[]]@($d.running); shared = $d.shared; message = $message; lookedBack = Get-PcValue $Database 'lookedBack'
        question = $(if ($d.action -eq 'ask') { & $plain $d }); choose = $(if ($c.action -eq 'ask') { & $plain $c }); lines = [string[]]$lines.ToArray() }
}

# ------------------------------------------------------------------ this PC
function Get-PcHardwareId {
    <# The IDs the hardware mark is made of, from Windows (no administrator needed): the system's UUID, the mainboard's vendor, product and serial number. Used at once, never stored or shown. #>
    $one = { param([string]$class) try { Get-CimInstance $class -ErrorAction Stop | Select-Object -First 1 } catch { Write-Verbose "${class}: $($_.Exception.Message)"; $null } }
    $system = & $one 'Win32_ComputerSystemProduct'; $board = & $one 'Win32_BaseBoard'
    @{ SystemUuid = "$(Get-PcValue $system 'UUID')"; BoardVendor = "$(Get-PcValue $board 'Manufacturer')"; BoardProduct = "$(Get-PcValue $board 'Product')"; BoardSerial = "$(Get-PcValue $board 'SerialNumber')" }
}

function Get-PcPart {
    <# This PC's CPU and graphics card by name, for people to recognise it: Cpu, Gpu (the separate one before the one in the CPU). #>
    param($Cpu = (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1), $Gpu = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue))
    $clean = { param([string]$s) ($s -replace '\((R|TM|C)\)|[\u00ae\u2122\u00a9]', '' -replace '[\s;]+', ' ').Trim() }
    $rank = { param([string]$n) if ($n -match '^NVIDIA|\bRTX\b|\bGTX\b') { 0 } elseif ($n -match 'Radeon.*\b(RX|Pro|VII)\b|\bArc\b.*\d') { 1 } elseif ($n -match 'AMD|ATI|Intel') { 2 } else { 3 } }
    $cards = @($Gpu | ForEach-Object { "$(Get-PcValue $_ 'Name')" } | Where-Object { $_ -match 'NVIDIA|GeForce|Quadro|AMD|ATI|Radeon|Intel|Qualcomm|Adreno' } | Sort-Object @{ Expression = { & $rank $_ } }, @{ Expression = { $_ } })
    [pscustomobject]@{ Cpu = & $clean "$(Get-PcValue $Cpu 'Name')"; Gpu = & $clean "$($cards | Select-Object -First 1)" }
}

function Get-PcHere {
    <#
    What is known on this PC, in the shape Resolve-PcIdentity takes. -Settings: of the install's manifest, $null without an install.
    Also text (what the hardware mark is made of: never written or shown) and chosen (whether the install's name was chosen in setup).
    #>
    param($Settings, [string]$SystemName = (Get-WtfSystemName), $Keys, [hashtable]$HardwareId = (Get-PcHardwareId), $Part = (Get-PcPart))
    $chosen = "$(Get-PcValue $Settings 'pcName')"
    if (Get-PcNameProblem $chosen) { $chosen = '' }
    $text = Get-PcHardwareText @HardwareId
    [pscustomobject]@{ id = (Get-PcValue $Settings 'pcId'); name = $(if (-not $Settings) { $null } elseif ($chosen) { $chosen } else { $SystemName }); systemName = $SystemName; newId = New-PcId; platform = 'windows'
        hardware = [string[]]@(if ($Keys) { foreach ($k in $Keys.All) { Get-PcHardwareMark -Key $k -Text $text } }); cpu = $Part.Cpu; gpu = $Part.Gpu
        text = $text; chosen = [bool]$chosen }
}

function Use-PcKept {
    <#
    The ID kept from an install of this PC that failed after it had registered (Get-WtfPendingPc): becomes -Here's own, unless an install with
    an ID is here, or one that goes by another name than the ID was registered with. Returns the name to ask for: -PcName, or the
    registered one when a first install is tried again and nobody can look into the database.
    #>
    param([Parameter(Mandatory)]$Here, $Kept, $Database, [string]$PcName, [string]$ContinuePc)
    if (-not $Kept -or "$($Here.id)") { return $PcName }
    $name = if ($PcName) { $PcName } elseif ($ContinuePc) { $ContinuePc } else { "$($Here.name)" }
    if ("$($Here.name)" -and -not (Test-PcSameName $name $Kept.Name)) { return $PcName }
    $Here.id = $Kept.Id
    if ($name -or (Get-PcValue $Database 'readable') -or (Get-PcNameProblem $Kept.Name)) { return $PcName }
    $Kept.Name
}

function Test-PcNameChosen {
    <# Whether a name is recorded as chosen: it is not Windows' own, was given, or had been chosen before. Else the name follows Windows', as ever. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Here, [string]$PcName)
    -not (Test-PcSameName $Name $Here.systemName) -or $Here.chosen -or [bool]$PcName
}

function Read-PcRegistrationKey {
    <# The key for hardware marks in the registration the collector repeats (Select-PcKey's answer); Key is $null without one. #>
    param([Parameter(Mandatory)][string]$Path)
    $text = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '' }
    Select-PcKey -Point @(foreach ($m in [regex]::Matches($text, '(?m)^wtf_pc_key created=(\d+)i,key="([0-9a-f]{64})"')) { @{ key = $m.Groups[2].Value; created = $m.Groups[1].Value } })
}

function Update-PcRegistrationFile {
    <# The model in the registration the collector repeats, after a hardware rescan. Without that file nothing is written. Returns whether it changed. #>
    param([Parameter(Mandatory)][string]$Path, $Part = (Get-PcPart))
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $model = @($Part.Cpu, $Part.Gpu | Where-Object { $_ }) -join '; '
    $was = [IO.File]::ReadAllText($Path)
    if (-not $model) { return $false }
    $field = 'model="' + $model.Replace('\', '\\').Replace('"', '\"') + '"'
    $now = [regex]::Replace($was, '(?m)^(wtf_pc .*?\b)model="(?:[^"\\]|\\.)*"', [Text.RegularExpressions.MatchEvaluator] { param($m) $m.Groups[1].Value + $field })
    if ($now -ceq $was) { return $false }
    Write-RestrictedFile -Path $Path -Content $now
    $true
}

# ------------------------------------------------------------------ the database
# A reader is a script block that takes an InfluxQL query and returns its result (results[0]), whether InfluxDB or Grafana answers it; a
# writer takes lines of line protocol. So everything below works for InfluxDB 1, 2 and 3.
function New-PcReader {
    <# A reader for an InfluxDB, with the headers of a login that can read. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Used by the script block it makes')]
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Database, [hashtable]$Headers = @{})
    $send = Get-Command Invoke-InfluxQL      # a closure does not see what this module imported
    { param([string]$Query) & $send -Url $Url -Database $Database -Query $Query -Headers $Headers }.GetNewClosure()
}

function New-PcGrafanaReader {
    <#
    The same through Grafana, which reads with the login of its data source: for a PC whose own login can only write.
    -Call: the function that sends the request (Invoke-GrafanaApi, given by the caller, so this module needs no Grafana).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Used by the script block it makes')]
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$DatasourceUid, [Parameter(Mandatory)][string]$Database, [Parameter(Mandatory)][scriptblock]$Call)
    { param([string]$Query)
        $r = & $Call $Connection "/api/datasources/proxy/uid/$([uri]::EscapeDataString($DatasourceUid))/query?db=$([uri]::EscapeDataString($Database))&q=$([uri]::EscapeDataString($Query))"
        if ($r.Status -ne 200 -or -not $r.Data -or -not $r.Data.PSObject.Properties['results']) { throw "Grafana's data source did not answer the query (HTTP $($r.Status))." }
        $res = @($r.Data.results)[0]
        if ($res.PSObject.Properties['error'] -and $res.error) { throw $res.error }
        $res
    }.GetNewClosure()
}

function Invoke-PcQuery {
    <#
    A query of a reader, as rows (ConvertFrom-InfluxSeries). {time} in it becomes a limit in time: none, except for InfluxDB 3, which
    refuses to open too many files at once (there are some for every day) and looks only one day back for the values of a tag. There the
    days of -What are asked for, and fewer as long as it says that these are too many files. -Back keeps how many days were answered, by
    -What; the next query starts there.
    #>
    param([Parameter(Mandatory)][scriptblock]$Reader, [int]$Major = 1, [Parameter(Mandatory)][string]$Query, [ValidateSet('registrations', 'values')][string]$What = 'registrations', [hashtable]$Back = @{})
    if ($Major -ne 3) { return @(ConvertFrom-InfluxSeries (& $Reader $Query.Replace(' {time}', '').Replace('{andtime}', ''))) }
    $steps = @($script:PcLookBackDays[$What] | Where-Object { -not $Back[$What] -or $_ -le $Back[$What] })
    foreach ($days in $steps) {
        try {
            $rows = @(ConvertFrom-InfluxSeries (& $Reader $Query.Replace('{time}', "WHERE time > now() - ${days}d").Replace('{andtime}', " AND time > now() - ${days}d")))
            $Back[$What] = $days
            return $rows
        } catch { if ($days -eq $steps[-1] -or (Get-HttpErrorText $_).Message -notmatch 'file limit') { throw } }
    }
}

function Test-PcAccessProblem($ErrorRecord) {
    # Whether a query failed because this login may not read the data: asking again changes nothing. InfluxDB 2 says "database not found" to a token that can only write.
    $e = Get-HttpErrorText $ErrorRecord
    $e.Code -in 401, 403, 404 -or $e.Message -match 'authoriz|authenticat|forbidden|permission|access denied|database not found|HTTP 40[134]\b'
}

function Read-PcDatabaseOnce {
    # Read-PcDatabase without its second try: throws what went wrong.
    param([Parameter(Mandatory)][scriptblock]$Reader, [int]$Major, [string]$SystemName, [string]$Gpu)
    $back = @{}; $ask = @{ Reader = $Reader; Major = $Major; Back = $back }
    # A login that can only write fails here or at the next query: InfluxDB 2 answers some of them with an empty list.
    $null = & $Reader 'SHOW MEASUREMENTS LIMIT 1'
    $keys = Select-PcKey -Point (Invoke-PcQuery @ask -What registrations -Query 'SELECT "key", "created" FROM "wtf_pc_key" {time} GROUP BY "host" ORDER BY time DESC LIMIT 50')
    $registrations = @(Invoke-PcQuery @ask -What registrations -Query 'SELECT "id", "platform", "os_name", "hardware", "model", "version" FROM "wtf_pc" {time} GROUP BY "host" ORDER BY time DESC LIMIT 100')
    $names = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $add = { param([string]$n, $time)
        if (-not $n) { return }
        if (-not $names.ContainsKey($n)) { $names[$n] = [pscustomobject]@{ host = $n; lastSeen = $null; cpu = $null; gpu = $null } }
        $t = ConvertTo-PcTime $time
        if ($t -and (-not $names[$n].lastSeen -or $t -gt $names[$n].lastSeen)) { $names[$n].lastSeen = $t } }
    foreach ($r in Invoke-PcQuery @ask -What values -Query 'SHOW TAG VALUES FROM "wtf_sensor", "hwinfo", "wtf_collector_health", "internal_agent" WITH KEY = "host" {time}') { & $add "$(Get-PcValue $r 'value')" $null }
    # One small measurement of each kind of collector says when a PC sent last.
    foreach ($q in 'SELECT last("readings") AS "v" FROM "wtf_collector_health" {time} GROUP BY "host"', 'SELECT last("metrics_gathered") AS "v" FROM "internal_agent" {time} GROUP BY "host"') {
        foreach ($r in Invoke-PcQuery @ask -What values -Query $q) { & $add "$(Get-PcValue $r 'host')" (Get-PcValue $r 'time') }
    }
    $lookedBack = if ($Major -eq 3) { [pscustomobject][ordered]@{ registrations = $back.registrations; values = $back.values } }
    $registered = @($registrations | ForEach-Object { "$($_.host)" })
    foreach ($n in @($names.Values | Where-Object { $SystemName -and (Test-PcSameName $_.host $SystemName -IgnoreCapitals) -and $registered -cnotcontains $_.host })) {
        $where = "WHERE ""host"" = $(ConvertTo-InfluxQLString $n.host){andtime}"
        try {
            $sensors = @(Invoke-PcQuery @ask -What values -Query "SHOW TAG VALUES FROM ""hwinfo"" WITH KEY = ""sensorName"" $where" | ForEach-Object { "$(Get-PcValue $_ 'value')" })
            $cards = @(Invoke-PcQuery @ask -What values -Query "SHOW TAG VALUES FROM ""nvidia_smi"" WITH KEY = ""name"" $where" | ForEach-Object { "$(Get-PcValue $_ 'value')" })
            $cards += @($sensors | Where-Object { $_ -match '^d?GPU \[#\d+\]: ([^:]+)' } | ForEach-Object { $Matches[1].Trim() })
            $n.cpu = @($sensors | Where-Object { $_ -match '^CPU \[#0\]: ([^:]+)' } | ForEach-Object { $Matches[1].Trim() }) | Select-Object -First 1
            $n.gpu = @(@($cards | Where-Object { (ConvertTo-PcPart $_) -ceq (ConvertTo-PcPart $Gpu) }) + $cards) | Select-Object -First 1
        } catch { Write-Verbose "The CPU and GPU of '$($n.host)' could not be read: $($_.Exception.Message)" }
    }
    [pscustomobject]@{ readable = $true; registrations = $registrations; names = @($names.Values); keys = $keys; problem = ''; failed = $false; lookedBack = $lookedBack }
}

function Read-PcDatabase {
    <#
    .SYNOPSIS
    What the database knows about PCs, in the shape Resolve-PcIdentity takes: readable, failed, registrations, names; also keys (every key
    for the hardware mark, Select-PcKey), problem (why it could not be read, as people may see it) and lookedBack (InfluxDB 3: how many days
    of registrations and of values it let setup search; $null: everything).

    .DESCRIPTION
    Only reads. failed: this login can read, and the look-up failed all the same, twice. names: every name the collector's data is stored
    under, with the time of its last value, and the CPU and GPU that the data of -SystemName (in any capitals) names, for data from before
    PCs were registered. -Gpu: this PC's, to find it among several.
    #>
    param([Parameter(Mandatory)][scriptblock]$Reader, [int]$Major = 1, [string]$SystemName, [string]$Gpu, [double]$RetrySeconds = 2)
    $tries = 0
    while ($true) {
        $tries++
        try { return Read-PcDatabaseOnce -Reader $Reader -Major $Major -SystemName $SystemName -Gpu $Gpu }
        catch {
            $access = Test-PcAccessProblem $_
            if (-not $access -and $tries -lt 2) { Write-Verbose "The look-up of the PCs failed, trying once more: $($_.Exception.Message)"; Start-Sleep -Milliseconds ([int]($RetrySeconds * 1000)); continue }
            return [pscustomobject]@{ readable = $false; registrations = @(); names = @(); keys = (Select-PcKey); problem = (ConvertTo-PcShownText (Get-HttpErrorText $_).Message -Length 200); failed = -not $access; lookedBack = $null }
        }
    }
}

function ConvertTo-PcKeyLine([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][long]$Created, [string]$HostName, $Timestamp) {
    ConvertTo-LineProtocol -Measurement 'wtf_pc_key' -Tags @{ host = $HostName } -Fields @{ key = $Key; created = $Created } -Timestamp $Timestamp
}

function Initialize-PcKey {
    <#
    The database's key for hardware marks, made when there is none: written, and read again after a moment, so that two installs that did
    this together both take the one that was made first. One that missed the other's all the same does no harm: a PC is compared under
    every key the database holds. Returns what Select-PcKey returns.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Used by its script block')]
    param([Parameter(Mandatory)][scriptblock]$Reader, [Parameter(Mandatory)][scriptblock]$Writer, [int]$Major = 1, [Parameter(Mandatory)][string]$HostName, [int]$WaitMilliseconds = 1500)
    $read = { Select-PcKey -Point (Invoke-PcQuery -Reader $Reader -Major $Major -Query 'SELECT "key", "created" FROM "wtf_pc_key" {time} GROUP BY "host" ORDER BY time DESC LIMIT 50') }
    $there = & $read
    if ($there.Key) { return $there }
    $bytes = New-Object byte[] 32
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    $made = [DateTime]::UtcNow
    $own = [pscustomobject]@{ key = -join ($bytes | ForEach-Object { $_.ToString('x2') }); created = ($made.Ticks - 621355968000000000) * 100 }
    & $Writer (ConvertTo-PcKeyLine -Key $own.key -Created $own.created -HostName $HostName -Timestamp $made)
    Start-Sleep -Milliseconds $WaitMilliseconds
    Select-PcKey -Point (@(foreach ($k in (& $read)) { if ($k.Key) { [pscustomobject]@{ key = $k.Key; created = $k.Created } } }) + $own)
}

function ConvertTo-PcRegistrationLine {
    <#
    The points that register a PC: wtf_pc, and wtf_pc_key with the database's key when it is known. Without -HostName they have no host tag
    and no time: that is the text of the file the collector sends again every day (Telegraf adds both). What is not known is written as an
    empty text: Telegraf drops a point that only has a field more than the one before, so a model found later would wait for a day.
    #>
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$SystemName, [string]$Hardware, [string]$Model, [Parameter(Mandatory)][string]$Version,
        [string]$Key, [long]$KeyCreated, [string]$HostName, $Timestamp)
    $fields = @{ id = $Id; platform = 'windows'; os_name = $SystemName; hardware = $Hardware; model = $Model; version = $Version }
    ConvertTo-LineProtocol -Measurement 'wtf_pc' -Tags @{ host = $HostName } -Fields $fields -Timestamp $Timestamp
    if ($Key) { ConvertTo-PcKeyLine -Key $Key -Created $KeyCreated -HostName $HostName -Timestamp $Timestamp }
}

# ------------------------------------------------------------------ what people read
function Get-PcAgeText {
    <# When a PC sent last, in words: "now", "3 hours ago", "3 days ago". #>
    param($LastSeen, [DateTime]$Now = [DateTime]::UtcNow)
    $t = ConvertTo-PcTime $LastSeen
    if (-not $t) { return 'at an unknown time' }
    $s = ($Now.ToUniversalTime() - $t).TotalSeconds
    if ($s -le $script:PcRunningSeconds) { return 'now' }
    $n, $unit = if ($s -lt 7200) { [int][Math]::Floor($s / 60); 'minute' } elseif ($s -lt 172800) { [int][Math]::Floor($s / 3600); 'hour' } else { [int][Math]::Floor($s / 86400); 'day' }
    "$n $unit$(if ($n -ne 1) { 's' }) ago"
}

function Get-PcProblemText([string]$Problem) {
    # Why the database could not be read, in brackets after a sentence; nothing when it is not known.
    $p = (ConvertTo-PcShownText $Problem -Length 200).TrimEnd('.')
    if ($p) { " ($p)" }
}

function Get-PcLookBackText($LookedBack) {
    # How far back an InfluxDB 3 was searched (Read-PcDatabase, lookedBack): a PC that was off for longer does not exist for setup. Nothing for the others, which are searched completely.
    if ($LookedBack) { "InfluxDB 3 let setup look back $($LookedBack.registrations) days for registered PCs and $($LookedBack.values) days for the data of others. A PC that sent nothing in that time is not in the list." }
}

function Get-PcQuestion {
    <# The question of an answer with action "ask" (Resolve-PcIdentity), and what each choice means: Title, Text, Options (Name, Label, Description), New (Label, Description). -Problem: why the look-up failed. #>
    param([Parameter(Mandatory)]$Decision, [AllowEmptyCollection()][object[]]$Known = @(), [DateTime]$Now = [DateTime]::UtcNow, [string]$Problem)
    $options = @(foreach ($n in $Decision.options) {
            $p = @($Known | Where-Object { Test-PcSameName $_.Name $n })[0]
            $running = [bool]@($Decision.running | Where-Object { Test-PcSameName $_ $n }).Count
            $about = @("last seen $(Get-PcAgeText $(if ($p) { $p.LastSeen }) $Now)", "$(if ($p) { if ($p.Model) { $p.Model } else { @($p.Cpu, $p.Gpu | Where-Object { $_ }) -join '; ' } })", $(if ($p -and $p.Platform) { switch ($p.Platform) { 'windows' { 'Windows' } 'linux' { 'Linux' } default { 'another system' } } })) | Where-Object { $_ }
            [pscustomobject]@{ Name = $n; Label = "Continue $n"; Description = "$($about -join ', ')$(if ($running) { ' (still sending)' })" } })
    $first = if ($options.Count) { $options[0].Name } else { '' }
    $title, $text = switch ($Decision.reason) {
        'choose' { 'Continue which PC?'; "From now on this PC's data goes on under that name. What it recorded until now stays under its present name; nothing is moved." }
        'same-hardware' { 'This PC is known'; "This PC's hardware is in the database as $first. Continuing adds to its history." }
        'other-platform' { 'This PC is known under another system'; "The same hardware is in the database as $first, with another operating system. Most people keep the two apart." }
        'name-taken' { 'The name is taken'; "Another PC already stores its data as $first. Two PCs with one name would mix their data." }
        'unregistered-data' { 'There is data under this name'; "The database has data of a PC named $first. If it is this PC, continue its history; if not, choose another name." }
        'look-up-failed' { 'The database could not be searched'; "The look-up of the PCs it knows failed$(Get-PcProblemText $Problem). So nobody can tell whether it knows this PC from before, or whether another PC has this name: then the data of both would mix." }
        default { 'Is this a new PC?'; 'This PC has no usable hardware ID, so setup cannot tell whether the database knows it.' }
    }
    if (@($Decision.running).Count -and $Decision.reason -ne 'choose') { $text += " Values for $(@($Decision.running) -join ', ') arrived within the last 2 minutes: if another PC or install sends them, their data would mix." }
    [pscustomobject]@{ Title = $title; Text = $text; Options = $options; New = [pscustomobject]@{ Label = 'Use a name of its own'; Description = "suggested: $($Decision.name). Windows' own PC name does not change" } }
}

function Get-PcStopMessage {
    <# Why setup stops (Resolve-PcIdentity, action "stop"), and the options that answer it. -Given: the name or PC that was given. #>
    param([Parameter(Mandatory)]$Decision, [string]$Given, [string]$Problem)
    $list = @($Decision.options) -join ', '; $one = "$(@($Decision.options)[0])"
    $both = "Pass -ContinuePc $one if it is this PC (its history goes on), or -PcName with a name of its own, for example -PcName $($Decision.name)."
    switch ($Decision.reason) {
        'bad-name' { "-PcName '$($Given -replace '\p{C}', '?')' cannot be used: $(Get-PcNameProblem $Given) For example: -PcName $($Decision.name)." }
        'not-checked' { "-ContinuePc needs a look at the database, and no login here can read it$(Get-PcProblemText $Problem). Pass -ReadUsername and -ReadPassword (InfluxDB 1.x) or -ReadToken, or a Grafana token." }
        'look-up-failed' { "The PCs the database knows could not be looked up$(Get-PcProblemText $Problem), so nobody can tell whether it knows this PC from before, or whether another PC has this name. Run this again$(if (-not $Given) { ", or pass -PcName with a name that no other PC has, for example -PcName $($Decision.name), to go on without the look-up" } else { ': -ContinuePc needs it' })." }
        'no-other' { 'The database knows no other PC to continue.' }
        'not-found' { "The database has no PC named '$($Given -replace '\p{C}', '?')'$(if ($list) { ". It knows: $list" })." }
        'still-running' { "This PC's hardware is in the database as $one, and values for that name arrived within the last 2 minutes, so another install may still send them. Stop that one and run this again, or pass -ContinuePc $one to continue all the same, or -PcName for a name of its own." }
        'several' { "This PC's hardware is in the database under several names: $list. Pass -ContinuePc with the one to continue, or -PcName for a name of its own." }
        'other-platform' { "The same hardware is in the database as $one, with another operating system. Pass -PcName $($Decision.name) to keep the two apart, or -ContinuePc $one to go on with its history." }
        'name-taken' { "Another PC stores its data as $one, and two PCs with one name would mix their data. $both" }
        'unregistered-data' { "The database already has data of a PC named $one, and nothing says whether it is this one. $both" }
        default { "Which PC this is could not be decided ($($Decision.reason)). $both" }
    }
}

Export-ModuleMember -Function New-PcId, Get-ProposedPcName, Get-PcHardwareText, Get-PcHardwareMark, Select-PcKey, ConvertTo-PcPart, Test-PcPartMatch, Test-PcModelMatch, ConvertTo-PcShownText, Test-PcSameName, Get-PcProblemText, Get-PcLookBackText, Get-KnownPc, Resolve-PcIdentity, Get-PcChoice, Get-PcAnswer, Get-PcOverview,
    Get-PcHardwareId, Get-PcPart, Get-PcHere, Use-PcKept, Test-PcNameChosen, Read-PcRegistrationKey, Update-PcRegistrationFile, New-PcReader, New-PcGrafanaReader, Read-PcDatabase, Initialize-PcKey, ConvertTo-PcRegistrationLine, Get-PcAgeText, Get-PcQuestion, Get-PcStopMessage
