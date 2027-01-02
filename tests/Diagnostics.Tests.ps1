# Diagnostics export (src/scripts/Diagnostics.psm1, DiagnosticsCsv.cs): the export schema per privacy mode, the
# queries, the CSV transform, the final privacy check of the archive, the protected store, and the tray's copy.
BeforeDiscovery { $script:isAdminD = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Diagnostics.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Tray.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\FrameCapture.psm1') -Force
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    function Invoke-Transform([string]$Csv, [string[]]$Columns, [string[]]$Rules, [string[]]$Tags = @(), [string[]]$Known = @(), [bool]$Shareable = $true, [long]$Max = 1000, [bool]$DropLast = $false) {
        $in = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.csv'); $out = "$in.out"
        [IO.File]::WriteAllText($in, $Csv, (New-Object Text.UTF8Encoding $false))
        $r = [Wtf.DiagCsv]::Transform($in, $out, $Columns, $Rules, $Tags, $Known, $Shareable, $Max, $DropLast)
        [pscustomobject]@{ Result = $r; Text = [IO.File]::ReadAllText($out) }
    }
    function New-TestZip([hashtable]$Entries) {
        $p = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.zip')
        $z = [IO.Compression.ZipFile]::Open($p, 'Create')
        try { foreach ($k in $Entries.Keys) { $w = New-Object IO.StreamWriter($z.CreateEntry($k).Open()); try { $w.Write($Entries[$k]) } finally { $w.Dispose() } } } finally { $z.Dispose() }
        $p
    }
    $script:Identity = [pscustomobject]@{
        Known   = @(@{ Kind = 'the PC name'; Value = 'MYPC-01' }, @{ Kind = 'a serial number'; Value = 'S9ZZ12345' }, @{ Kind = 'a network address'; Value = '192.168.7.20' }, @{ Kind = 'a user name'; Value = 'alice' })
        Secrets = @(@{ Kind = 'the InfluxDB password'; Value = 'pa55-word-xyz' })
    }
    $script:Clean = @{ 'README.txt' = "hello`r`n"; 'manifest.json' = '{"privacy":"shareable","version":"1.11.0","driver":"581.57"}'; 'metrics/hwinfo.csv' = "time,sensorName`n2026-12-10T10:00:00.000Z,Drive: Samsung SSD (serial removed) [C:]`n" }
}

