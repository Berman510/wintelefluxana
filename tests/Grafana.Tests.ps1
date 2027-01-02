BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Grafana.psm1') -Force

    # A fake Grafana: "METHOD path" -> @{ Status; Body }; every call is recorded in $script:Calls.
    function New-FakeGrafana([hashtable]$Routes) {
        $script:Routes = $Routes
        $script:Calls = New-Object System.Collections.Generic.List[object]
        Mock -ModuleName Grafana Invoke-GrafanaHttp {
            $path = ([uri]$Uri).PathAndQuery -replace '^/grafana', ''
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Path = $path; Body = $Body; Headers = $Headers })
            $key = "$Method $path"
            if ($script:Routes.ContainsKey($key)) {
                $r = $script:Routes[$key]
                if ($r -is [scriptblock]) { $r = & $r $Body }
                $b = if ($r.Body -is [string]) { $r.Body } else { $r.Body | ConvertTo-Json -Depth 20 -Compress }
                return @{ Status = $r.Status; Body = $b }
            }
            @{ Status = 404; Body = '{"message":"Not found"}' }
        }
    }
    function New-TestConnection([string]$Kind = 'token') {
        if ($Kind -eq 'token') { New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan/grafana' -Token (ConvertTo-SecureString 'tok' -AsPlainText -Force) }
        else { New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan/grafana' -Credential ([pscredential]::new('wtf', (ConvertTo-SecureString 'pw' -AsPlainText -Force))) }
    }
    $script:Healthy = @{
        'GET /api/health' = @{ Status = 200; Body = @{ version = '13.3.0'; database = 'ok' } }
        'GET /api/user' = @{ Status = 200; Body = @{ login = 'wintelefluxana' } }
        'GET /api/org' = @{ Status = 200; Body = @{ id = 2; name = 'wintelefluxana' } }
        'GET /api/access-control/user/permissions' = @{ Status = 200; Body = @{ 'dashboards:create' = @('folders:*'); 'dashboards:write' = @('dashboards:*'); 'dashboards.public:write' = @('dashboards:*') } }
        'GET /api/frontend/settings' = @{ Status = 200; Body = @{ datasources = @{ 'PC Metrics' = @{ type = 'influxdb'; uid = 'ds1' } } } }
    }
}

Describe 'New-GrafanaConnection' {
    It 'sends a token as Bearer and a password as Basic' {
        (New-TestConnection 'token').Headers.Authorization | Should -Be 'Bearer tok'
        $c = New-TestConnection 'password'
        $c.Headers.Authorization | Should -Be ('Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('wtf:pw')))
        $c.Kind | Should -Be 'password'
    }
    It 'refuses to send a password over http to another machine, but allows this PC' {
        $cred = [pscredential]::new('wtf', (ConvertTo-SecureString 'pw' -AsPlainText -Force))
        { New-GrafanaConnection -Url 'http://graf.lan:3000' -Root 'http://graf.lan:3000' -Credential $cred } | Should -Throw '*only over https*'
        (New-GrafanaConnection -Url 'http://localhost:3000' -Root 'http://localhost:3000' -Credential $cred).Kind | Should -Be 'password'
        (New-GrafanaConnection -Url 'http://graf.lan:3000' -Root 'http://graf.lan:3000' -Token (ConvertTo-SecureString 't' -AsPlainText -Force)).Kind | Should -Be 'token'
    }
    It 'needs a credential' {
        { New-GrafanaConnection -Url 'https://graf.lan' -Root 'https://graf.lan' } | Should -Throw '*token or a user name*'
    }
}

Describe 'A Grafana whose certificate this PC refuses' {
    BeforeAll {
        # A real TLS server on this PC with a throwaway certificate (never put in a certificate store).
        function New-TestCertificate([string]$Name, [int]$FromDays, [int]$ToDays) {
            $rsa = [Security.Cryptography.RSA]::Create(2048)
            $req = New-Object Security.Cryptography.X509Certificates.CertificateRequest("CN=$Name", $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $san = New-Object Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder; $san.AddDnsName($Name); $req.CertificateExtensions.Add($san.Build())
            $now = [DateTimeOffset]::Now
            $cert = $req.CreateSelfSigned($now.AddDays($FromDays), $now.AddDays($ToDays))
            New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, $cert.Export('Pfx'))
        }
        function Invoke-WithTlsServer($Certificate, [scriptblock]$Test) {
            # On both addresses "localhost" has: Windows tries ::1 first, and takes two seconds to find that nothing listens there.
            $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $listener.Start()
            $listeners = @($listener)
            try { $six = New-Object Net.Sockets.TcpListener([Net.IPAddress]::IPv6Loopback, $listener.LocalEndpoint.Port); $six.Start(); $listeners += $six } catch { Write-Verbose "Without IPv6: $($_.Exception.Message)" }
            $received = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
            $servers = @(foreach ($one in $listeners) {
                $ps = [powershell]::Create().AddScript({
                        param($listener, $certificate, $received)
                        while ($true) {
                            try { $c = $listener.AcceptTcpClient() } catch { return }
                            try {
                                $s = New-Object Net.Security.SslStream($c.GetStream(), $false); $s.AuthenticateAsServer($certificate)
                                $null = $received.Add($s.Read((New-Object byte[] 4096), 0, 4096))
                            } catch { $null = $_ } finally { $c.Close() }
                        }
                    }).AddArgument($one).AddArgument($Certificate).AddArgument($received)
                @{ Shell = $ps; Run = $ps.BeginInvoke() }
            })
            try { & $Test "https://localhost:$($listener.LocalEndpoint.Port)" }
            finally { foreach ($one in $listeners) { $one.Stop() }; foreach ($s in $servers) { $null = $s.Run.AsyncWaitHandle.WaitOne(5000); $s.Shell.Dispose() } }
            @($received | Where-Object { $_ -gt 0 }) | Should -HaveCount 0 -Because 'nothing may be sent over a connection that is not trusted'
        }
        $script:Secret = ConvertTo-SecureString 'tok' -AsPlainText -Force
    }
    It 'says <Expected> (<Case>)' -ForEach @(
        @{ Case = 'expired'; Name = 'localhost'; From = -90; To = -2; Expected = 'its certificate expired on' }
        @{ Case = 'not valid yet'; Name = 'localhost'; From = 2; To = 90; Expected = 'its certificate is only valid from' }
        @{ Case = 'another name'; Name = 'graf.lan'; From = -1; To = 90; Expected = 'its certificate is for another name than localhost' }
        @{ Case = 'self-signed'; Name = 'localhost'; From = -1; To = 90; Expected = 'does not trust its certificate' }
    ) {
        Invoke-WithTlsServer (New-TestCertificate $Name $From $To) { $script:At = $args[0]; { New-GrafanaConnection -Url $script:At -Token $script:Secret } | Should -Throw "*$Expected*" }
    }
    It 'names the day it expired' {
        $day = (Get-Date).AddDays(-2).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        Invoke-WithTlsServer (New-TestCertificate 'localhost' -90 -2) { $script:At = $args[0]; { New-GrafanaConnection -Url $script:At -Token $script:Secret } | Should -Throw "*expired on $day*restart what serves it*" }
    }
    It 'still says that no Grafana answered when nothing listens there, for https and http' {
        $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
        foreach ($scheme in 'https', 'http') { { New-GrafanaConnection -Url "${scheme}://localhost:$port" -Token $script:Secret } | Should -Throw '*No Grafana answered*' }
    }
    It 'the installer blames the saved token only when Grafana saw it' {
        $t = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\install.ps1'))
        $t | Should -Match 'if \(\$savedGrafanaToken -and \$gCheck\) \{ Info "That was the Grafana token saved'
        $t | Should -Match '\$problems = @\(\); \$gCheck = \$null'
    }
}

Describe 'Test-GrafanaConnection' {
    It 'passes with an account that may write dashboards and use the datasource' {
        New-FakeGrafana $script:Healthy
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Ok | Should -BeTrue
        $t.Version | Should -Be '13.3.0'
        $t.Identity | Should -Be 'wintelefluxana'
        $t.DatasourceUid | Should -Be 'ds1'
        $t.CanShare | Should -BeTrue
        @($script:Calls | Where-Object Method -ne 'GET').Count | Should -Be 0 -Because 'the check changes nothing'
    }
    It 'works with a health reply without a version (hide_version), under strict mode' {
        # A local install with anonymous viewing hides the version; the check threw there under Set-StrictMode (CI, 1.8.0 work).
        $r = $script:Healthy.Clone(); $r['GET /api/health'] = @{ Status = 200; Body = @{ database = 'ok' } }
        New-FakeGrafana $r
        $t = & { Set-StrictMode -Version Latest; Test-GrafanaConnection (New-TestConnection) }
        $t.Ok | Should -BeTrue
        $t.Version | Should -BeNullOrEmpty
        $t.Identity | Should -Be 'wintelefluxana'
    }
    It 'says which organization the dashboards go to, and advises one of its own instead of the first' {
        New-FakeGrafana $script:Healthy
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Org | Should -Be 'wintelefluxana'; $t.OrgId | Should -Be 2
        Get-GrafanaOrgAdvice $t | Should -Be "Dashboards go to the organization 'wintelefluxana'."
        $r = $script:Healthy.Clone(); $r['GET /api/org'] = @{ Status = 200; Body = @{ id = 1; name = 'Main Org.' } }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        Get-GrafanaOrgAdvice $t | Should -BeLike "*'Main Org.', Grafana's first*Recommended: an organization just for wintelefluxana*"
        $r.Remove('GET /api/org'); New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Ok | Should -BeTrue -Because 'an org that cannot be read is not a problem'
        Get-GrafanaOrgAdvice $t | Should -BeNullOrEmpty
    }
    It 'an Editor may write dashboards but not share them as public links (Grafana 13.3)' {
        $r = $script:Healthy.Clone(); $r['GET /api/access-control/user/permissions'] = @{ Status = 200; Body = @{ 'dashboards:create' = @('folders:*'); 'dashboards:write' = @('dashboards:*') } }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Ok | Should -BeTrue
        $t.CanShare | Should -BeFalse
    }
    It 'names a rejected credential and stops there' {
        $r = $script:Healthy.Clone(); $r['GET /api/user'] = @{ Status = 401; Body = @{ message = 'invalid API key' } }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Ok | Should -BeFalse
        $t.Problems[0] | Should -BeLike '*did not accept the token (invalid API key)*'
    }
    It 'accepts an Editor of a Grafana without folders, who gets dashboards:write with the folder it makes' {
        # What Grafana 13.4.1 lists for one.
        $r = $script:Healthy.Clone(); $r['GET /api/access-control/user/permissions'] = @{ Status = 200; Body = @{ 'dashboards:create' = @('folders:uid:general'); 'folders:create' = @('folders:uid:general'); 'folders:read' = @('folders:uid:general') } }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.CanWrite | Should -BeTrue
        $t.Ok | Should -BeTrue
        $t.CanShare | Should -BeFalse
    }
    It 'refuses an account that has only <Has>' -ForEach @(
        @{ Has = 'dashboards:create' }, @{ Has = 'dashboards:write' }, @{ Has = 'folders:create' }, @{ Has = 'dashboards:write and folders:create' }
    ) {
        $body = @{}; foreach ($name in $Has -split ' and ') { $body[$name] = @('folders:*') }
        $r = $script:Healthy.Clone(); $r['GET /api/access-control/user/permissions'] = @{ Status = 200; Body = $body }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.CanWrite | Should -BeFalse
        $t.Ok | Should -BeFalse
    }
    It 'names a missing dashboard permission (Viewer)' {
        $r = $script:Healthy.Clone(); $r['GET /api/access-control/user/permissions'] = @{ Status = 200; Body = @{ 'dashboards:read' = @('dashboards:*') } }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Ok | Should -BeFalse
        ($t.Problems -join ' ') | Should -BeLike '*may not create and change dashboards*Editor*'
    }
    It 'falls back to the org role where the permission list is missing' {
        $r = $script:Healthy.Clone(); $r.Remove('GET /api/access-control/user/permissions')
        $r['GET /api/user/orgs'] = @{ Status = 200; Body = @(@{ orgId = 1; role = 'Viewer' }) }
        New-FakeGrafana $r
        $t = Test-GrafanaConnection (New-TestConnection)
        $t.Role | Should -Be 'Viewer'
        ($t.Problems -join ' ') | Should -BeLike "*role 'Viewer'*Editor or Admin*"
    }
    It 'names a missing or wrong-type datasource' {
        $r = $script:Healthy.Clone(); $r['GET /api/frontend/settings'] = @{ Status = 200; Body = @{ datasources = @{ 'Other' = @{ type = 'influxdb'; uid = 'x' } } } }
        New-FakeGrafana $r
        ((Test-GrafanaConnection (New-TestConnection)).Problems -join ' ') | Should -BeLike "*No InfluxDB datasource named 'PC Metrics'*"
        $r['GET /api/frontend/settings'] = @{ Status = 200; Body = @{ datasources = @{ 'PC Metrics' = @{ type = 'prometheus'; uid = 'x' } } } }
        New-FakeGrafana $r
        ((Test-GrafanaConnection (New-TestConnection)).Problems -join ' ') | Should -BeLike '*is prometheus, not InfluxDB*'
    }
}

Describe 'Test-CanvasGrafana' {
    It 'says <Expected> for "<Version>"' -ForEach @(
        @{ Version = '10.4.19'; Expected = $false }, @{ Version = '11.0.0'; Expected = $false }, @{ Version = '11.5.2+security-01'; Expected = $false }
        @{ Version = '11.6.0'; Expected = $true }, @{ Version = '11.10.1'; Expected = $true }, @{ Version = '13.4.1'; Expected = $true }, @{ Version = ''; Expected = $true }
    ) { Test-CanvasGrafana $Version | Should -Be $Expected }
}

Describe 'Get-GrafanaDashboardState' {
    BeforeAll {
        $script:Shipped = @{ uid = 'u1'; title = 'T'; version = 3; time = @{ from = 'now-6h'; to = 'now' }; panels = @(@{ id = 1; title = 'CPU' })
            templating = @{ list = @(@{ name = 'host'; current = @{ value = 'PC-1' } }) } }
        function Set-Live($Live, [object[]]$Versions) {
            New-FakeGrafana @{
                'GET /api/dashboards/uid/u1' = @{ Status = 200; Body = @{ dashboard = $Live; meta = @{ folderUid = 'f' } } }
                'GET /api/dashboards/uid/u1/versions?limit=100' = @{ Status = 200; Body = @{ versions = $Versions } }
            }
        }
    }
    It 'reports a missing dashboard' {
        New-FakeGrafana @{}
        $s = Get-GrafanaDashboardState (New-TestConnection) -Uid 'wintelefluxana-gaming'
        $s.Exists | Should -BeFalse
        $s.Edited | Should -BeFalse
    }
    It 'is not edited when the newest version is a wintelefluxana save (old and new message)' {
        foreach ($m in 'wintelefluxana 1.7.2', 'Imported by wintelefluxana') {
            Set-Live $script:Shipped @(@{ version = 3; message = $m; createdBy = 'wintelefluxana' }, @{ version = 2; message = 'mine'; createdBy = 'alice' })
            (Get-GrafanaDashboardState (New-TestConnection) -Uid 'u1').Edited | Should -BeFalse -Because $m
        }
    }
    It 'is not edited at version 1, which Grafana records as "Initial save" whatever the message' {
        Set-Live $script:Shipped @(@{ version = 1; message = 'Initial save'; createdBy = 'wintelefluxana' })
        (Get-GrafanaDashboardState (New-TestConnection) -Uid 'u1').Edited | Should -BeFalse
    }
    It 'is not edited when a later save changed only the time range and variable selections' {
        $live = @{ uid = 'u1'; title = 'T'; version = 4; time = @{ from = 'now-24h'; to = 'now' }; panels = @(@{ id = 1; title = 'CPU' })
            templating = @{ list = @(@{ name = 'host'; current = @{ value = 'PC-2' } }) } }
        Set-Live $live @(@{ version = 4; message = ''; createdBy = 'alice' }, @{ version = 3; message = 'wintelefluxana 1.7.2'; createdBy = 'wintelefluxana'; data = $script:Shipped })
        (Get-GrafanaDashboardState (New-TestConnection) -Uid 'u1').Edited | Should -BeFalse
    }
    It 'is edited when a later save changed a panel (the saved version fetched when the list omits it)' {
        $live = @{ uid = 'u1'; title = 'T'; version = 4; time = $script:Shipped.time; panels = @(@{ id = 1; title = 'CPU (mine)' }); templating = $script:Shipped.templating }
        Set-Live $live @(@{ version = 4; message = ''; createdBy = 'alice' }, @{ version = 3; message = 'wintelefluxana 1.7.2'; createdBy = 'wintelefluxana' })
        $script:Routes['GET /api/dashboards/uid/u1/versions/3'] = @{ Status = 200; Body = @{ version = 3; data = $script:Shipped } }
        $s = Get-GrafanaDashboardState (New-TestConnection) -Uid 'u1'
        $s.Edited | Should -BeTrue
        $s.LastBy | Should -Be 'alice'
        $s.OursVersion | Should -Be 3
        $s.FolderUid | Should -Be 'f'
    }
    It 'falls back to the newest save''s message without a version history (older Grafana list shape)' {
        New-FakeGrafana @{
            'GET /api/dashboards/uid/u1' = @{ Status = 200; Body = @{ dashboard = @{ version = 4; title = 'T' }; meta = @{} } }
            'GET /api/dashboards/uid/u1/versions?limit=100' = @{ Status = 200; Body = @(@{ version = 4; message = 'tweak'; createdBy = 'alice' }) }
        }
        (Get-GrafanaDashboardState (New-TestConnection) -Uid 'u1').Edited | Should -BeTrue
    }
}

Describe 'Publish-GrafanaDashboard' {
    It 'saves with the version message, without id or version, and leaves the caller''s object alone' {
        New-FakeGrafana @{ 'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'u1'; url = '/grafana/d/u1/t'; version = 5 } } }
        $d = [pscustomobject]@{ id = 7; uid = 'u1'; title = 'T'; version = 2 }
        $r = Publish-GrafanaDashboard (New-TestConnection) -Dashboard $d -Version '1.8.0' -Overwrite -FolderUid 'f'
        $r.version | Should -Be 5
        $sent = $script:Calls[-1].Body | ConvertFrom-Json
        $sent.message | Should -Be 'wintelefluxana 1.8.0'
        $sent.overwrite | Should -BeTrue
        $sent.folderUid | Should -Be 'f'
        $sent.dashboard.PSObject.Properties.Name | Should -Not -Contain 'id'
        $sent.dashboard.PSObject.Properties.Name | Should -Not -Contain 'version'
        $d.id | Should -Be 7
    }
    It 'says why Grafana refused' {
        New-FakeGrafana @{ 'POST /api/dashboards/db' = @{ Status = 412; Body = @{ message = 'A dashboard with the same uid already exists'; status = 'name-exists' } } }
        { Publish-GrafanaDashboard (New-TestConnection) -Dashboard ([pscustomobject]@{ uid = 'u1'; title = 'T' }) } | Should -Throw '*refused*same uid already exists*'
    }
}

Describe 'ConvertTo-FixedDashboard' {
    It 'writes the values in, escapes regex values, and removes the variables' {
        $d = [pscustomobject]@{ uid = 'case'; title = 'Case'; id = 3
            templating = [pscustomobject]@{ list = @([pscustomobject]@{ name = 'host' }, [pscustomobject]@{ name = 'gpu' }) }
            panels = @([pscustomobject]@{ datasource = [pscustomobject]@{ uid = '${ds}' }; targets = @([pscustomobject]@{ query = 'SELECT 1 FROM "hwinfo" WHERE $timeFilter AND "host" =~ /^$host$/ AND "sensorName" =~ /^${gpu:regex}: / GROUP BY time($__interval)' }) }) }
        $f = ConvertTo-FixedDashboard $d -Values @{ host = 'PC-1'; gpu = 'dGPU [#0]'; ds = 'ds1' } -Uid 'case-pc-1' -Title 'Case (PC-1)'
        $q = $f.panels[0].targets[0].query
        $q | Should -BeLike '*"host" =~ /^PC-1$/*'
        $q.Contains('/^dGPU \[#0\]: /') | Should -BeTrue -Because $q
        $q | Should -BeLike '*$timeFilter*$__interval*'
        $f.panels[0].datasource.uid | Should -Be 'ds1'
        @($f.templating.list).Count | Should -Be 0
        $f.uid | Should -Be 'case-pc-1'
        $f.PSObject.Properties.Name | Should -Not -Contain 'id'
        [regex]::IsMatch('dGPU [#0]: NVIDIA', ($q -replace '.*"sensorName" =~ /(.*?)/.*', '$1')) | Should -BeTrue
    }
    It 'refuses when a variable has no value' {
        $d = [pscustomobject]@{ panels = @([pscustomobject]@{ targets = @([pscustomobject]@{ query = 'WHERE "host" =~ /^$host$/ AND x = ''${gpu}''' }) }) }
        { ConvertTo-FixedDashboard $d -Values @{ host = 'PC-1' } } | Should -Throw '*gpu*'
    }
}

Describe 'Set-GrafanaPublicDashboard' {
    It 'creates a public link when there is none' {
        New-FakeGrafana @{ 'POST /api/dashboards/uid/u1/public-dashboards' = @{ Status = 200; Body = @{ uid = 'p1'; accessToken = 'abc'; isEnabled = $true } } }
        $p = Set-GrafanaPublicDashboard (New-TestConnection) -Uid 'u1'
        $p.Url | Should -Be 'https://graf.lan/grafana/public-dashboards/abc'
        ($script:Calls[-1].Body | ConvertFrom-Json).share | Should -Be 'public'
    }
    It 'reuses an existing link, turning it back on' {
        New-FakeGrafana @{
            'GET /api/dashboards/uid/u1/public-dashboards' = @{ Status = 200; Body = @{ uid = 'p1'; accessToken = 'abc'; isEnabled = $false } }
            'PATCH /api/dashboards/uid/u1/public-dashboards/p1' = @{ Status = 200; Body = @{ uid = 'p1' } }
        }
        (Set-GrafanaPublicDashboard (New-TestConnection) -Uid 'u1').AccessToken | Should -Be 'abc'
        @($script:Calls | Where-Object Method -eq 'POST').Count | Should -Be 0
        @($script:Calls | Where-Object Method -eq 'PATCH').Count | Should -Be 1
    }
    It 'explains a refusal' {
        New-FakeGrafana @{ 'POST /api/dashboards/uid/u1/public-dashboards' = @{ Status = 403; Body = @{ message = 'Forbidden' } } }
        { Set-GrafanaPublicDashboard (New-TestConnection) -Uid 'u1' } | Should -Throw '*public dashboards may be turned off*'
    }
}

Describe 'ConvertTo-ComparableDashboard' {
    It 'ignores key order (the generator''s order against Grafana''s sorted keys), id, version, time and selections' {
        $file = '{"uid":"u","title":"T","panels":[{"type":"stat","id":1,"gridPos":{"x":0,"y":0}}],"time":{"from":"now-6h"},"templating":{"list":[{"name":"host","current":{"value":"A"}}]}}' | ConvertFrom-Json
        $live = '{"id":9,"panels":[{"gridPos":{"y":0,"x":0},"id":1,"type":"stat"}],"templating":{"list":[{"current":{"value":"B"},"name":"host"}]},"time":{"from":"now-24h"},"title":"T","uid":"u","version":4}' | ConvertFrom-Json
        (ConvertTo-ComparableDashboard $file) | Should -Be (ConvertTo-ComparableDashboard $live)
        $live.panels[0].type = 'timeseries'
        (ConvertTo-ComparableDashboard $file) | Should -Not -Be (ConvertTo-ComparableDashboard $live)
    }
}

Describe 'Select-DashboardUpdate' {
    It 'returns a given choice, and Copy for Ask without a console' {
        foreach ($c in 'Keep', 'Copy', 'Replace') { Select-DashboardUpdate -Title 'T' -Choice $c | Should -Be $c }
        Mock -ModuleName Grafana Test-TuiAvailable { $false }
        Select-DashboardUpdate -Title 'T' -Choice 'Ask' | Should -Be 'Copy'
    }
    It 'asks at a console, and Esc keeps the edited one' {
        Mock -ModuleName Grafana Test-TuiAvailable { $true }
        Mock -ModuleName Grafana Read-TuiMenu { 2 }
        Select-DashboardUpdate -Title 'T' -Choice 'Ask' | Should -Be 'Replace'
        Mock -ModuleName Grafana Read-TuiMenu { $null }
        Select-DashboardUpdate -Title 'T' -Choice 'Ask' | Should -Be 'Keep'
    }
}

Describe 'Publish-DashboardCopy' {
    It 'sends the new dashboard as <uid>-new with the version in its title' {
        New-FakeGrafana @{ 'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'u1-new'; version = 1 } } }
        $c = Publish-DashboardCopy (New-TestConnection) -Dashboard ([pscustomobject]@{ uid = 'u1'; title = 'T' }) -Version '1.8.0' -FolderUid 'f'
        $c.uid | Should -Be 'u1-new'
        $sent = $script:Calls[-1].Body | ConvertFrom-Json
        $sent.dashboard.title | Should -Be 'T (wintelefluxana 1.8.0)'
        $sent.folderUid | Should -Be 'f'
    }
}

Describe 'New-GrafanaServiceAccountToken' {
    It 'creates the service account once, then only tokens' {
        $script:SaExists = $false
        New-FakeGrafana @{
            'GET /api/serviceaccounts/search?query=wintelefluxana' = { if ($script:SaExists) { @{ Status = 200; Body = @{ serviceAccounts = @(@{ id = 7; name = 'wintelefluxana' }) } } } else { @{ Status = 200; Body = @{ serviceAccounts = @() } } } }
            'POST /api/serviceaccounts' = { $script:SaExists = $true; @{ Status = 201; Body = @{ id = 7; name = 'wintelefluxana' } } }
            'POST /api/serviceaccounts/7/tokens' = @{ Status = 200; Body = @{ key = 'glsa_abc' } }
        }
        $t = New-GrafanaServiceAccountToken (New-TestConnection 'password')
        (ConvertFrom-SecureStringPlain $t) | Should -Be 'glsa_abc'
        ($script:Calls | Where-Object { $_.Method -eq 'POST' -and $_.Path -eq '/api/serviceaccounts' }).Body | ConvertFrom-Json | ForEach-Object { $_.role } | Should -Be 'Admin'
        $null = New-GrafanaServiceAccountToken (New-TestConnection 'password')
        @($script:Calls | Where-Object { $_.Method -eq 'POST' -and $_.Path -eq '/api/serviceaccounts' }).Count | Should -Be 1
        $names = @($script:Calls | Where-Object { $_.Path -eq '/api/serviceaccounts/7/tokens' } | ForEach-Object { ($_.Body | ConvertFrom-Json).name })
        $names.Count | Should -Be 2
        $names[0] | Should -Not -Be $names[1] -Because 'two tokens in one second need different names'
    }
}

Describe 'Kiosk dashboard' {
    It 'has one uid per PC, at most 40 characters' {
        Get-KioskDashboardUid 'MY-GAMING-PC' | Should -Be 'wintelefluxana-kiosk-my-gaming-pc'
        (Get-KioskDashboardUid 'a-very-long-dns-host-name-for-this-pc').Length | Should -BeLessOrEqual 40
        Get-KioskDashboardUid 'PC_1.lan' | Should -Be 'wintelefluxana-kiosk-pc-1-lan'
    }
    It 'saves the case display fixed to the PC and shares it' {
        New-FakeGrafana @{
            'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'x'; version = 1 } }
            'POST /api/dashboards/uid/wintelefluxana-kiosk-pc-1/public-dashboards' = @{ Status = 200; Body = @{ uid = 'p'; accessToken = 'tok123'; isEnabled = $true } }
        }
        $case = [pscustomobject]@{ uid = 'wintelefluxana-case'; title = 'Case'
            templating = [pscustomobject]@{ list = @([pscustomobject]@{ name = 'host' }) }
            panels = @([pscustomobject]@{ datasource = [pscustomobject]@{ uid = '${ds}' }; targets = @([pscustomobject]@{ query = 'WHERE "host" =~ /^$host$/ AND "sensorName" =~ /^${gpu:regex}: /' }) }) }
        $k = Publish-KioskDashboard (New-TestConnection) -CaseDisplay $case -HostName 'PC-1' -Gpu 'dGPU [#0]: NVIDIA GeForce RTX 5090' -DatasourceUid 'ds1' -Version '1.8.0'
        $k.Url | Should -Be 'https://graf.lan/grafana/public-dashboards/tok123'
        $sent = ($script:Calls | Where-Object Path -eq '/api/dashboards/db').Body | ConvertFrom-Json
        $sent.dashboard.uid | Should -Be 'wintelefluxana-kiosk-pc-1'
        $sent.dashboard.title | Should -Be 'Case (kiosk): PC-1'
        $sent.dashboard.panels[0].targets[0].query | Should -Be 'WHERE "host" =~ /^PC-1$/ AND "sensorName" =~ /^dGPU \[#0\]: /'
        $sent.dashboard.panels[0].datasource.uid | Should -Be 'ds1'
    }
    It 'fixes the GPU by its index for a 2.0 case display (Gpu.Sensor is gpu[0])' {
        New-FakeGrafana @{
            'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'x'; version = 1 } }
            'POST /api/dashboards/uid/wintelefluxana-kiosk-pc-1/public-dashboards' = @{ Status = 200; Body = @{ uid = 'p'; accessToken = 'tok123'; isEnabled = $true } }
        }
        $case = [pscustomobject]@{ uid = 'wintelefluxana-case2-pc-1'; title = 'Case: PC-1'
            templating = [pscustomobject]@{ list = @([pscustomobject]@{ name = 'host' }) }
            panels = @([pscustomobject]@{ datasource = [pscustomobject]@{ uid = '${ds}' }; targets = @([pscustomobject]@{ query = 'WHERE "host" =~ /^$host$/ AND "gpuIndex" = ''${gpu}''' }) }) }
        $null = Publish-KioskDashboard (New-TestConnection) -CaseDisplay $case -HostName 'PC-1' -Gpu 'gpu[1]' -DatasourceUid 'ds1' -Version '2.0.0'
        $sent = ($script:Calls | Where-Object Path -eq '/api/dashboards/db').Body | ConvertFrom-Json
        $sent.dashboard.panels[0].targets[0].query | Should -Be 'WHERE "host" =~ /^PC-1$/ AND "gpuIndex" = ''1'''
        $sent.dashboard.uid | Should -Be 'wintelefluxana-kiosk-pc-1' -Because 'the kiosk link stays the same after the upgrade'
        $sent.dashboard.title | Should -Be 'Case (kiosk): PC-1' -Because 'a 2.0 PC''s own case display already names the PC'
    }
    It 'refuses a GPU value that is not a sensor name (such as a whole profile object)' {
        New-FakeGrafana @{}
        $case = [pscustomobject]@{ uid = 'c'; title = 'C'; panels = @() }
        { Publish-KioskDashboard (New-TestConnection) -CaseDisplay $case -HostName 'PC-1' -Gpu '@{Sensor=dGPU [#0]: X}' -DatasourceUid 'ds1' } | Should -Throw '*Not a GPU sensor name*'
        $script:Calls.Count | Should -Be 0
    }
}

Describe 'Per-PC dashboards in a shared Grafana' {
    BeforeAll { Import-Module (Join-Path $script:Repo 'src\scripts\DashboardKit.psm1') -Force }
    It 'has one uid per PC, at most 40 characters' {
        Get-PcDashboardUid 'MY-GAMING-PC' | Should -Be 'wintelefluxana-pc-my-gaming-pc'
        (Get-PcDashboardUid 'a-very-long-dns-host-name-for-this-pc').Length | Should -BeLessOrEqual 40
        Get-PcDashboardUid 'PC_1.lan' | Should -Be 'wintelefluxana-pc-pc-1-lan'
    }
    It 'uses the wintelefluxana folder, and makes it only when missing' {
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 200; Body = @{ uid = 'wintelefluxana' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
        @($script:Calls | Where-Object Method -eq 'POST').Count | Should -Be 0
        New-FakeGrafana @{ 'POST /api/folders' = @{ Status = 200; Body = @{ uid = 'wintelefluxana' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
        ($script:Calls | Where-Object Method -eq 'POST').Body | ConvertFrom-Json | ForEach-Object { $_.uid + '/' + $_.title } | Should -Be 'wintelefluxana/WTFA'
    }
    It 'gives the folder its new name, but not one that the user named' {
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 200; Body = @{ uid = 'wintelefluxana'; title = 'wintelefluxana' } }; 'PUT /api/folders/wintelefluxana' = @{ Status = 200; Body = @{ uid = 'wintelefluxana' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
        (($script:Calls | Where-Object Method -eq 'PUT').Body | ConvertFrom-Json).title | Should -Be 'WTFA'
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 200; Body = @{ uid = 'wintelefluxana'; title = 'My PCs' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
        @($script:Calls | Where-Object Method -ne 'GET').Count | Should -Be 0
    }
    It 'goes on with the old name when it may not rename the folder' {
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 200; Body = @{ uid = 'wintelefluxana'; title = 'wintelefluxana' } }; 'PUT /api/folders/wintelefluxana' = @{ Status = 403; Body = @{ message = 'denied' } } }
        Initialize-GrafanaFolder (New-TestConnection) -WarningVariable w 3>$null | Should -Be 'wintelefluxana'
        "$w" | Should -BeLike '*keeps its name*'
    }
    It 'makes a folder for a PC in it, named after the PC' {
        New-FakeGrafana @{ 'POST /api/folders' = @{ Status = 200; Body = @{ uid = 'x' } }; 'GET /api/health' = @{ Status = 200; Body = @{ version = '13.3.0' } } }
        Initialize-GrafanaPcFolder (New-TestConnection) -HostName 'My-PC' -ParentUid 'wintelefluxana' | Should -Be 'wintelefluxana-folder-my-pc'
        ($script:Calls | Where-Object Method -eq 'POST').Body | ConvertFrom-Json | ForEach-Object { "$($_.uid) $($_.title) $($_.parentUid)" } | Should -Be 'wintelefluxana-folder-my-pc My-PC wintelefluxana'
        (Get-PcFolderUid 'a-very-long-dns-host-name-for-this-pc').Length | Should -BeLessOrEqual 40
    }
    It 'never gives two PCs one folder: <A>, <B>' -TestCases @(@{ A = 'workstation-office-a'; B = 'workstation-office-b' }, @{ A = 'PC_1'; B = 'PC-1' }) {
        Get-PcFolderUid $A | Should -Not -Be (Get-PcFolderUid $B); Get-PcFolderUid $A | Should -Be (Get-PcFolderUid $A.ToLowerInvariant())
    }
    It 'uses the WTFA folder when another folder has the PC''s name' {
        New-FakeGrafana @{ 'GET /api/health' = @{ Status = 200; Body = @{ version = '13.3.0' } }; 'POST /api/folders' = @{ Status = 409; Body = @{ message = 'a folder with the same name already exists' } } }
        Initialize-GrafanaPcFolder (New-TestConnection) -HostName 'My-PC' -ParentUid 'wintelefluxana' 3>$null | Should -Be 'wintelefluxana'
    }
    It 'leaves one that was moved back to the WTFA folder there: only what 2.0.1 or earlier saved there moves' {
        $pc = [pscustomobject]@{ tags = @('wintelefluxana') }; $to = Get-PcFolderUid 'A'
        foreach ($v in @('2.0.1', $to), @('2.1.0', 'wintelefluxana'), @('1.13.1', $to)) {
            Get-DashboardFolderTarget -State ([pscustomobject]@{ Exists = $true; FolderUid = 'wintelefluxana'; OursMessage = "wintelefluxana $($v[0])" }) -Dashboard $pc -FolderUid $to | Should -Be $v[1]
        }
    }
    It 'uses the one folder where Grafana has no folders in folders, or it cannot be made' {
        New-FakeGrafana @{ 'GET /api/health' = @{ Status = 200; Body = @{ version = '10.4.1' } } }
        Initialize-GrafanaPcFolder (New-TestConnection) -HostName 'My-PC' -ParentUid 'wintelefluxana' | Should -Be 'wintelefluxana'
        @($script:Calls | Where-Object Method -eq 'POST').Count | Should -Be 0
        New-FakeGrafana @{ 'GET /api/health' = @{ Status = 200; Body = @{ version = '13.3.0' } }; 'POST /api/folders' = @{ Status = 403; Body = @{ message = 'denied' } } }
        Initialize-GrafanaPcFolder (New-TestConnection) -HostName 'My-PC' -ParentUid 'wintelefluxana' 3>$null | Should -Be 'wintelefluxana'
    }
    It 'moves a PC''s dashboards from the one folder into the PC''s, and no others' {
        $pc = [pscustomobject]@{ tags = @('wintelefluxana') }; $other = [pscustomobject]@{ tags = @('mine') }; $to = Get-PcFolderUid 'A'
        $main = [pscustomobject]@{ Exists = $true; FolderUid = 'wintelefluxana' }; $mine = [pscustomobject]@{ Exists = $true; FolderUid = 'my-folder' }
        Get-DashboardFolderTarget -State $main -Dashboard $pc -FolderUid $to | Should -Be $to
        Get-DashboardFolderTarget -State $main -Dashboard $other -FolderUid $to | Should -Be 'wintelefluxana'
        Get-DashboardFolderTarget -State $mine -Dashboard $pc -FolderUid $to | Should -Be 'my-folder'
        Get-DashboardFolderTarget -State $main -Dashboard $pc -FolderUid 'elsewhere' | Should -Be 'wintelefluxana'
    }
    It 'knows whose dashboard it is by its fixed host, and that All PCs is nobody''s' {
        Get-DashboardHost ('{"templating":{"list":[{"name":"ds","type":"datasource"},{"name":"host","type":"constant","query":"PC-1"}]}}' | ConvertFrom-Json) | Should -Be 'PC-1'
        Get-DashboardHost ('{"templating":{"list":[{"name":"host","type":"query","query":"SHOW TAG VALUES"}]}}' | ConvertFrom-Json) | Should -BeNullOrEmpty
        Get-DashboardHost ('{"title":"x"}' | ConvertFrom-Json) | Should -BeNullOrEmpty
    }
    It 'moves the kept 1.x dashboard to its PC''s folder; one that was edited still counts as edited (<Edited>)' -TestCases @(@{ Edited = $true }, @{ Edited = $false }) {
        $live = @{ uid = 'old'; title = 'Gaming PC Health & Performance: PC-1'; version = 2; tags = @('wintelefluxana', 'hwinfo'); panels = @(@{ id = 1; title = 'Mine' }) }
        $last = if ($Edited) { 'my change' } else { 'wintelefluxana 1.13.1' }
        New-FakeGrafana @{ 'GET /api/dashboards/uid/old' = @{ Status = 200; Body = @{ dashboard = $live; meta = @{ folderUid = 'wintelefluxana' } } }
            'GET /api/dashboards/uid/old/versions?limit=100' = @{ Status = 200; Body = @{ versions = @(@{ version = 2; message = $last; createdBy = 'me' }) } }
            'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'old' } } }
        Move-GrafanaHistoryDashboard (New-TestConnection) -Uid 'old' -FolderUid (Get-PcFolderUid 'PC-1') -Version '2.1.0' | Should -BeTrue
        $sent = ($script:Calls | Where-Object Method -eq 'POST').Body | ConvertFrom-Json
        $sent.folderUid | Should -Be 'wintelefluxana-folder-pc-1'; $sent.dashboard.title | Should -Be 'PC Health & Performance 1.x: PC-1'; $sent.dashboard.panels[0].title | Should -Be 'Mine'
        $sent.message -match '^wintelefluxana \d' | Should -Be (-not $Edited)
    }
    It 'makes the folder when Grafana will not say it is missing (403 for an Editor), and takes "already exists" as there' {
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 403; Body = @{ message = 'Permissions needed: folders:read' } }
            'POST /api/folders' = @{ Status = 200; Body = @{ uid = 'wintelefluxana' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
        New-FakeGrafana @{ 'GET /api/folders/wintelefluxana' = @{ Status = 403; Body = @{ message = 'denied' } }
            'POST /api/folders' = @{ Status = 409; Body = @{ message = 'a folder with the same uid already exists' } } }
        Initialize-GrafanaFolder (New-TestConnection) | Should -Be 'wintelefluxana'
    }
    It 'moves wintelefluxana''s dashboards left at the top level into the folder, and leaves others where they are' {
        $pc = [pscustomobject]@{ uid = 'wintelefluxana-pc-a'; tags = @('wintelefluxana', 'wintelefluxana-pcs') }
        $case = [pscustomobject]@{ uid = 'my-own'; tags = @('mine') }
        $top = [pscustomobject]@{ Exists = $true; FolderUid = $null }; $mine = [pscustomobject]@{ Exists = $true; FolderUid = 'my-folder' }
        Get-DashboardFolderTarget -State $top -Dashboard $pc -FolderUid 'wintelefluxana' | Should -Be 'wintelefluxana'
        Get-DashboardFolderTarget -State $top -Dashboard $case -FolderUid 'wintelefluxana' | Should -BeNullOrEmpty -Because 'not one of wintelefluxana''s'
        Get-DashboardFolderTarget -State $top -Dashboard ([pscustomobject]@{ tags = @('wintelefluxana', 'kiosk') }) -FolderUid 'wintelefluxana' | Should -Be 'wintelefluxana' -Because 'the case display and its kiosk copy too'
        Get-DashboardFolderTarget -State $mine -Dashboard $pc -FolderUid 'wintelefluxana' | Should -Be 'my-folder' -Because 'moved there by someone'
        Get-DashboardFolderTarget -State ([pscustomobject]@{ Exists = $false }) -Dashboard $case -FolderUid 'wintelefluxana' | Should -Be 'wintelefluxana'
        Get-DashboardFolderTarget -State $top -Dashboard $pc -FolderUid $null | Should -BeNullOrEmpty -Because 'no folder could be made'
    }
    It 'sends to the top level, with a warning, when the folder cannot be made' {
        New-FakeGrafana @{ 'POST /api/folders' = @{ Status = 403; Body = @{ message = 'Permission denied' } } }
        Initialize-GrafanaFolder (New-TestConnection) -WarningVariable w 3>$null | Should -BeNullOrEmpty
        "$w" | Should -Match 'Permission denied'
    }
    It 'marks the shared dashboard of earlier versions as replaced, once, keeping its panels and folder' {
        $live = @{ uid = 'wintelefluxana-gaming'; title = 'Gaming PC Health & Performance'; panels = @(@{ id = 1; title = 'Mine' }) }
        New-FakeGrafana @{
            'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = $live; meta = @{ folderUid = 'f1' } } }
            'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'wintelefluxana-gaming'; version = 4 } }
        }
        Set-GrafanaDashboardReplaced (New-TestConnection) -Version '1.9.0' | Should -BeTrue
        $sent = ($script:Calls | Where-Object Method -eq 'POST').Body | ConvertFrom-Json
        $sent.dashboard.title | Should -Be 'Gaming PC Health & Performance (replaced by one dashboard per PC: see All PCs)'
        $sent.dashboard.panels[0].title | Should -Be 'Mine'
        $sent.folderUid | Should -Be 'f1'
        $live.title = $sent.dashboard.title
        New-FakeGrafana @{ 'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = $live; meta = @{} } } }
        Set-GrafanaDashboardReplaced (New-TestConnection) | Should -BeFalse
        @($script:Calls | Where-Object Method -eq 'POST').Count | Should -Be 0
        # Marked, but at the top level: moved into the folder, the title left as it is.
        New-FakeGrafana @{ 'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = $live; meta = @{} } }
            'POST /api/dashboards/db' = @{ Status = 200; Body = @{ uid = 'wintelefluxana-gaming'; version = 5 } } }
        Set-GrafanaDashboardReplaced (New-TestConnection) -FolderUid 'wintelefluxana' | Should -BeFalse -Because 'it was marked before'
        $moved = ($script:Calls | Where-Object Method -eq 'POST').Body | ConvertFrom-Json
        "$($moved.folderUid)|$($moved.dashboard.title)" | Should -Be "wintelefluxana|$($live.title)"
        New-FakeGrafana @{}
        Set-GrafanaDashboardReplaced (New-TestConnection) | Should -BeFalse -Because 'there is none'
    }
    It 'builds a PC''s own dashboard with the host fixed, and the overview from no profile' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-pc-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        try {
            $prof = Join-Path $script:Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $prof -OutFile "$dir\pc.json" -HostName 'GAMING-PC' 6>$null | Out-Null
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $prof -OutFile "$dir\shared.json" 6>$null | Out-Null
            & (Join-Path $script:Repo 'src\scripts\New-OverviewDashboard.ps1') -OutFile "$dir\ov.json" 6>$null | Out-Null
            $pc = Get-Content "$dir\pc.json" -Raw | ConvertFrom-Json; $sh = Get-Content "$dir\shared.json" -Raw | ConvertFrom-Json; $ov = Get-Content "$dir\ov.json" -Raw | ConvertFrom-Json
            $pc.uid | Should -Be 'wintelefluxana-pc-gaming-pc'
            $pc.title | Should -Be 'Gaming PC Health & Performance: GAMING-PC'
            $h = $pc.templating.list | Where-Object name -eq 'host'
            "$($h.type)/$($h.query)/$($h.hide)" | Should -Be 'constant/GAMING-PC/2'
            $pc.tags | Should -Contain 'wintelefluxana-pcs'
            $pc.links[0].type | Should -Be 'dashboards'; $pc.links[0].tags | Should -Be @('wintelefluxana-pcs')
            @($pc.panels).Count | Should -Be @($sh.panels).Count -Because 'the same panels as the shared dashboard from the same profile'
            $sh.uid | Should -Be 'wintelefluxana-gaming'; ($sh.templating.list | Where-Object name -eq 'host').type | Should -Be 'query'; $sh.tags | Should -Not -Contain 'wintelefluxana-pcs'
            $ov.uid | Should -Be 'wintelefluxana-overview2'; $ov.tags | Should -Contain 'wintelefluxana-pcs'
            ($ov.panels | Where-Object type -eq 'dashlist').options.tags | Should -Be @('wintelefluxana-pcs')
            $q = @($ov.panels | Where-Object { $_.PSObject.Properties['targets'] } | ForEach-Object { $_.targets.query })
            $q.Count | Should -BeGreaterThan 8
            @($q | Where-Object { $_ -notmatch '"host" =~ /\^\$host\$/' -or $_ -notmatch 'GROUP BY.*"host"' }) | Should -BeNullOrEmpty -Because 'one line per selected PC'
        } finally { Remove-Item $dir -Recurse -Force }
    }
}

Describe 'Rescanning hardware' {
    BeforeAll { Import-Module (Join-Path $script:Repo 'src\scripts\Dashboards.psm1') -Force }
    It 'lists the devices that came and went, not the games PresentMon saw' {
        $r = { param($s) [pscustomobject]@{ Sensor = $s; Reading = 'x'; Field = 'temp' } }
        $old = [pscustomobject]@{ Readings = @((& $r 'CPU [#0]: X'), (& $r 'Old Fan Hub'), (& $r 'PresentMon [game.exe]')) }
        $new = [pscustomobject]@{ Readings = @((& $r 'CPU [#0]: X'), (& $r 'Thermal Grizzly WireView Pro II'), (& $r 'PresentMon [other.exe]')) }
        $d = Compare-HardwareProfileDevice -Old $old -New $new
        $d.Added | Should -Be @('Thermal Grizzly WireView Pro II')
        $d.Removed | Should -Be @('Old Fan Hub')
        (Compare-HardwareProfileDevice -Old $null -New $new).Added.Count | Should -Be 2 -Because 'a first scan finds everything'
    }
    It 'leaves the caller''s modules usable after building the dashboards (the 1.10.0 kiosk step lost Read-HardwareProfile)' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-set-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        try {
            $s = Join-Path $script:Repo 'src\scripts'
            $fixture = Join-Path $script:Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
            # A new process, as install.ps1 and rescan-hardware.ps1 run: import, build every file, then use the modules.
            $cmd = "`$ErrorActionPreference = 'Stop'; Import-Module '$s\HardwareProfile.psm1' -Force; Import-Module '$s\DashboardKit.psm1' -Force; Import-Module '$s\Dashboards.psm1' -Force; " +
                "`$null = New-WtfDashboardSet -ProfilePath '$fixture' -OutputDir '$dir' -HostName 'TEST-PC' -CaseDisplay Wide 6>`$null; " +
                "(Read-HardwareProfile -Path '$fixture').Gpu.Vendor; Get-PcDashboardUid -HostName 'TEST-PC'"
            $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($out | Out-String)
            "$($out[-1])" | Should -Be 'wintelefluxana-pc-test-pc'
            Test-Path "$dir\case-display.json" | Should -BeTrue
        } finally { Remove-Item $dir -Recurse -Force }
    }
    It 'fills every WireView panel from a real WireView Pro II''s readings, with no flag' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-wv-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        try {
            # The reading names HWiNFO 8.61 gives a real WireView Pro II (tests\fixtures\wireview-pro-ii-readings.json).
            $wv = Get-Content (Join-Path $script:Repo 'tests\fixtures\wireview-pro-ii-readings.json') -Raw | ConvertFrom-Json
            $p = Get-Content (Join-Path $script:Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json') -Raw | ConvertFrom-Json
            $p.Readings = @($p.Readings) + @($wv)
            [IO.File]::WriteAllText("$dir\p.json", ($p | ConvertTo-Json -Depth 20))
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath "$dir\p.json" -OutFile "$dir\d.json" 6>$null | Out-Null
            $all = @((Get-Content "$dir\d.json" -Raw | ConvertFrom-Json).panels | ForEach-Object { $_; if ($_.PSObject.Properties['panels']) { $_.panels } })
            @($all | Where-Object { $_.id -ge 361 -and $_.id -le 368 }).Count | Should -Be 8
            @($all | Where-Object { $_.id -ge 2001 -and $_.id -lt 3000 -and $_.title -like '*WireView*' }) | Should -BeNullOrEmpty -Because 'the WireView has its own row'
            # Every reading is drawn by a panel of the row: each WireView query's reading pattern, by field.
            $pats = @($all | Where-Object { $_.id -ge 361 -and $_.id -le 368 } | ForEach-Object { $_.targets } | ForEach-Object {
                    if ($_.query -match 'SELECT \w+\("(\w+)"\).*"readingName" =~ /(.+?)/ GROUP') { [pscustomobject]@{ Field = $Matches[1]; Rx = $Matches[2] } } })
            $missed = @($wv | Where-Object { $r = $_; -not @($pats | Where-Object { $_.Field -eq $r.Field -and $r.Reading -match $_.Rx }).Count } | ForEach-Object Reading | Select-Object -Unique)
            $missed | Should -BeNullOrEmpty
        } finally { Remove-Item $dir -Recurse -Force }
    }
    It 'gives a device no panel is made for panels of its own, by kind of reading, and leaves known ones to their rows' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-other-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        try {
            # A real profile with Aqua Computer devices, motherboard VRM sensors and network adapters.
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath (Join-Path $script:Repo 'tests\fixtures\profiles\v0-rtx3080-amd.json') -OutFile "$dir\d.json" 6>$null | Out-Null
            $d = Get-Content "$dir\d.json" -Raw | ConvertFrom-Json
            $all = @($d.panels | ForEach-Object { $_; if ($_.PSObject.Properties['panels']) { $_.panels } })
            $row = $all | Where-Object { $_.type -eq 'row' -and $_.title -eq 'Other devices (found by HWiNFO)' }
            $row | Should -Not -BeNullOrEmpty
            $other = @($all | Where-Object { $_.id -ge 2001 -and $_.id -lt 3000 })
            $other.title | Should -Contain 'Aqua Computer D5 Next: temperatures'
            $other.title | Should -Contain 'MSI MPG X570S CARBON MAX WIFI (MS-7D52) (Intersil ISL69269): currents'
            @($other | Where-Object { $_.title -match '^(Network|Windows Hardware Errors|dGPU|CPU \[)' }) | Should -BeNullOrEmpty -Because 'those have rows of their own'
            ($other | Where-Object title -eq 'Aqua Computer D5 Next: temperatures').targets[0].query | Should -BeLike '*"sensorName" = ''Aqua Computer D5 Next''*'
            ($other | Where-Object title -eq 'Aqua Computer D5 Next: power').fieldConfig.defaults.unit | Should -Be 'watt'
            $other.Count | Should -BeLessOrEqual 40
        } finally { Remove-Item $dir -Recurse -Force }
    }
}

Describe 'The organization''s home dashboard after the shared one is replaced' {
    It 'moves the home from the replaced shared dashboard to All PCs, changing only the home' {
        New-FakeGrafana @{
            'GET /api/org/preferences' = @{ Status = 200; Body = @{ theme = 'dark'; homeDashboardId = 0; homeDashboardUID = 'wintelefluxana-gaming'; timezone = 'browser' } }
            'PATCH /api/org/preferences' = @{ Status = 200; Body = @{ message = 'Preferences updated' } }
        }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -Be 'Moved'
        $w = @($script:Calls | Where-Object Method -eq 'PATCH')
        $w.Count | Should -Be 1
        ($w[0].Body | ConvertFrom-Json).homeDashboardUID | Should -Be 'wintelefluxana-overview2'
        @(($w[0].Body | ConvertFrom-Json).PSObject.Properties.Name) | Should -Be @('homeDashboardUID') -Because 'theme and time zone stay as they are'
    }
    It 'recognizes the old dashboard by its numeric id (older Grafana), and uses PUT where there is no PATCH' {
        New-FakeGrafana @{
            'GET /api/org/preferences' = @{ Status = 200; Body = @{ theme = 'light'; homeDashboardId = 42; timezone = 'utc' } }
            'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = @{ id = 42; uid = 'wintelefluxana-gaming' }; meta = @{} } }
            'PATCH /api/org/preferences' = @{ Status = 405; Body = @{ message = 'Method not allowed' } }
            'PUT /api/org/preferences' = @{ Status = 200; Body = @{ message = 'Preferences updated' } }
        }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -Be 'Moved'
        $put = ($script:Calls | Where-Object Method -eq 'PUT' | Select-Object -First 1).Body | ConvertFrom-Json
        $put.homeDashboardUID | Should -Be 'wintelefluxana-overview2'
        $put.theme | Should -Be 'light'
        $put.timezone | Should -Be 'utc'
        $put.PSObject.Properties['homeDashboardId'] | Should -BeNullOrEmpty
    }
    It 'moves the home from the 1.x overview, by uid and by numeric id, and leaves this version''s own' {
        New-FakeGrafana @{
            'GET /api/org/preferences' = @{ Status = 200; Body = @{ homeDashboardUID = 'wintelefluxana-overview' } }
            'PATCH /api/org/preferences' = @{ Status = 200; Body = @{ message = 'Preferences updated' } }
        }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -Be 'Moved'
        (@($script:Calls | Where-Object Method -eq 'PATCH')[0].Body | ConvertFrom-Json).homeDashboardUID | Should -Be 'wintelefluxana-overview2'
        New-FakeGrafana @{
            'GET /api/org/preferences' = @{ Status = 200; Body = @{ homeDashboardId = 43 } }
            'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = @{ id = 42 }; meta = @{} } }
            'GET /api/dashboards/uid/wintelefluxana-overview' = @{ Status = 200; Body = @{ dashboard = @{ id = 43 }; meta = @{} } }
            'PATCH /api/org/preferences' = @{ Status = 200; Body = @{ message = 'Preferences updated' } }
        }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -Be 'Moved'
        New-FakeGrafana @{ 'GET /api/org/preferences' = @{ Status = 200; Body = @{ homeDashboardUID = 'wintelefluxana-overview2' } } }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -BeNullOrEmpty
    }
    It 'moves only from the dashboards named: a 2.0 upgrade keeps a home on the shared 1.x dashboard' {
        New-FakeGrafana @{ 'GET /api/org/preferences' = @{ Status = 200; Body = @{ homeDashboardUID = 'wintelefluxana-gaming' } } }
        Move-GrafanaHomeDashboard (New-TestConnection) -From 'wintelefluxana-overview' | Should -BeNullOrEmpty
        @($script:Calls | Where-Object Method -ne 'GET').Count | Should -Be 0
    }
    It 'leaves another home dashboard alone, and an unset one' {
        foreach ($prefs in @(@{ homeDashboardUID = 'my-own'; homeDashboardId = 0 }, @{ homeDashboardUID = ''; homeDashboardId = 0 }, @{ homeDashboardId = 7 })) {
            New-FakeGrafana @{
                'GET /api/org/preferences' = @{ Status = 200; Body = $prefs }
                'GET /api/dashboards/uid/wintelefluxana-gaming' = @{ Status = 200; Body = @{ dashboard = @{ id = 42 }; meta = @{} } }
            }
            Move-GrafanaHomeDashboard (New-TestConnection) | Should -BeNullOrEmpty
            @($script:Calls | Where-Object Method -ne 'GET').Count | Should -Be 0 -Because ($prefs | ConvertTo-Json -Compress)
        }
    }
    It 'says when the account may not change it (an Editor), and when the preferences cannot be read' {
        New-FakeGrafana @{
            'GET /api/org/preferences' = @{ Status = 200; Body = @{ homeDashboardUID = 'wintelefluxana-gaming' } }
            'PATCH /api/org/preferences' = @{ Status = 403; Body = @{ message = 'Permissions needed: org.preferences:write' } }
        }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -Be 'NotAllowed'
        New-FakeGrafana @{ 'GET /api/org/preferences' = @{ Status = 403; Body = @{ message = 'denied' } } }
        Move-GrafanaHomeDashboard (New-TestConnection) | Should -BeNullOrEmpty
    }
}

Describe 'Gaps in the history: graph lines break where nothing was measured' {
    BeforeAll {
        Import-Module (Join-Path $script:Repo 'src\scripts\DashboardKit.psm1') -Force
        $script:Fixture = Join-Path $script:Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
        function Get-AllPanel([string]$Path) {
            @((Get-Content $Path -Raw | ConvertFrom-Json).panels | ForEach-Object { $_; if ($_.PSObject.Properties['panels']) { $_.panels } })
        }
        function New-TestDashboard([hashtable]$Arguments = @{}) {
            $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-gap-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
            try {
                & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:Fixture -OutFile "$dir\d.json" -PresentMon @Arguments 6>$null | Out-Null
                Get-AllPanel "$dir\d.json"
            } finally { Remove-Item $dir -Recurse -Force }
        }
        # Grafana's rule for spanNulls as a number (nullToUndefThreshold in @grafana/ui, the same in 10 to 13): a run of
        # nulls is bridged only when the points on either side are less than the threshold apart. Ported here to show
        # what the threshold does to the series InfluxDB returns for GROUP BY time(...) fill(null).
        function Get-DrawnSegment([double[]]$Time, [object[]]$Value, [long]$ThresholdMs) {
            $v = [object[]]$Value.Clone(); $prev = $null; $nullAt = $null
            for ($i = 0; $i -lt $v.Count; $i++) {
                if ($null -eq $v[$i]) { if ($null -eq $nullAt) { $nullAt = $i } }
                else {
                    if ($null -ne $nullAt -and $null -ne $prev -and ($Time[$i] - $prev) -lt $ThresholdMs) { for ($j = $nullAt; $j -lt $i; $j++) { $v[$j] = 'bridged' } }
                    $nullAt = $null; $prev = $Time[$i]
                }
            }
            # Segments: runs of points the line joins (a value, or a bridged null).
            $segments = New-Object System.Collections.Generic.List[object]; $cur = $null
            for ($i = 0; $i -lt $v.Count; $i++) {
                if ($null -eq $v[$i]) { if ($cur) { $segments.Add($cur); $cur = $null } }
                elseif ($v[$i] -ne 'bridged') { if (-not $cur) { $cur = [pscustomobject]@{ From = $Time[$i]; To = $Time[$i] } } else { $cur.To = $Time[$i] } }
            }
            if ($cur) { $segments.Add($cur) }
            , $segments.ToArray()
        }
        # One hour of 10-second buckets (fill(null)), values 50, with the given stretches (seconds from the start) empty.
        function New-Bucket([object[]]$Empty = @(), [int[]]$ZeroAt = @(), [int]$Step = 10, [int]$Length = 3600) {
            $t = @(); $v = @()
            for ($s = 0; $s -lt $Length; $s += $Step) {
                $t += [double]($s * 1000)
                $missing = @($Empty | Where-Object { $s -ge $_[0] -and $s -lt $_[1] }).Count
                $v += $(if ($missing) { $null } elseif ($s -in $ZeroAt) { 0.0 } else { 50.0 })
            }
            [pscustomobject]@{ Time = [double[]]$t; Value = [object[]]$v }
        }
    }
    It 'bridges up to three collection intervals, at least 2 minutes' {
        Get-GraphGapMs | Should -Be 120000
        Get-GraphGapMs -IntervalSeconds 10, 1 | Should -Be 120000
        Get-GraphGapMs -IntervalSeconds 0.5 | Should -Be 120000
        Get-GraphGapMs -IntervalSeconds 60, 1 | Should -Be 180000
        Get-GraphGapMs -IntervalSeconds 10, 120 | Should -Be 360000 -Because 'the slowest interval decides'
    }
    It 'reads collection intervals as install.ps1 accepts them' {
        ConvertTo-IntervalSecond '500ms' | Should -Be 0.5
        ConvertTo-IntervalSecond '10s' | Should -Be 10
        ConvertTo-IntervalSecond '2m' | Should -Be 120
        { ConvertTo-IntervalSecond '1h' } | Should -Throw '*Not an interval*'
    }
    It 'gives every graph a gap threshold instead of joining across any gap (the default before 1.12.3)' {
        $ts = @(New-TestDashboard | Where-Object type -eq 'timeseries')
        $ts.Count | Should -BeGreaterThan 20
        foreach ($p in $ts) {
            $span = $p.fieldConfig.defaults.custom.spanNulls
            $span -is [bool] | Should -BeFalse -Because "$($p.title) must not join across every gap"
            [long]$span | Should -BeIn @(120000, 15000) -Because $p.title     # [int] in Windows PowerShell's JSON, [long] in 7
            $p.fieldConfig.defaults.custom.insertNulls | Should -BeFalse -Because "$($p.title): only intervals with no sample break the line"
        }
        @($ts | Where-Object { $_.fieldConfig.defaults.custom.spanNulls -eq 15000 }).title | Should -Be @('FPS (per game, sampled)', 'Frame time & pacing (per game, worst per interval)', 'CPU-bound vs GPU-bound (per game)')
    }
    It 'follows the install''s collection intervals' {
        $ts = @(New-TestDashboard @{ CollectionIntervalSeconds = 60; HwinfoInterval = '10s' } | Where-Object type -eq 'timeseries')
        @($ts.fieldConfig.defaults.custom.spanNulls | Select-Object -Unique | Sort-Object) | Should -Be @(30000, 180000)
    }
    It 'never fills an interval with no sample with a value nobody measured' {
        $q = @(New-TestDashboard | Where-Object type -eq 'timeseries' | ForEach-Object { $_.targets.query })
        $q.Count | Should -BeGreaterThan 20
        @($q | Where-Object { $_ -match 'fill\((none|previous|linear)\)' }) | Should -BeNullOrEmpty -Because 'fill(none) gives Grafana no null to break at, previous and linear invent values'
        @($q | Where-Object { $_ -match 'fill\(\d' -and $_ -notmatch '^SELECT (count|sum)\(' }) | Should -BeNullOrEmpty -Because 'a 0 is only right for a count of what arrived'
        @($q | Where-Object { $_ -match 'GROUP BY time\(' -and $_ -notmatch 'fill\(' }) | Should -BeNullOrEmpty -Because 'InfluxQL fills with null by default, but say so'
    }
    It 'passes the install''s interval to the dashboards, the overview and the coverage stat' {
        Import-Module (Join-Path $script:Repo 'src\scripts\Dashboards.psm1') -Force
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-gapset-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        try {
            $null = New-WtfDashboardSet -ProfilePath $script:Fixture -OutputDir $dir -HostName 'TEST-PC' -Interval '1m' -CaseDisplay None 6>$null
            $main = Get-AllPanel "$dir\dashboard.json"
            @($main | Where-Object type -eq 'timeseries' | ForEach-Object { $_.fieldConfig.defaults.custom.spanNulls } | Select-Object -Unique) | Should -Contain 180000
            ($main | Where-Object id -eq 1003).targets[0].query | Should -Match 'count\("System_Up_Time"\) \* 60 \* 100000'
            @(Get-AllPanel "$dir\overview.json" | Where-Object type -eq 'timeseries' | ForEach-Object { $_.fieldConfig.defaults.custom.spanNulls } | Select-Object -Unique) | Should -Be @(180000)
        } finally { Remove-Item $dir -Recurse -Force }
    }
    It 'draws <Case> as the data says' -TestCases @(
        @{ Case = 'a steady series as one line'; Empty = @(); Segments = 1 }
        @{ Case = 'a zero reading as a measured value, not a gap'; Empty = @(); Zero = @(600, 610); Segments = 1 }
        @{ Case = 'one or two missed samples bridged'; Empty = @(, @(600, 620)); Segments = 1 }
        @{ Case = 'a sampling hiccup of 90 s bridged'; Empty = @(, @(600, 690)); Segments = 1 }
        @{ Case = 'paused collection (5 min) as a gap'; Empty = @(, @(600, 900)); Segments = 2 }
        @{ Case = 'the PC asleep (20 min) as a gap'; Empty = @(, @(1200, 2400)); Segments = 2 }
        @{ Case = 'a restart (3 min without data) as a gap'; Empty = @(, @(1800, 1980)); Segments = 2 }
        @{ Case = 'an InfluxDB outage beyond the buffer, then a pause'; Empty = @(@(600, 1500), @(2400, 2700)); Segments = 3 }
    ) {
        param($Case, $Empty, $Zero, $Segments)
        $b = New-Bucket -Empty $Empty -ZeroAt $(if ($Zero) { $Zero } else { @() })
        $drawn = Get-DrawnSegment $b.Time $b.Value (Get-GraphGapMs -IntervalSeconds 10, 1)
        $drawn.Count | Should -Be $Segments
        foreach ($e in $Empty) {
            if (($e[1] - $e[0]) * 1000 + 10000 -ge 120000) {
                @($drawn | Where-Object { $_.From -lt $e[0] * 1000 -and $_.To -ge $e[1] * 1000 }) | Should -BeNullOrEmpty -Because "nothing was measured from $($e[0]) s to $($e[1]) s"
            }
        }
        if ($Zero) { $b.Value[60] | Should -Be 0 -Because 'a zero is a value' }
    }
    It 'joins every point when zoomed out, where an interval is longer than the threshold' {
        # 30 days at 30-minute intervals (what Grafana asks for when zoomed out): every interval had samples.
        $b = New-Bucket -Step 1800 -Length (30 * 86400)
        (Get-DrawnSegment $b.Time $b.Value (Get-GraphGapMs -IntervalSeconds 10, 1)).Count | Should -Be 1
        # A night off breaks it even at that zoom: whole intervals without a sample.
        $b = New-Bucket -Step 1800 -Length (30 * 86400) -Empty @(, @(86400, 115200))
        (Get-DrawnSegment $b.Time $b.Value (Get-GraphGapMs -IntervalSeconds 10, 1)).Count | Should -Be 2
    }
    It 'labels a benchmark start that was never recorded instead of leaving it empty' {
        $t = New-TestDashboard | Where-Object id -eq 803
        $start = $t.fieldConfig.overrides | Where-Object { $_.matcher.options -eq 'Start' }
        ($start.properties | Where-Object id -eq 'noValue').value | Should -Be 'not recorded'
        $t.description | Should -Match 'before 1\.7\.2'
    }
}

Describe 'Transition dashboard (1.x history and 2.0 data together)' {
    BeforeAll {
        $script:TDir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-tr-" + [guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $script:TDir
        $script:RefProfile = Join-Path $script:Repo 'examples\hardware-profile.json'
        $script:RefMap = Join-Path $script:Repo 'examples\transition-map.json'
        function Get-TestPanel([string]$Path) {
            $d = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            @($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } })
        }
        & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\t.json" -HostName 'PC' -TransitionMapPath $script:RefMap 6>$null | Out-Null
        & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\o.json" -HostName 'PC' 6>$null | Out-Null
        $script:TPanels = Get-TestPanel "$script:TDir\t.json"
        $script:OPanels = Get-TestPanel "$script:TDir\o.json"
    }
    AfterAll { Remove-Item -LiteralPath $script:TDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reads both measurements in every sensor query, each joined into one line named as in 1.x' {
        $tq = @($script:TPanels | ForEach-Object { $p = $_; @($p.targets) | Where-Object { $_.query -match '"wtf_sensor"' } | ForEach-Object { [pscustomobject]@{ P = $p; T = $_ } } })
        $tq.Count | Should -BeGreaterThan 80
        # PresentMon is selected by process, not by sensor, so its two generations are two queries of one panel (below).
        foreach ($x in $tq | Where-Object { $_.T.query -notmatch '"process"' }) {
            $q = $x.T.query
            ([regex]::Matches($q, 'FROM "wtf_sensor"')).Count | Should -Be ([regex]::Matches($q, 'FROM "hwinfo"')).Count -Because $q
            $q | Should -Match ([regex]::Escape('("hwinfoReading" = '''' OR "source" = ''lhm'')'))
            $join = @($x.P.transformations | Where-Object { $_.id -eq 'joinByField' -and $_.filter.options -eq $x.T.refId })
            $calc = @($x.P.transformations | Where-Object { $_.id -eq 'calculateField' -and $_.filter.options -eq "/^joinByField-$($x.T.refId)-/" })
            $join.Count | Should -Be 1 -Because "panel $($x.P.id) $($x.T.refId)"
            $calc.Count | Should -Be 1 -Because "panel $($x.P.id) $($x.T.refId)"
            $calc[0].options.alias | Should -BeExactly $x.T.alias
            $calc[0].options.reduce.reducer | Should -Be 'firstNotNull'
        }
        # One line per 1.x reading, with its 1.x name: the panel 1.x drew as "12V" lines draws the same names.
        $old = @($script:OPanels | Where-Object id -eq 601)[0]; $new = @($script:TPanels | Where-Object id -eq 601)[0]
        @($new.targets.alias) | Should -Contain 'Board +12V'
        @($old.targets | Where-Object query -match '"wtf_sensor"').Count | Should -Be 0
    }
    It 'leaves the dashboard as it was without a map' {
        @($script:OPanels | ForEach-Object { $_.targets } | Where-Object { $_ -and $_.query -match 'wtf_sensor' }).Count | Should -Be 0
        @($script:OPanels | Where-Object { $_.PSObject.Properties['transformations'] -and @($_.transformations | Where-Object id -eq 'joinByField').Count }).Count | Should -Be 0
    }
    It 'converts 2.0 values back into the 1.x unit, follows the GPU dropdown, and reads a peak as the higher of both' {
        $map = [ordered]@{ schemaVersion = 1; generatedFrom = 'test'; entries = @(
                [ordered]@{ sensorName = 'dGPU [#1]: Test GPU'; readingName = 'GPU D3D Memory Dedicated'; field = 'other'; factor = 1048576; offset = 0; component = 'gpu'; sensor = 'gpu[1]'
                    reading = 'gpu_d3d_dedicated_memory_used'; unit = 'bytes'; tags = [ordered]@{ gpuIndex = '1'; gpuKind = 'discrete' }; metricKey = 'x' }
                [ordered]@{ sensorName = 'CPU [#0]: Test CPU: Enhanced'; readingName = 'CPU (Tctl/Tdie)'; field = 'temp'; factor = 5 / 9; offset = -160 / 9; component = 'cpu'; sensor = 'cpu'
                    reading = 'cpu_package_temperature'; unit = 'celsius'; tags = [ordered]@{ cpuIndex = '0' }; metricKey = 'y' }) }
        [IO.File]::WriteAllText("$script:TDir\m.json", ($map | ConvertTo-Json -Depth 6))
        & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\c.json" -HostName 'PC' -TransitionMapPath "$script:TDir\m.json" 6>$null | Out-Null
        $qs = @(Get-TestPanel "$script:TDir\c.json" | ForEach-Object { $_.targets } | Where-Object { $_ -and $_.query -match '"wtf_sensor"' } | ForEach-Object query)
        ($qs -join "`n") | Should -Match ([regex]::Escape('SELECT "value" / 1048576 AS "v" FROM "wtf_sensor"'))
        ($qs -join "`n") | Should -Match ([regex]::Escape('SELECT ("value" - -17.777777777777779) / 0.55555555555555558 AS "v"'))
        ($qs -join "`n") | Should -Match ([regex]::Escape('"gpuIndex" = ''1'' AND "gpuKind" = ''discrete'' AND "gpuIndex" = ''${gpu}'''))
        ($qs -join "`n") | Should -Match ([regex]::Escape('"sensorName" =~ /^d?GPU \[#${gpu}\]: / AND "sensorName" = ''dGPU [#1]: Test GPU'''))
        # The dropdown lists the map's GPUs by index, whatever data the database still holds.
        $d = Get-Content "$script:TDir\c.json" -Raw | ConvertFrom-Json
        $g = @($d.templating.list | Where-Object name -eq 'gpu')[0]
        $g.type | Should -Be 'custom'
        $g.query | Should -BeExactly 'GPU 1 - Test GPU : 1'
        $g.current.value | Should -Be '1'
        @($d.templating.list | Where-Object name -eq 'gpuIndex').Count | Should -Be 0
        # Peak temperatures: the two series' peaks are at different times, so the panel takes the max, not the last.
        (@(Get-TestPanel "$script:TDir\c.json" | Where-Object id -eq 109)[0]).options.reduceOptions.calcs | Should -Be @('max')
    }
    It 'needs the PC''s own dashboard, and a map it knows' {
        { & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\x.json" -TransitionMapPath $script:RefMap 6>$null } | Should -Throw '*needs -HostName*'
        [IO.File]::WriteAllText("$script:TDir\v2.json", '{"schemaVersion":2,"entries":[]}')
        { & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\x.json" -HostName 'PC' -TransitionMapPath "$script:TDir\v2.json" 6>$null } | Should -Throw '*schema version*'
    }
    It 'refuses a map whose values would change the queries, or that lists a 1.x reading twice' {
        Import-Module (Join-Path $script:Repo 'src\scripts\DashboardKit.psm1') -Force
        function New-Row([hashtable]$Change) {
            $r = [ordered]@{ sensorName = 'CPU [#0]: Test CPU: Enhanced'; readingName = 'CPU (Tctl/Tdie)'; field = 'temp'; factor = 1; offset = 0; component = 'cpu'; sensor = 'cpu'
                reading = 'cpu_package_temperature'; unit = 'celsius'; tags = [ordered]@{ cpuIndex = '0' }; metricKey = 'x' }
            foreach ($k in $Change.Keys) { $r[$k] = $Change[$k] }
            [pscustomobject]$r
        }
        function Test-Row([hashtable]$Change) { @(Test-TransitionMap ([pscustomobject]@{ schemaVersion = 1; entries = @(New-Row $Change) | ConvertTo-Json -Depth 5 | ConvertFrom-Json })) }
        @(Test-TransitionMap (Get-Content -LiteralPath $script:RefMap -Raw | ConvertFrom-Json)).Count | Should -Be 0
        Test-Row @{} | Should -BeNullOrEmpty
        Test-Row @{ tags = [ordered]@{ 'cpuIndex" = ''0'' OR "x' = '0' } } | Should -Match 'not a plain name'
        Test-Row @{ tags = [ordered]@{ host = 'other' } } | Should -Match 'reserved'
        Test-Row @{ tags = [ordered]@{ cpuIndex = '' } } | Should -Match 'no text value'
        Test-Row @{ field = 'temp" FROM x' } | Should -Match 'not a 1.x field'
        Test-Row @{ unit = 'kelvin' } | Should -Match 'unit'
        Test-Row @{ component = 'toaster' } | Should -Match 'component'
        Test-Row @{ factor = 'NaN' } | Should -Match 'factor is not a finite number'
        Test-Row @{ sensor = '' } | Should -Match 'sensor is missing'
        Test-Row @{ readingName = "a`nb" } | Should -Match 'control characters'
        Test-Row @{ tags = [ordered]@{ "cpuIndex`n" = '0' } } | Should -Match 'not a plain name'   # $ would match before a final line break
        # InfluxDB tags are case-sensitive: names that differ only by case are two readings, not one listed twice.
        $cased = [ordered]@{ schemaVersion = 1; entries = @((New-Row @{}), (New-Row @{ readingName = 'cpu (tctl/tdie)' })) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        @(Test-TransitionMap $cased) | Should -BeNullOrEmpty
        $twice = [ordered]@{ schemaVersion = 1; entries = @((New-Row @{}), (New-Row @{})) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        @(Test-TransitionMap $twice) | Should -Match 'listed twice'
        [IO.File]::WriteAllText("$script:TDir\bad.json", ([ordered]@{ schemaVersion = 1; entries = @(New-Row @{ unit = 'kelvin' }) } | ConvertTo-Json -Depth 6))
        { & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\x.json" -HostName 'PC' -TransitionMapPath "$script:TDir\bad.json" 6>$null } | Should -Throw '*cannot be used*unit*'
    }
    It 'constrains every 2.0 identity tag, and reads a 2.0 series two 1.x names map to once' {
        $qs = @($script:TPanels | ForEach-Object { $_.targets } | Where-Object { $_ -and $_.query -match '"wtf_sensor"' } | ForEach-Object query)
        $qs.Count | Should -BeGreaterThan 0
        foreach ($q in $qs) {
            $subs = @([regex]::Matches($q, 'FROM "wtf_sensor" WHERE [^)]*') | ForEach-Object Value)
            $subs.Count | Should -BeGreaterThan 0 -Because $q
            if ($q -match '"process"') {
                # PresentMon: a stored series' sensor carries the process name (docs/data-model.md).
                foreach ($sub in $subs) { $sub | Should -Match '"component" = ''other'' AND "reading" = ''[a-z0-9_]+'' AND "unit" = ''(fps|ms)'' AND \("hwinfoReading" = '''' OR "source" = ''lhm''' -Because $sub }
                $q | Should -Match ([regex]::Escape('"process" =~ /\.exe$/ AND "process" !~ /^(dwm|'))
                continue
            }
            foreach ($sub in $subs) {
                $sub | Should -Match '"component" = ''[a-z]+'' AND "sensor" = ' -Because $sub
                $sub | Should -Match ' AND "unit" = ''[a-z_]+''' -Because $sub
            }
        }
        # A renamed 1.x reading: two 1.x rows, one 2.0 series. Both 1.x names are read, the 2.0 series once.
        $a = [ordered]@{ sensorName = 'System: Test Board'; readingName = 'Vcore'; field = 'volt'; factor = 1; offset = 0; component = 'board'; sensor = 'board'
            reading = 'board_vcore_voltage'; unit = 'volt'; tags = [ordered]@{}; metricKey = 'x' }
        $b = [ordered]@{} + $a; $b.readingName = 'Vcore Voltage'
        $rows = @([pscustomobject]$a, [pscustomobject]$b) | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        $sel = [pscustomobject]@{ Rx = '^System: '; Influx = '"sensorName" =~ /^System: /' }
        $q = (New-TransitionQuery 'mean' 'volt' $sel $rows 'Vcore' -Series).Target.query
        ([regex]::Matches($q, 'FROM "wtf_sensor"')).Count | Should -Be 1
        ([regex]::Matches($q, 'FROM "hwinfo"')).Count | Should -Be 2
        # Two 2.0 series that differ only by case are two series: both are read.
        $c = [ordered]@{} + $a; $c.readingName = 'VCORE'; $c.tags = [ordered]@{ rail = 'Core' }
        $d = [ordered]@{} + $a; $d.readingName = 'vcore'; $d.tags = [ordered]@{ rail = 'core' }
        $rows = @([pscustomobject]$c, [pscustomobject]$d) | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        $q = (New-TransitionQuery 'mean' 'volt' $sel $rows 'Vcore' -Series).Target.query
        ([regex]::Matches($q, 'FROM "wtf_sensor"')).Count | Should -Be 2
    }
    Context 'the queries written by hand' {
        BeforeAll {
            # The reference map plus a WireView and a GPU fan, so every hand-written query has readings to read.
            $map = Get-Content -LiteralPath $script:RefMap -Raw | ConvertFrom-Json
            function New-MapRow([string]$Sensor, [string]$Reading, [string]$Field, [string]$Component, [string]$Id, [string]$Name, [string]$Unit, [hashtable]$Tags = @{}) {
                [pscustomobject][ordered]@{ sensorName = $Sensor; readingName = $Reading; field = $Field; factor = 1; offset = 0; component = $Component; sensor = $Id
                    reading = $Name; unit = $Unit; tags = [pscustomobject]$Tags; metricKey = "$Id|$Name" }
            }
            $map.entries = @($map.entries) + @(
                1..2 | ForEach-Object { New-MapRow 'Thermal Grizzly WireView Pro II' "Pin $_ Current" 'current' 'other' 'other[wireview]' "pin_${_}_current" 'ampere' }
                New-MapRow 'dGPU [#0]: Test GPU' 'GPU Fan1' 'fan' 'gpu' 'gpu[0]' 'gpu_fan1' 'rpm' @{ gpuIndex = '0' })
            [IO.File]::WriteAllText("$script:TDir\h.json", ($map | ConvertTo-Json -Depth 6))
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\h-out.json" -HostName 'PC' -TransitionMapPath "$script:TDir\h.json" -WireView -PresentMon 6>$null | Out-Null
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $script:RefProfile -OutFile "$script:TDir\n-out.json" -HostName 'PC' -NoPrune -WireView -PresentMon 6>$null | Out-Null
            $script:HPanels = Get-TestPanel "$script:TDir\h-out.json"
            $script:NPanels = Get-TestPanel "$script:TDir\n-out.json"
            function Get-Panel([object[]]$Panels, [int]$Id) { @($Panels | Where-Object id -eq $Id)[0] }
            function Get-Queries([object]$Panel) { @($Panel.targets | ForEach-Object query) }
        }
        It 'leaves no panel reading 1.x data only' {
            @($script:HPanels | ForEach-Object { if ($_.PSObject.Properties['transformations']) { $_.transformations } } | Where-Object { -not $_.id }).Count | Should -Be 0
            $lonely = @($script:HPanels | Where-Object { $_.PSObject.Properties['targets'] } | Where-Object {
                    $q = @(Get-Queries $_)
                    @($q | Where-Object { $_ -match 'FROM "hwinfo"' }).Count -and -not @($q | Where-Object { $_ -match 'FROM "(wtf_sensor|wtf_collector_health)"' }).Count })
            ($lonely | ForEach-Object { "$($_.id) $($_.title)" }) -join ', ' | Should -BeNullOrEmpty
            @($script:NPanels | ForEach-Object { $_.targets } | Where-Object { $_ -and $_.query -match 'wtf_(sensor|collector_health)' }).Count | Should -Be 0
        }
        It 'reads the share of time throttled as lines the panel averages, as fractions of 1' {
            $p = Get-Panel $script:HPanels 110
            @($p.targets).Count | Should -BeGreaterThan 3
            foreach ($q in Get-Queries $p) {
                $q | Should -Match '^SELECT (mean|max)\("v"\) FROM \(SELECT "value" AS "v" FROM "wtf_sensor"'
                $q | Should -Match ' GROUP BY time\(\$__interval\) fill\(null\)$'
                $q | Should -Not -Match '\*\s*100'
            }
            $p.fieldConfig.defaults.unit | Should -Be 'percentunit'
            $p.fieldConfig.defaults.max | Should -Be 1
            $p.options.reduceOptions.calcs | Should -Be @('mean')
            @($p.transformations | Where-Object id -eq 'calculateField').Count | Should -Be @($p.targets).Count
            $n = Get-Panel $script:NPanels 110
            $n.fieldConfig.defaults.unit | Should -Be 'percent'
            $n.options.reduceOptions.calcs | Should -Be @('lastNotNull')
            @(Get-Queries $n)[0] | Should -Match '^SELECT mean\("other"\)\*100 FROM "hwinfo"'
        }
        It 'keeps the flag that is always on readable as normal' {
            $p = Get-Panel $script:HPanels 307
            $o = @($p.fieldConfig.overrides | Where-Object { $_.matcher.options -eq 'Reliability Voltage (normal)' })
            $o.Count | Should -Be 1
            $mapping = ($o[0].properties | Where-Object id -eq 'mappings').value
            $mapping[0].options.'1'.text | Should -Be 'normal (always on)'
            (Get-Queries $p) -join "`n" | Should -Not -Match '\*\s*2\b'
        }
        It 'counts the picked GPU''s PCIe error counters in both measurements, each lane on its own' {
            $q = @(Get-Queries (Get-Panel $script:HPanels 308) | Where-Object { $_ -match '"d"' })[0]
            $q | Should -Match ([regex]::Escape('FROM "wtf_sensor" WHERE $timeFilter AND "host" =~ /^$host$/ AND "component" = ''gpu'' AND "sensor" = ''gpu[${gpu}]'' AND "unit" = ''none'''))
            $q | Should -Match 'gpu_pcie_lane_errors'
            $q | Should -Match ([regex]::Escape('"gpuIndex" = ''${gpu}'' GROUP BY time($__interval), "reading", "lane")'))
            $q | Should -Match ([regex]::Escape('non_negative_difference(max("other")) AS "d" FROM "hwinfo"'))
            $q | Should -Match ([regex]::Escape('("hwinfoReading" = '''' OR "source" = ''lhm'')'))
        }
        It 'reads the pin spread within 10 s of each measurement' {
            $q = @(Get-Queries (Get-Panel $script:HPanels 362))[0]
            $q | Should -Match ([regex]::Escape('SELECT max("value") - min("value") AS "spread" FROM "wtf_sensor"'))
            $q | Should -Match ([regex]::Escape('"sensor" = ''other[wireview]'' AND "unit" = ''ampere'' AND "reading" =~ /^(pin_1_current|pin_2_current)$/'))
            $q | Should -Match ([regex]::Escape('SELECT max("current") - min("current") AS "spread" FROM "hwinfo"'))
            ([regex]::Matches($q, 'GROUP BY time\(10s\)')).Count | Should -Be 2
        }
        It 'keeps every GPU in a panel that does not follow the GPU dropdown' {
            $fan = @(Get-Queries (Get-Panel $script:HPanels 605) | Where-Object { $_ -match 'gpu_fan1' })
            $fan.Count | Should -Be 1
            $fan[0] | Should -Match ([regex]::Escape('"gpuIndex" = ''0'''))
            $fan[0] | Should -Not -Match '\$\{gpu\}'
        }
        It 'shows a failure flag from either measurement and the latest life left, in panels of their own' {
            $life = Get-Panel $script:HPanels 703; $flags = Get-Panel $script:HPanels 704
            $life.options.reduceOptions.calcs | Should -Be @('lastNotNull')
            $flags.options.reduceOptions.calcs | Should -Be @('max')
            (Get-Queries $life) -join "`n" | Should -Match 'drive_remaining_life'
            (Get-Queries $life) -join "`n" | Should -Not -Match 'drive_failure'
            (Get-Queries $flags) -join "`n" | Should -Match 'drive_failure'
            foreach ($q in @(Get-Queries $life) + @(Get-Queries $flags)) { $q | Should -Match '"driveId" = ''C:''' }
            Get-Panel $script:NPanels 704 | Should -BeNullOrEmpty
            (Get-Panel $script:NPanels 703).gridPos.w | Should -Be 8
        }
        It 'shows the games of 1.x and 2.0 data, selected by process, and says where they come from' {
            foreach ($id in 101, 102, 204) {
                $p = Get-Panel $script:HPanels $id
                $two = @(Get-Queries $p | Where-Object { $_ -match '"wtf_sensor"' })
                $two.Count | Should -BeGreaterThan 0 -Because "panel $id"
                @(Get-Queries $p | Where-Object { $_ -match '"hwinfo"' }).Count | Should -Be $two.Count -Because "panel $id"
                # The 2.0 rows name their game in the 1.x column, so the frames merge into one table.
                foreach ($q in $two) { $q | Should -Match '^SELECT .*, "process" AS "sensorName" FROM \(SELECT ' }
                $p.transformations[0].id | Should -Be 'merge'
                $p.description | Should -Match 'LibreHardwareMonitor as the sensor source the FPS after the upgrade come from Intel''s PresentMon'
            }
            $name = (Get-Panel $script:HPanels 101).transformations[-1].options.regex
            foreach ($n in 'PresentMon [My Game.exe]', 'My Game.exe') { [regex]::Replace($n, $name, '$1') | Should -BeExactly 'My Game' }
            # Time played decides the game, so a 1 s 1.x sample does not outweigh a 10 s 2.0 one.
            (Get-Queries (Get-Panel $script:HPanels 101)) -join "`n" | Should -Match ([regex]::Escape('count("other") * 1 AS "samples"'))
            (Get-Queries (Get-Panel $script:HPanels 101)) -join "`n" | Should -Match ([regex]::Escape('count("value") * 10 AS "samples" FROM "wtf_sensor"'))
            foreach ($id in 201, 202, 203) {
                $p = Get-Panel $script:HPanels $id
                $two = @($p.targets | Where-Object { $_.query -match '"wtf_sensor"' })
                $two.Count | Should -BeGreaterThan 2
                foreach ($t in $two) {
                    $t.alias | Should -Match '^PresentMon \[\$tag_process\] '
                    $t.query | Should -Match ([regex]::Escape('GROUP BY time($__interval), "process" fill(null)'))
                }
                $p.fieldConfig.defaults.color.mode | Should -Be 'palette-classic-by-name'
                $p.PSObject.Properties['transformations'] | Should -BeNullOrEmpty
            }
            (Get-Panel $script:HPanels 201).targets[1].alias | Should -BeExactly 'PresentMon [$tag_process] Framerate Presented (avg)'
        }
        It 'reads the collector''s own health for freshness and gaps' {
            @(Get-Queries (Get-Panel $script:HPanels 1001))[0] | Should -Match ([regex]::Escape('SELECT sum("written") FROM "wtf_collector_health"'))
            $gaps = Get-Panel $script:HPanels 1008
            @($gaps.targets).Count | Should -Be 2
            (Get-Queries $gaps) -join "`n" | Should -Match 'FROM "wtf_collector_health"'
            $gaps.transformations[1].options.reduce.reducer | Should -Be 'sum'
        }
    }
    It 'names queries past Z as AA, AB (a panel with a query per core)' {
        Import-Module (Join-Path $script:Repo 'src\scripts\DashboardKit.psm1') -Force
        @(0, 25, 26, 27, 51, 52) | ForEach-Object { Get-RefId $_ } | Should -Be @('A', 'Z', 'AA', 'AB', 'AZ', 'BA')
    }
}