Describe 'The export schema and the queries' {
    It 'leaves out which PC this is: the registration, its key and the hardware mark' {
        @((Get-DiagnosticsSchema).Keys | Where-Object { $_ -match 'wtf_pc' }).Count | Should -Be 0
        foreach ($t in (Get-DiagnosticsSchema).Values) { @(@($t.Tags) + @($t.Text) | Where-Object { $_ -in 'hardware', 'key', 'id', 'os_name', 'host' }).Count | Should -Be 0 }
    }
    It 'keeps only allowed tags and text fields in a shareable export, all of them in a full one' {
        $f = @{ driver_version = 'string'; serial = 'string'; uuid_text = 'string'; temperature_gpu = 'integer'; power_draw = 'float' }
        $s = Get-DiagnosticsColumn -Measurement nvidia_smi -Tags host, name, uuid, index -Fields $f -Mode Shareable
        $s.Tags | Should -Be @('name', 'index')
        $s.Text | Should -Be @('driver_version')
        $s.Numeric | Should -Be @('power_draw', 'temperature_gpu')
        $full = Get-DiagnosticsColumn -Measurement nvidia_smi -Tags host, name, uuid, index -Fields $f -Mode Full
        $full.Tags | Should -Contain 'host'; $full.Tags | Should -Contain 'uuid'; $full.Text | Should -Contain 'serial'
    }
    It 'keeps no event message, note or benchmark name in a shareable export' {
        $e = Get-DiagnosticsColumn -Measurement win_eventlog -Tags host, Source, EventID, Level -Fields @{ Message = 'string'; Data_0 = 'string'; Opcode = 'integer' }
        $e.Text | Should -BeNullOrEmpty; $e.Tags | Should -Not -Contain 'host'
        $a = Get-DiagnosticsColumn -Measurement wtf_annotation -Tags host, category, kind -Fields @{ text = 'string'; title = 'string' }
        $a.Text | Should -BeNullOrEmpty
        $a.Anchor | Should -Not -BeNullOrEmpty          # rows still come back (marker kinds and times), the anchor is not written
        $b = Get-DiagnosticsColumn -Measurement wtf_benchmark -Tags host, benchmark, session -Fields @{ notes = 'string'; sampled_fps_app = 'string'; fps = 'float' }
        $b.Tags | Should -Not -Contain 'benchmark'; $b.Text | Should -BeNullOrEmpty
    }
    It 'refuses a measurement outside the schema' { { Get-DiagnosticsColumn -Measurement secrets -Fields @{ x = 'float' } } | Should -Throw '*schema*' }
    It 'names every column, restricts to this PC and the window, and escapes the host name' {
        $e = [DateTime]::UtcNow
        $raw = Get-DiagnosticsPlan -Start $e.AddMinutes(-15) -End $e
        $c = Get-DiagnosticsColumn -Measurement win_cpu -Tags host, instance, objectname -Fields @{ Percent_Processor_Time = 'float' }
        $q = Get-DiagnosticsQuery -Measurement win_cpu -HostName "o'brien" -Plan $raw -Columns $c -RowLimit 5
        $q.Query | Should -BeLike 'SELECT "Percent_Processor_Time", "instance", "objectname" FROM "win_cpu" WHERE "host" = ''o\''brien'' AND time >= ''*'' AND time < ''*'' ORDER BY time ASC LIMIT 5'
        $q.Query | Should -Not -Match '\*'
        $q.Columns | Should -Be @('time', 'instance', 'objectname', 'Percent_Processor_Time')
        $q.Aggregated | Should -BeFalse
    }
    It 'aggregates only HWiNFO readings, only past 15 minutes, with a series limit (LIMIT would count per series)' {
        $e = [DateTime]::UtcNow
        $agg = Get-DiagnosticsPlan -Start $e.AddMinutes(-30) -End $e
        $c = Get-DiagnosticsColumn -Measurement hwinfo -Tags host, sensorName, readingName, unit, sensorType, sensorId -Fields @{ temp = 'float' }
        $q = Get-DiagnosticsQuery -Measurement hwinfo -HostName pc -Plan $agg -Columns $c
        $q.Query | Should -BeLike 'SELECT mean("temp") AS "mean_temp", max("temp") AS "max_temp" FROM "hwinfo" WHERE "host" = ''pc'' AND *GROUP BY time(10s), "sensorName", "readingName", "unit", "sensorType" fill(none) SLIMIT 3000'
        $q.Aggregated | Should -BeTrue
        (Get-DiagnosticsQuery -Measurement hwinfo -HostName pc -Plan $agg -Columns $c -SeriesLimit 0).Query | Should -BeLike '*fill(none)'
        (Get-DiagnosticsQuery -Measurement win_cpu -HostName pc -Plan $agg -Columns (Get-DiagnosticsColumn -Measurement win_cpu -Fields @{ x = 'float' })).Aggregated | Should -BeFalse
        { Get-DiagnosticsQuery -Measurement 'x" ; DROP' -HostName pc -Plan $agg -Columns $c } | Should -Throw
        { Get-DiagnosticsPlan -Start $e.AddHours(-25) -End $e } | Should -Throw '*24 hours*'
        { Get-DiagnosticsPlan -Start $e -End $e.AddHours(1) } | Should -Throw '*future*'
    }
}

Describe 'The CSV transform (DiagnosticsCsv.cs)' {
    It 'reads quoted values with commas, quotes, line breaks and Unicode, and writes them back as CSV' {
        $u = "Grafikkarte $([char]0xB0)C $([char]0x3BC)s $([char]0x6E29)"
        $t = Invoke-Transform -Csv ('name,tags,time,note' + "`r`n" + 'x,,1765000000000,"a, ""quoted"" ' + "`n" + 'line"' + "`r`n" + "x,,1765000001000,$u`r`n") -Columns time, note -Rules time, text -Shareable $false
        $t.Result.Rows | Should -Be 2
        $t.Text | Should -BeExactly ('time,note' + "`n" + '2025-12-06T05:46:40.000Z,"a, ""quoted"" ' + "`n" + 'line"' + "`n" + "2025-12-06T05:46:41.000Z,$u`n")
    }
    It 'keeps negative numbers and version strings, and disarms spreadsheet formulas' {
        $t = Invoke-Transform -Csv ("name,tags,time,v,drv,txt`n" + 'x,,1,-12.5,581.57,"=HYPERLINK(""x"")"' + "`nx,,2,1e-3,10.0.26100.1,+1 call`nx,,3,-0,32.0.15.6614,@SUM(A1)`n") -Columns time, v, drv, txt -Rules time, num, text, text
        $lines = $t.Text -split "`n"
        $lines[1] | Should -BeExactly '1970-01-01T00:00:00.001Z,-12.5,581.57,"''=HYPERLINK(""x"")"'
        $lines[2] | Should -BeExactly '1970-01-01T00:00:00.002Z,1e-3,10.0.26100.1,''+1 call'
        $lines[3] | Should -BeExactly '1970-01-01T00:00:00.003Z,-0,32.0.15.6614,''@SUM(A1)'
    }
    It 'reads InfluxDB 3 times (RFC 3339) and nanoseconds, and refuses anything else as a time' {
        (Invoke-Transform -Csv "time,v`n2026-12-10T10:00:00.123456789Z,1`n" -Columns time, v -Rules time, num).Text | Should -Match '2026-12-10T10:00:00.123Z,1'
        (Invoke-Transform -Csv "time,v`n1765000000000000000,1`n" -Columns time, v -Rules time, num).Text | Should -Match '2025-12-06T05:46:40.000Z'
        { Invoke-Transform -Csv "time,v`nyesterday,1`n" -Columns time, v -Rules time, num } | Should -Throw '*unexpected response*'
    }
    It 'refuses a row with the wrong number of values, and an answer without a time column' {
        { Invoke-Transform -Csv "name,tags,time,v`nx,,1,2,3`n" -Columns time, v -Rules time, num } | Should -Throw
        { Invoke-Transform -Csv "name,error`nx,boom`n" -Columns time, v -Rules time, num } | Should -Throw
    }
    It 'takes tags from the aggregated "tags" column (escaped as line protocol), skips repeated headers and counts series' {
        $csv = "name,tags,time,mean_temp`n" +
            "hwinfo,""sensorName=CPU\ [#0]:\ AMD\,\ X,readingName=Core\=1,unit=C"",1,40.5`n" +
            "name,tags,time,mean_temp`n" +
            "hwinfo,""sensorName=Drive:\ Samsung\ SSD\ (S9ZZ12345)\ [C:],readingName=Temp,unit=C"",1,30`n"
        $t = Invoke-Transform -Csv $csv -Columns time, sensorName, readingName, unit, mean_temp -Rules time, text, text, text, num -Tags sensorName, readingName, unit
        $t.Result.Rows | Should -Be 2; $t.Result.Series | Should -Be 2
        $t.Text | Should -Match '"CPU \[#0\]: AMD, X",Core=1,C,40.5'
        $t.Text | Should -Match 'Drive: Samsung SSD \(serial removed\) \[C:\],Temp'
        $t.Text | Should -Not -Match 'S9ZZ'
    }
    It 'removes this PC''s known values and GPU UUIDs in a shareable export, by whole value (an address is not matched inside a version)' {
        $csv = "time,host,name,v`n1,MYPC-01,GPU-12345678-1234-1234-1234-123456789abc,10.0.0.1`n2,x,mypc-01 ok,110.0.0.15`n"
        $t = Invoke-Transform -Csv $csv -Columns time, host, name, v -Rules time, text, text, text -Known MYPC-01, 10.0.0.1
        $t.Text | Should -Not -Match '(?i)mypc|12345678-1234'
        $t.Text | Should -Match 'GPU-<removed>'
        $t.Text | Should -Match '110\.0\.0\.15'
        (Invoke-Transform -Csv $csv -Columns time, host -Rules time, text -Known MYPC-01 -Shareable $false).Text | Should -Match 'MYPC-01'
    }
    It 'stops at the row limit, and drops the last (maybe cut) record of a download cut by the byte limit' {
        $csv = "time,v`n" + ((1..10 | ForEach-Object { "$_,$_" }) -join "`n") + "`n"
        $t = Invoke-Transform -Csv $csv -Columns time, v -Rules time, num -Max 4
        $t.Result.Rows | Should -Be 4; $t.Result.RowLimitReached | Should -BeTrue
        $t.Result.LastTime | Should -Be '1970-01-01T00:00:00.004Z'
        (Invoke-Transform -Csv "time,v`n1,1`n2,2`n3,3" -Columns time, v -Rules time, num -DropLast $true).Result.Rows | Should -Be 2
    }
}

Describe 'The final privacy check of the archive' {
    It 'passes a clean export (version numbers are not addresses)' {
        Test-DiagnosticsArchive -Path (New-TestZip $Clean) -Identity $Identity -Mode Shareable | Should -Be 3
    }
    It 'fails on <What> in <Where>, without repeating the value' -TestCases @(
        @{ What = 'the PC name'; Where = 'report.md'; Text = "# Report for mypc-01`n" }
        @{ What = 'a serial number'; Where = 'manifest.json'; Text = '{"error":"drive S9ZZ12345 failed"}' }
        @{ What = 'a network address'; Where = 'README.txt'; Text = "InfluxDB at http://192.168.7.20:8086 did not answer`n" }
        @{ What = 'a user name'; Where = 'events.csv'; Text = "time,msg`n1,C:\Users\Alice\x`n" }
        @{ What = 'an e-mail address'; Where = 'report.json'; Text = '{"note":"mail bob@example.com"}' }
        @{ What = 'an IPv6 address'; Where = 'metrics/win_net.csv'; Text = "time,instance`n1,fe80::1c2b:3d4e:5f60:7182`n" }
        @{ What = 'a MAC address'; Where = 'metrics/win_net.csv'; Text = "time,mac`n1,3C-7C-3F-11-22-33`n" }
        @{ What = 'an account SID'; Where = 'report.json'; Text = '{"user":"S-1-5-21-1111-2222-3333-1001"}' }
        @{ What = 'a network path'; Where = 'report.md'; Text = "saved to \\nas\share\x`n" }
        @{ What = 'a profile folder'; Where = 'report.json'; Text = '{"p":"C:\\Users\\carol\\game.exe"}' }
        @{ What = 'a GPU UUID'; Where = 'metrics/nvidia_smi.csv'; Text = "time,uuid`n1,GPU-abcdef12-3456-7890-abcd-ef1234567890`n" }
        @{ What = 'the InfluxDB password'; Where = 'README.txt'; Text = "login failed for pa55-word-xyz`n" }
    ) {
        $e = $Clean.Clone(); $e[$Where] = $Text
        $err = { Test-DiagnosticsArchive -Path (New-TestZip $e) -Identity $Identity -Mode Shareable } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeLike "Privacy check failed: $What on line * of $Where."
        $err.Exception.Message | Should -Not -Match '(?i)mypc|S9ZZ|192\.168|alice|bob@|pa55'
    }
    It 'checks entry names, and refuses an unexpected file' {
        $e = $Clean.Clone(); $e['metrics/MYPC-01.csv'] = 'x'
        { Test-DiagnosticsArchive -Path (New-TestZip $e) -Identity $Identity } | Should -Throw 'Privacy check failed*'
        $e = $Clean.Clone(); $e['../evil.txt'] = 'x'
        { Test-DiagnosticsArchive -Path (New-TestZip $e) -Identity $Identity } | Should -Throw '*unexpected file*'
    }
    It 'checks a full export for credentials only' {
        $e = $Clean.Clone(); $e['report.md'] = "# mypc-01 S9ZZ12345 bob@example.com`n"
        Test-DiagnosticsArchive -Path (New-TestZip $e) -Identity $Identity -Mode Full | Should -Be 4
        $e['README.txt'] = "pa55-word-xyz`n"
        { Test-DiagnosticsArchive -Path (New-TestZip $e) -Identity $Identity -Mode Full } | Should -Throw '*the InfluxDB password*'
    }
    It 'collects this PC''s identifiers and the connection''s credentials, but not a loopback address' {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('wtfreader:s3cret-pass-1'))
        $conn = [pscustomobject]@{ Url = 'http://127.0.0.1:9'; Major = 1; Database = 'x'; Organization = $null; Headers = @{ Authorization = "Basic $b64" }; Host = $null }
        $id = Get-DiagnosticsIdentity -HostName 'TESTHOST-9' -Connection $conn -DataRoot (Join-Path $TestDrive 'none')
        $known = @($id.Known | ForEach-Object { $_.Value })
        $known | Should -Contain 'TESTHOST-9'; $known | Should -Contain $env:COMPUTERNAME; $known | Should -Contain 'wtfreader'
        $known | Should -Not -Contain '127.0.0.1'
        @($id.Secrets | ForEach-Object { $_.Value }) | Should -Contain 's3cret-pass-1'
        @($id.Secrets | ForEach-Object { $_.Value }) | Should -Contain $b64
        foreach ($k in $id.Known) { Test-DiagnosticsIdentifierValue $k.Value | Should -BeTrue -Because $k.Kind }
    }
    It 'does not treat a generic account name (telegraf, admin) as an identifier; its password stays a secret' {
        # An InfluxDB that does not answer, without the two seconds of each query: the test above has a real one.
        Mock -ModuleName Diagnostics Invoke-WtfQuery { throw 'Unable to connect to the remote server' }
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('telegraf:s3cret-pass-2'))
        $conn = [pscustomobject]@{ Url = 'http://127.0.0.1:9'; Major = 1; Database = 'x'; Organization = $null; Headers = @{ Authorization = "Basic $b64" }; Host = $null }
        $id = Get-DiagnosticsIdentity -HostName 'TESTHOST-9' -Connection $conn -DataRoot (Join-Path $TestDrive 'none')
        @($id.Known | ForEach-Object { $_.Value }) | Should -Not -Contain 'telegraf'
        @($id.Secrets | ForEach-Object { $_.Value }) | Should -Contain 's3cret-pass-2'
        Should -Invoke -ModuleName Diagnostics Invoke-WtfQuery -Times 4 -Exactly
    }
    It 'knows the drive serial numbers in a 2.0 hardware profile, and in the 1.x one an upgrade kept' {
        $root = Join-Path $TestDrive 'data-2.0'; $data = Join-Path $root 'telegraf'; [void][IO.Directory]::CreateDirectory($data)
        Mock -ModuleName Diagnostics Read-WtfManifest { [pscustomobject]@{ settings = [pscustomobject]@{}; paths = [pscustomobject]@{ dataDir = $data } } }.GetNewClosure()
        [IO.File]::WriteAllText((Join-Path $data 'hardware-profile.json'), '{"SchemaVersion":2,"Readings":[{"sensor":"drive[0]","sourceSensorName":"S.M.A.R.T.: WDC WD40 (WD-NEW2468)"}]}')
        [IO.File]::WriteAllText((Join-Path $data 'hardware-profile-1.x.json'), '{"SchemaVersion":1,"Readings":[{"Sensor":"S.M.A.R.T.: WDC WD40 (WD-OLD1357)"}]}')
        $known = @((Get-DiagnosticsIdentity -HostName 'TESTHOST-9' -DataRoot $root).Known | ForEach-Object { $_.Value })
        $known | Should -Contain 'WD-NEW2468'
        $known | Should -Contain 'WD-OLD1357'
    }
    It 'records failures as a category, never the text of the error' {
        Get-DiagnosticsFailureKind 'InfluxDB answered HTTP 401: user alice at 192.168.7.20' | Should -BeExactly 'InfluxDB answered HTTP 401'
        Get-DiagnosticsFailureKind 'InfluxDB did not answer (Timeout).' | Should -BeExactly 'InfluxDB did not answer'
        Get-DiagnosticsFailureKind 'C:\Users\alice: access denied' | Should -BeExactly 'export failed'
    }
    It 'finds drive serial numbers in HWiNFO names and ignores firmware placeholders' {
        Get-DriveSerialFromSensor -SensorName @('Drive: Samsung SSD 980 PRO 2TB (S6B0XX00000) [C:]', 'S.M.A.R.T.: WDC WD40 (WD-ABC123)', 'CPU [#0]: AMD Ryzen 7 (Zen 4)', 'Drive: X (ab)') |
            Should -Be @('S6B0XX00000', 'WD-ABC123')
        foreach ($v in 'To be filled by O.E.M.', 'Default string', '0', '00000000', 'None', '00000000-0000-0000-0000-000000000000', 'abc') { Test-DiagnosticsIdentifierValue $v | Should -BeFalse -Because $v }
        Test-DiagnosticsIdentifierValue 'S6B0XX00000' | Should -BeTrue
    }
    It 'says in the README what is shareable, aggregated, cut short, failed or empty' {
        $e = [DateTime]::UtcNow; $plan = Get-DiagnosticsPlan -Start $e.AddMinutes(-60) -End $e
        $res = @([pscustomobject]@{ name = 'hwinfo'; status = 'ok'; lastTime = $null; failure = $null }
            [pscustomobject]@{ name = 'win_cpu'; status = 'truncated'; lastTime = '2026-12-10T10:30:00.000Z'; failure = $null }
            [pscustomobject]@{ name = 'diskio'; status = 'failed'; lastTime = $null; failure = 'InfluxDB did not answer' }
            [pscustomobject]@{ name = 'wtf_downtime'; status = 'empty'; lastTime = $null; failure = $null })
        $t = New-DiagnosticsReadme -Plan $plan -Results $res -Mode Shareable -Version '1.11.0'
        $t | Should -Match 'per 10 seconds'
        $t | Should -Match 'Privacy: SHAREABLE'
        $t | Should -Match 'CUT SHORT.*win_cpu \(up to 2026-12-10T10:30:00.000Z\)'
        $t | Should -Match 'Not exported.*diskio \(InfluxDB did not answer\)'
        $t | Should -Match 'No data in the window: wtf_downtime'
        New-DiagnosticsReadme -Plan $plan -Mode Full -Version '1.11.0' | Should -Match '(?s)Privacy: FULL.*Do not post it'
    }
}

Describe '2.0 sensor data in the export' {
    It 'keeps the identity tags of wtf_sensor, not host or network adapter names, in a shareable export' {
        $tags = 'host', 'component', 'sensor', 'reading', 'unit', 'source', 'nicName', 'gpuIndex', 'driveId', 'process', 'name', 'hwinfoReading', 'addedTag'
        $c = Get-DiagnosticsColumn -Measurement wtf_sensor -Tags $tags -Fields @{ value = 'float' }
        $c.Tags | Should -Be @('component', 'sensor', 'reading', 'unit', 'source', 'gpuIndex', 'name', 'driveId', 'process', 'hwinfoReading')
        $c.Numeric | Should -Be @('value')
        (Get-DiagnosticsColumn -Measurement wtf_sensor -Tags $tags -Fields @{ value = 'float' } -Mode Full).Tags | Should -Contain 'nicName'
        $h = Get-DiagnosticsColumn -Measurement wtf_collector_health -Tags host, source -Fields @{ written = 'integer'; state = 'string' }
        $h.Tags | Should -Be @('source'); $h.Text | Should -Be @('state'); $h.Numeric | Should -Be @('written')
    }
    It 'aggregates wtf_sensor past 15 minutes, per identity, and marks the sensor identity for numbering adapters' {
        $e = [DateTime]::UtcNow
        $plan = Get-DiagnosticsPlan -Start $e.AddMinutes(-30) -End $e
        $plan.Resolution | Should -Be 'Sensor readings: 10s mean and max'
        $c = Get-DiagnosticsColumn -Measurement wtf_sensor -Tags component, sensor, reading, unit -Fields @{ value = 'float' }
        $q = Get-DiagnosticsQuery -Measurement wtf_sensor -HostName pc -Plan $plan -Columns $c
        $q.Query | Should -BeLike 'SELECT mean("value") AS "mean_value", max("value") AS "max_value" FROM "wtf_sensor" WHERE "host" = ''pc'' AND *GROUP BY time(10s), "component", "sensor", "reading", "unit" fill(none) SLIMIT 3000'
        $q.Rules[[array]::IndexOf($q.Columns, 'sensor')] | Should -Be 'adapter'
        $q.Rules[[array]::IndexOf($q.Columns, 'component')] | Should -Be 'text'
        (Get-DiagnosticsQuery -Measurement hwinfo -HostName pc -Plan $plan -Columns (Get-DiagnosticsColumn -Measurement hwinfo -Tags sensorName -Fields @{ temp = 'float' })).Rules | Should -Not -Contain 'adapter'
    }
    It 'exports wtf_sensor with network adapters numbered and no adapter name, shareable; named in a full export' {
        Mock -ModuleName Diagnostics Invoke-WtfQuery {
            $col, $vals = if ($Query -like 'SHOW FIELD KEYS*') { 'fieldKey', @(, @('value', 'float')) }
                elseif ($Query -like 'SHOW TAG KEYS*') { 'tagKey', @(@('host'), @('component'), @('sensor'), @('reading'), @('unit'), @('nicName')) }
                else { throw "unexpected $Query" }
            [pscustomobject]@{ series = @([pscustomobject]@{ columns = @(if ($col -eq 'fieldKey') { 'fieldKey', 'fieldType' } else { $col }); values = $vals }) }
        }
        Mock -ModuleName Diagnostics Save-InfluxCsv {
            # What InfluxDB answers: the measurement in "name", then the columns asked for.
            $header = if ($Query -like '*"nicName"*') { 'name,tags,time,component,nicName,reading,sensor,unit,value' } else { 'name,tags,time,component,reading,sensor,unit,value' }
            $rows = foreach ($n in @(@('Contoso VPN', 'nic[contoso_vpn]'), @('Home LAN of A', 'nic[home_lan_of_a]'), @('Contoso VPN', 'nic[contoso_vpn]'))) {
                if ($Query -like '*"nicName"*') { "wtf_sensor,,1,network,$($n[0]),nic_rate,$($n[1]),bytes_per_second,5" } else { "wtf_sensor,,1,network,nic_rate,$($n[1]),bytes_per_second,5" }
            }
            $cpu = if ($Query -like '*"nicName"*') { 'wtf_sensor,,2,cpu,,x,cpu,percent,1' } else { 'wtf_sensor,,2,cpu,x,cpu,percent,1' }
            [IO.File]::WriteAllText($Path, ((@($header) + @($rows) + $cpu) -join "`n") + "`n")
            [pscustomobject]@{ Bytes = 10; ByteLimitReached = $false }
        }
        $conn = [pscustomobject]@{ Major = 1 }
        $e = [DateTime]::UtcNow; $plan = Get-DiagnosticsPlan -Start $e.AddMinutes(-10) -End $e
        $text = {
            param($mode)
            $raw = Join-Path $TestDrive "raw-$mode"; $out = Join-Path $TestDrive "out-$mode"
            [void][IO.Directory]::CreateDirectory($raw); [void][IO.Directory]::CreateDirectory($out)
            $r = Export-DiagnosticsMeasurement -Connection $conn -Measurement wtf_sensor -HostName pc -Plan $plan -RawDir $raw -OutDir $out -Mode $mode
            $r.status | Should -Be 'ok' -Because "$($r.detail)"
            [IO.File]::ReadAllText((Join-Path $out 'wtf_sensor.csv'))
        }
        $shareable = & $text 'Shareable'
        $shareable | Should -Not -Match '(?i)contoso|home'
        $shareable | Should -Match 'nic\[adapter 1\],nic_rate[^\n]*\n[^\n]*nic\[adapter 2\],nic_rate[^\n]*\n[^\n]*nic\[adapter 1\],nic_rate'
        $shareable | Should -Match ',cpu,cpu,x,percent,1' -Because 'other sensors keep their identity'
        $full = & $text 'Full'
        $full | Should -Match 'Contoso VPN'; $full | Should -Match 'nic\[home_lan_of_a\]'
    }
    It 'finds this PC''s identifiers in the form 2.0 sensor names have: lower case, other characters as one underscore' {
        # As HwinfoMapper.NormalizeName writes them: other[presentmon_...], addon[...].
        $known = 'DESK-TOP.42', 'Ann  O''Neil', 'SER-12--34', '10.0.0.1'
        $re = [Wtf.DiagCsv]::KnownRegex($known)
        foreach ($c in @(@('other[presentmon_desk_top_42_exe]', 'desk_top_42'), @('addon[ann_o_neil_s_hub]', 'ann_o_neil'), @('drive[disk_ser_12_34]', 'ser_12_34'), @('other[link_10_0_0_1]', '10_0_0_1'))) {
            [Wtf.DiagCsv]::Sanitize($c[0], $re) | Should -Be $c[0].Replace($c[1], '<removed>')
            $kinds = [string[]]@('k') * $known.Count
            [Wtf.DiagCsv]::FindLeak((New-Object IO.StringReader $c[0]), $null, $null, $known, $kinds, $null, $null) | Should -Be 'k on line 1' -Because 'the last check before the ZIP knows this form too'
        }
        [Wtf.DiagCsv]::Sanitize('DESK-TOP.42 and Ann  O''Neil', $re) | Should -Be '<removed> and <removed>'      # as written, as before
        foreach ($same in 'other[link_10_0_0_15]', 'other[link_210_0_0_1]', 'cpu', 'gpu[0]', 'other[desk_top_4]') { [Wtf.DiagCsv]::Sanitize($same, $re) | Should -Be $same }
        [Wtf.DiagCsv]::Sanitize('a_b c', [Wtf.DiagCsv]::KnownRegex(@('-a-', 'x--'))) | Should -Be 'a_b c' -Because 'a form too short to mean anything is not looked for'
    }
    It 'gives the incident report in a shareable export both forms' {
        Get-Content (Join-Path $PSScriptRoot '..\src\scripts\Export-Diagnostics.ps1') -Raw | Should -Match 'RedactWords = \[Wtf\.DiagCsv\]::WithNormalForms\(\$knownValues\)'
        [Wtf.DiagCsv]::WithNormalForms(@('DESK-TOP', 'Ann')) | Should -Be @('DESK-TOP', 'Ann', 'desk_top')
    }
    It 'takes a tag or field called "name" from its own column, not from InfluxDB''s measurement column' {
        $t = Invoke-Transform -Csv "name,tags,time,name,v`nnvidia_smi,,1,NVIDIA GeForce RTX 5090,3`n" -Columns time, name, v -Rules time, text, num
        $t.Text | Should -Match 'NVIDIA GeForce RTX 5090,3'
        $agg = Invoke-Transform -Csv "name,tags,time,mean_value`nwtf_sensor,name=fan_3,1,5`n" -Columns time, name, mean_value -Rules time, text, num -Tags name
        $agg.Text | Should -Match ',fan_3,5'
    }
    It 'says in the README what a shareable export keeps of 2.0 data' {
        $e = [DateTime]::UtcNow
        $t = New-DiagnosticsReadme -Plan (Get-DiagnosticsPlan -Start $e.AddMinutes(-60) -End $e) -Mode Shareable -Version '2.0.0'
        $t | Should -Match '2\.0 network adapter names \(the adapters are numbered\)'
        $t | Should -Match 'wtf_sensor: one row per sensor reading'
    }
}

Describe 'The protected store (needs admin)' {
    BeforeAll {
        if (Test-WtfElevated) {
            $script:root = Join-Path $env:ProgramData ('wtf-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $script:store = Initialize-DiagnosticsStore -DataRoot $root
        }
    }
    AfterAll { if ($script:root -and (Test-Path -LiteralPath $script:root)) { Remove-SafePath -Path $script:root } }
    It 'is admin-only, with work, exports and tray folders' -Skip:(-not $isAdminD) {
        foreach ($d in $store.Root, $store.Work, $store.Exports, $store.Tray) { Test-AdminOnlyAcl -Path $d -Explain | Should -BeNullOrEmpty -Because $d }
        Get-ProtectedFolderProblem -Path $store.Root | Should -BeNullOrEmpty
    }
    It 'removes what an interrupted export left, next time, without following links in it' -Skip:(-not $isAdminD) {
        $w = New-DiagnosticsWorkFolder -Store $store
        [IO.File]::WriteAllText((Join-Path $w 'raw\hwinfo.csv'), 'raw data')
        $target = Join-Path $TestDrive 'kept'; [void][IO.Directory]::CreateDirectory($target); [IO.File]::WriteAllText((Join-Path $target 'f.txt'), 'x')
        cmd /c mklink /J (Join-Path $w 'link') $target | Out-Null
        $null = Initialize-DiagnosticsStore -DataRoot $root
        @(Get-ChildItem -LiteralPath $store.Work -Force).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $target 'f.txt') | Should -BeTrue
    }
    It 'refuses a store reached through a junction, and one others can change' -Skip:(-not $isAdminD) {
        $r2 = Join-Path $env:ProgramData ('wtf-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            [void][IO.Directory]::CreateDirectory($r2)
            $elsewhere = Join-Path $TestDrive 'elsewhere'; [void][IO.Directory]::CreateDirectory($elsewhere)
            cmd /c mklink /J (Join-Path $r2 'diagnostics') $elsewhere | Out-Null
            { Initialize-DiagnosticsStore -DataRoot $r2 } | Should -Throw '*not protected*'
            [IO.Directory]::Delete((Join-Path $r2 'diagnostics'))
            $d = Join-Path $r2 'diagnostics'; [void][IO.Directory]::CreateDirectory($d)
            $acl = Get-Acl $d; $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule('Users', 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))); Set-Acl $d $acl
            { Initialize-DiagnosticsStore -DataRoot $r2 } | Should -Throw '*not protected*'
        } finally { Remove-SafePath -Path $r2 }
    }
    It 'runs one export at a time' -Skip:(-not $isAdminD) {
        $m = Enter-DiagnosticsLock
        try {
            $other = Start-Job { Import-Module $using:PSScriptRoot\..\src\scripts\Diagnostics.psm1; try { $x = Enter-DiagnosticsLock; $x.ReleaseMutex(); 'got it' } catch { $_.Exception.Message } }
            Receive-Job $other -Wait -AutoRemoveJob | Should -BeLike 'Another diagnostics export is running*'
        } finally { $m.ReleaseMutex(); $m.Dispose() }
        $m = Enter-DiagnosticsLock; $m.ReleaseMutex(); $m.Dispose()
    }
    It 'publishes under a name not taken yet and keeps the newest ten' -Skip:(-not $isAdminD) {
        $names = foreach ($i in 1..12) {
            $w = New-DiagnosticsWorkFolder -Store $store; $z = Join-Path $w 'export.zip'; [IO.File]::WriteAllText($z, "$i")
            Split-Path -Leaf (Publish-DiagnosticsZip -Path $z -Store $store -BaseName 'wintelefluxana-diagnostics-shareable-20261210-1000-custom')
        }
        $names[0] | Should -BeExactly 'wintelefluxana-diagnostics-shareable-20261210-1000-custom.zip'
        $names[1] | Should -BeExactly 'wintelefluxana-diagnostics-shareable-20261210-1000-custom-2.zip'
        @(Get-ChildItem -LiteralPath $store.Exports -Filter *.zip).Count | Should -Be 10
    }
}

Describe 'The tray''s copy of a finished export' {
    It 'copies to a new name and checks the SHA-256' {
        $src = Join-Path $TestDrive 'data\diagnostics\exports'; [void][IO.Directory]::CreateDirectory($src)
        $zip = Join-Path $src 'wintelefluxana-diagnostics-shareable-x.zip'; [IO.File]::WriteAllText($zip, 'zip bytes')
        $sha = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        $dest = Join-Path $TestDrive 'mine'
        $a = Copy-TrayExport -Source $zip -Destination $dest -Sha256 $sha -DataRoot (Join-Path $TestDrive 'data')
        $b = Copy-TrayExport -Source $zip -Destination $dest -Sha256 $sha -DataRoot (Join-Path $TestDrive 'data')
        Split-Path -Leaf $a | Should -BeExactly 'wintelefluxana-diagnostics-shareable-x.zip'
        Split-Path -Leaf $b | Should -BeExactly 'wintelefluxana-diagnostics-shareable-x-2.zip'
        { Copy-TrayExport -Source $zip -Destination $dest -Sha256 ('0' * 64) } | Should -Throw '*does not match*'
        @(Get-ChildItem -LiteralPath $dest -Force).Count | Should -Be 2          # nothing left from the failed copy
        { Copy-TrayExport -Source (Join-Path $TestDrive 'other.zip') -Destination $dest -Sha256 $sha -DataRoot (Join-Path $TestDrive 'data') } | Should -Throw '*not in the diagnostics folder*'
    }
    It 'reads an outcome only by a valid request id' {
        $d = Join-Path $TestDrive 'o\diagnostics\tray'; [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText((Join-Path $d '0123456789abcdef0123456789abcdef.json'), '{"ok":true,"path":"x"}')
        (Read-TrayExportOutcome -DataRoot (Join-Path $TestDrive 'o') -Id '0123456789abcdef0123456789abcdef').ok | Should -BeTrue
        Read-TrayExportOutcome -DataRoot (Join-Path $TestDrive 'o') -Id '..\..\x' | Should -BeNullOrEmpty
        Read-TrayExportOutcome -DataRoot (Join-Path $TestDrive 'o') -Id 'ffffffffffffffffffffffffffffffff' | Should -BeNullOrEmpty
    }
}
