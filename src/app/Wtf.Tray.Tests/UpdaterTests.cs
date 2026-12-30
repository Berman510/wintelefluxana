using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Xunit;

namespace Wtf.Tray.Tests;

/// <summary>The part of an update that runs as administrator, with stand-ins for GitHub, Windows Installer and the PC.</summary>
public sealed class UpdaterTests : IDisposable
{
    const string Version = "2.2.0", Msi = "/Berman510/wintelefluxana/releases/download/v2.2.0/wintelefluxana-2.2.0.msi";

    readonly TemporaryFolder folder = new();
    readonly GitHub web = new();
    readonly ReleaseDownload download;
    readonly Admin pc;
    readonly List<UpdateProgress> steps = [];
    readonly byte[] package = RandomNumberGenerator.GetBytes(300_000);

    public UpdaterTests()
    {
        folder.Write(@"app\wintelefluxana.exe", "x");
        folder.Write(@"package\msi\Open-Setup.ps1", "x");
        folder.Write(@"package\app\wintelefluxana.exe", "x");
        WriteInstalled("2.1.0");
        download = new ReleaseDownload(web);
        pc = new Admin(folder) { Signature = new(Certificates.New(Publisher.Own.Name, Publisher.Own.Identity)) };
        pc.OnInstall = () => pc.InstalledPackage = new(folder["package"] + @"\", Version);
        web.Files[Msi] = package;
        web.Files[Msi + ".sha256"] = Encoding.ASCII.GetBytes($"{Convert.ToHexStringLower(SHA256.HashData(package))}  wintelefluxana-2.2.0.msi\n");
    }

    public void Dispose()
    {
        download.Dispose();
        folder.Dispose();
    }

    void WriteInstalled(string version) => folder.Write(@"tray\tray.json", JsonSerializer.Serialize(new { version, statusFile = folder[@"data\status\collector.json"] }));

    Task<UpdateResult> RunAsync(string version = Version, CancellationToken cancel = default) =>
        new Updater(TrayPaths.Under(folder.Path), pc, download, Publisher.Own).RunAsync(version, new Steps(steps), cancel);

    /// <summary>Nothing was installed or started, and nothing is left.</summary>
    async Task<string> StopsAsync(string version = Version)
    {
        var r = await RunAsync(version);
        Assert.Equal((UpdateEnd.Failed, false), (r.End, r.PackageInPlace));
        Assert.Empty(pc.Installed);
        Assert.Empty(pc.Started);
        AssertClean();
        return r.Problem;
    }

    void AssertClean()
    {
        Assert.Empty(Directory.GetDirectories(folder.Path, "app.staging-*"));
        Assert.False(pc.Locked);
    }

    [Fact]
    public async Task Downloads_checks_and_installs_the_package_and_hands_over_to_its_setup()
    {
        pc.OnStart = AssertStagingIsGone;
        Assert.Equal(new UpdateResult(UpdateEnd.HandedOver, "2.1.0", PackageInPlace: true), await RunAsync());
        Assert.Equal([$"https://github.com{Msi}.sha256", $"https://github.com{Msi}"], web.Asked);
        var (file, bytes, log) = Assert.Single(pc.Installed);
        Assert.Equal((folder["app.staging-1"], "wintelefluxana-2.2.0.msi"), (Path.GetDirectoryName(file), Path.GetFileName(file)));
        Assert.Equal(package, bytes);
        Assert.Equal(folder[@"data\diagnostics\update\msi.log"], log);
        Assert.Equal(new LaunchCommand(folder[@"package\app\wintelefluxana.exe"], $"setup --setup-dir \"{folder["package"]}\" --start upgrade --now") { WorkingFolder = Environment.SystemDirectory },
            Assert.Single(pc.Started));
        Assert.Equal([UpdatePhase.Preparing, UpdatePhase.Downloading, UpdatePhase.Checking, UpdatePhase.Installing, UpdatePhase.Starting], steps.Select(s => s.Phase).Distinct());
        Assert.Equal(100, steps.Last(s => s.Phase == UpdatePhase.Downloading).Percent);
        AssertClean();

        void AssertStagingIsGone() => Assert.Empty(Directory.GetDirectories(folder.Path, "app.staging-*"));
    }

    [Theory]
    [InlineData("2.1.0")]
    [InlineData("2.0.9")]
    [InlineData("1.99.99")]
    [InlineData("2.2")]
    [InlineData("2.2.0-beta")]
    [InlineData("v2.2.0")]
    [InlineData("02.2.0")]
    [InlineData("2.2.0/../../x")]
    [InlineData("256.0.0")]
    public async Task Refuses_what_is_no_newer_version(string version)
    {
        Assert.Contains("is not newer than the installed 2.1.0", await StopsAsync(version));
        Assert.Empty(web.Asked);
    }

    [Fact]
    public async Task Refuses_when_the_installed_version_is_not_known()
    {
        WriteInstalled("dev");
        Assert.Contains("is not newer", await StopsAsync());
        File.Delete(folder[@"tray\tray.json"]);
        await StopsAsync();
        Assert.Empty(web.Asked);
    }

    [Theory]
    [InlineData("app")]
    [InlineData("tray")]
    public async Task Refuses_an_install_that_others_can_change(string part)
    {
        pc.Untrusted = folder[part];
        Assert.Contains($"{folder[part]} can be changed by someone", await StopsAsync());
        Assert.Empty(web.Asked);
    }

    [Fact]
    public async Task One_update_at_a_time_and_not_while_a_setup_window_is_open()
    {
        pc.Locked = true;
        Assert.StartsWith("Another update is running", (await RunAsync()).Problem);
        pc.Locked = false;
        pc.InstalledPackage = new(folder["package"], "2.1.0");
        pc.OpenFrom = folder["package"];
        Assert.StartsWith("A setup or settings window of wintelefluxana is open.", await StopsAsync());
        Assert.Empty(web.Asked);
    }

    [Fact]
    public async Task Does_not_download_what_is_on_the_PC_already()
    {
        pc.InstalledPackage = new(folder["package"], Version);
        Assert.Equal(UpdateEnd.HandedOver, (await RunAsync()).End);
        Assert.Empty(web.Asked);
        Assert.Empty(pc.Installed);
        Assert.Single(pc.Started);
        pc.Started.Clear();
        pc.InstalledPackage = new(folder["package"], "2.3.0");
        Assert.StartsWith("The setup files of version 2.3.0, which is newer", await StopsAsync());
    }

    [Fact]
    public async Task Stops_when_the_checksum_is_another_one()
    {
        web.Files[Msi] = [.. package[..^1], (byte)(package[^1] ^ 1)];
        Assert.StartsWith("The download is damaged", await StopsAsync());
    }

    [Theory]
    [InlineData("")]
    [InlineData("<html></html>")]
    [InlineData("0000000000000000000000000000000000000000000000000000000000000000  wintelefluxana-2.1.0.msi\n")]
    [InlineData("0000000000000000000000000000000000000000000000000000000000000000  wintelefluxana-2.2.0.msi\n0000000000000000000000000000000000000000000000000000000000000000  wintelefluxana-2.2.0.msi\n")]
    [InlineData("00000000000000000000000000000000  wintelefluxana-2.2.0.msi\n")]
    public async Task Stops_when_the_checksum_file_is_not_as_expected(string text)
    {
        web.Files[Msi + ".sha256"] = Encoding.ASCII.GetBytes(text);
        Assert.Equal("The checksum file of the release is not as expected.", await StopsAsync());
        Assert.Single(web.Asked);
    }

    [Fact]
    public async Task Stops_without_a_valid_signature()
    {
        pc.Signature = null;
        Assert.Equal("The downloaded package has no valid signature.", await StopsAsync());
    }

    [Fact]
    public async Task Stops_when_somebody_else_signed_it()
    {
        pc.Signature = new(Certificates.New("Somebody Else", Publisher.Own.Identity));
        Assert.Contains("is signed by 'CN=Somebody Else'", await StopsAsync());
        pc.Signature = new(Certificates.New(Publisher.Own.Name, "1.3.6.1.4.1.311.97.1.2.3.4"));
        Assert.Contains($"not by {Publisher.Own.Name}", await StopsAsync());
    }

    [Fact]
    public async Task Stops_when_this_PC_does_not_trust_the_certificate()
    {
        pc.Signature = new(Certificates.New(Publisher.Own.Name, Publisher.Own.Identity), "revoked");
        Assert.Equal("This PC does not trust the signature of the downloaded package (revoked).", await StopsAsync());
    }

    [Theory]
    [InlineData("{00000000-528F-490B-9EB3-02D05D1E95F7}", Version)]
    [InlineData(MsiIdentity.OwnUpgradeCode, "2.1.0")]
    [InlineData(MsiIdentity.OwnUpgradeCode, "2.3.0")]
    public async Task Stops_when_it_is_another_product_or_version(string product, string version)
    {
        pc.Identity = new(product, version);
        Assert.Equal("The downloaded package is not wintelefluxana 2.2.0.", await StopsAsync());
    }

    [Theory]
    [InlineData(1618, "one at a time")]
    [InlineData(1602, "was cancelled")]
    [InlineData(1625, "policy")]
    [InlineData(1603, "error 1603")]
    [InlineData(1638, "msi.log")]
    public async Task Says_why_Windows_Installer_did_not_install_it(int code, string says)
    {
        pc.ExitCode = code;
        pc.OnInstall = () => { };
        var r = await RunAsync();
        Assert.Equal((UpdateEnd.Failed, "2.1.0", false), (r.End, r.Installed, r.PackageInPlace));
        Assert.Contains(says, r.Problem);
        Assert.Empty(pc.Started);
        AssertClean();
    }

    [Theory]
    [InlineData(3010)]
    [InlineData(1641)]
    public async Task Does_not_start_setup_before_a_restart_Windows_wants(int code)
    {
        pc.ExitCode = code;
        Assert.Equal(new UpdateResult(UpdateEnd.RestartWanted, "2.1.0", PackageInPlace: true), await RunAsync());
        Assert.Empty(pc.Started);
        AssertClean();
    }

    [Fact]
    public async Task Says_that_only_setup_is_left_when_that_cannot_be_started()
    {
        async Task FailsAsync(string says)
        {
            pc.InstalledPackage = null;
            var r = await RunAsync();
            Assert.Equal((UpdateEnd.Failed, "2.1.0", true), (r.End, r.Installed, r.PackageInPlace));
            Assert.Contains(says, r.Problem);
            Assert.Empty(pc.Started);
            AssertClean();
        }

        pc.Untrusted = folder["package"];
        await FailsAsync("can be changed by someone");
        pc.Untrusted = null;
        pc.OnStart = () => throw new System.ComponentModel.Win32Exception(5, "denied");
        await FailsAsync("Setup could not be started: denied");
        pc.OnStart = () => { };
        var after = pc.OnInstall;
        pc.OnInstall = () => { };
        await FailsAsync("were not found where Windows Installer should have put them");
        pc.OnInstall = after;
        File.Delete(folder[@"package\app\wintelefluxana.exe"]);
        await FailsAsync("wintelefluxana.exe is missing");
    }

    [Fact]
    public async Task Cancelling_the_download_leaves_nothing_behind()
    {
        using var cancel = new CancellationTokenSource();
        web.OnRequest = r =>
        {
            if (r.AbsolutePath == Msi)
            {
                cancel.Cancel();
            }
        };
        Assert.Equal(UpdateEnd.Cancelled, (await RunAsync(cancel: cancel.Token)).End);
        Assert.Empty(pc.Installed);
        AssertClean();
    }

    [Fact]
    public async Task Cancelling_too_late_does_not_stop_Windows_Installer_halfway()
    {
        using var cancel = new CancellationTokenSource();
        var after = pc.OnInstall;
        pc.OnInstall = () =>
        {
            cancel.Cancel();
            after();
        };
        Assert.Equal(UpdateEnd.HandedOver, (await RunAsync(cancel: cancel.Token)).End);
    }

    [Fact]
    public async Task Follows_GitHub_to_its_own_download_servers_only()
    {
        web.Redirects[Msi] = "https://release-assets.githubusercontent.com/x/wintelefluxana.msi?sig=1";
        web.Files["/x/wintelefluxana.msi"] = package;
        Assert.Equal(UpdateEnd.HandedOver, (await RunAsync()).End);
        pc.InstalledPackage = null;
        pc.Installed.Clear();
        pc.Started.Clear();
        foreach (var wrong in new[]
        {
            "https://example.com/x/wintelefluxana.msi", "http://github.com/x/wintelefluxana.msi", "https://github.com.example.com/x/wintelefluxana.msi", "https://raw.githubusercontent.com/x/wintelefluxana.msi",
            "https://user@github.com/x/wintelefluxana.msi", "https://github.com:8443/x/wintelefluxana.msi", "file:///C:/x/wintelefluxana.msi",
        })
        {
            web.Asked.Clear();
            web.Redirects[Msi] = wrong;
            Assert.Contains("not one of GitHub's download servers", await StopsAsync());
            Assert.Equal(2, web.Asked.Count);      // the other server is not asked
        }

        web.Redirects[Msi] = Msi;
        Assert.Contains("too many times", await StopsAsync());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_file_that_is_too_large_is_not_downloaded_to_the_end(bool saysSo)
    {
        web.SaysSize = saysSo;
        web.Files["/large"] = new byte[5000];
        using var to = new MemoryStream();
        var ex = await Assert.ThrowsAsync<UpdateStoppedException>(() => download.SaveAsync(new Uri("https://github.com/large"), to, 4999, _ => { }, default));
        Assert.Equal("large is larger than it can be. Nothing of it is used.", ex.Message);
        Assert.Equal(0, to.Length);
        await download.SaveAsync(new Uri("https://github.com/large"), to, 5000, _ => { }, default);
        Assert.Equal(5000, to.Length);
        web.Files[Msi + ".sha256"] = new byte[ReleaseFiles.MaxChecksumBytes + 1];
        Assert.Contains("is larger than it can be", await StopsAsync());
    }

    [Fact]
    public async Task Says_what_is_wrong_with_the_download()
    {
        web.Files.Remove(Msi);
        Assert.Equal("The release has no file wintelefluxana-2.2.0.msi.", await StopsAsync());
        web.Status = HttpStatusCode.ServiceUnavailable;
        Assert.Contains("(503)", await StopsAsync());
        web.OnRequest = _ => throw new HttpRequestException("no network");
        Assert.Equal("The download from GitHub failed: no network", await StopsAsync());
    }

    [Fact]
    public async Task Does_not_wait_for_ever()
    {
        web.Hangs = true;
        using var impatient = new ReleaseDownload(web) { Patience = TimeSpan.FromMilliseconds(50) };
        await Assert.ThrowsAsync<UpdateStoppedException>(() => impatient.ReadTextAsync(ReleaseFiles.Checksum(Version), 100, default));
        using var slow = new ReleaseDownload(web) { Limit = TimeSpan.FromMilliseconds(50) };
        Assert.Contains("took too long", (await Assert.ThrowsAsync<UpdateStoppedException>(() => slow.ReadTextAsync(ReleaseFiles.Checksum(Version), 100, default))).Message);
    }

    [Fact]
    public void Every_address_is_made_from_the_version()
    {
        Assert.Equal("https://github.com/Berman510/wintelefluxana/releases/download/v2.2.0/wintelefluxana-2.2.0.msi.sha256", ReleaseFiles.Checksum(Version).AbsoluteUri);
        Assert.Throws<ArgumentException>(() => ReleaseFiles.Package("2.2.0/x"));
        Assert.Throws<ArgumentException>(() => LaunchCommand.Update(@"C:\x", "2.2.0 --root C:\\y"));
    }

    /// <summary>Tells at once: the order is what is tested.</summary>
    sealed class Steps(List<UpdateProgress> steps) : IProgress<UpdateProgress>
    {
        public void Report(UpdateProgress value) => steps.Add(value);
    }

    /// <summary>GitHub, by path, whichever of its servers is asked.</summary>
    sealed class GitHub : HttpMessageHandler
    {
        public Dictionary<string, byte[]> Files { get; } = [];
        public Dictionary<string, string> Redirects { get; } = [];
        public List<string> Asked { get; } = [];
        public Action<Uri> OnRequest { get; set; } = _ => { };
        public HttpStatusCode Status { get; set; } = HttpStatusCode.OK;
        public bool SaysSize { get; set; } = true;
        public bool Hangs { get; set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancel)
        {
            var address = request.RequestUri!;
            Asked.Add(address.AbsoluteUri);
            OnRequest(address);
            if (Hangs)
            {
                await Task.Delay(Timeout.Infinite, cancel);
            }

            cancel.ThrowIfCancellationRequested();
            if (Redirects.TryGetValue(address.AbsolutePath, out var to))
            {
                return new(HttpStatusCode.Found) { Headers = { Location = new Uri(to, UriKind.RelativeOrAbsolute) } };
            }

            if (Status != HttpStatusCode.OK || !Files.TryGetValue(address.AbsolutePath, out var file))
            {
                return new(Status == HttpStatusCode.OK ? HttpStatusCode.NotFound : Status);
            }

            var content = new StreamContent(new MemoryStream(file));
            content.Headers.ContentLength = SaysSize ? file.Length : null;
            return new(HttpStatusCode.OK) { Content = SaysSize ? content : new Endless(file) };
        }

        /// <summary>A body that does not say how large it is.</summary>
        sealed class Endless(byte[] file) : HttpContent
        {
            protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => stream.WriteAsync(file).AsTask();

            protected override Task<Stream> CreateContentReadStreamAsync() => Task.FromResult<Stream>(new MemoryStream(file));

            protected override bool TryComputeLength(out long length)
            {
                length = 0;
                return false;
            }
        }
    }

    /// <summary>A PC where Windows Installer does what the test says.</summary>
    sealed class Admin(TemporaryFolder folder) : IUpdateSystem
    {
        int folders;

        public PackageRecord? InstalledPackage { get; set; }
        public string? Untrusted { get; set; }
        public bool Locked { get; set; }
        public string? OpenFrom { get; set; }
        public PackageSignature? Signature { get; set; }
        public MsiIdentity Identity { get; set; } = new(MsiIdentity.OwnUpgradeCode, Version);
        public int ExitCode { get; set; }
        public Action OnInstall { get; set; } = () => { };
        public Action OnStart { get; set; } = () => { };
        public List<(string File, byte[] Bytes, string Log)> Installed { get; } = [];
        public List<LaunchCommand> Started { get; } = [];

        public string? FindPathProblem(string path) => path == Untrusted ? $"{path} can be changed by someone" : null;

        public IDisposable? TakeLock(string installRoot)
        {
            Assert.Equal(folder.Path, installRoot);
            if (Locked)
            {
                return null;
            }

            Locked = true;
            return new Release(() => Locked = false);
        }

        public bool IsOpenFrom(string path) => path == OpenFrom;

        public string CreateStagingFolder(string installRoot) => Directory.CreateDirectory(Path.Combine(installRoot, $"app.staging-{++folders}")).FullName;

        public Stream CreateFile(string path) => new FileStream(path, FileMode.CreateNew);

        public void RemoveStagingFolder(string path) => Directory.Delete(path, recursive: true);

        public string PrepareLog(string dataRoot) => Path.Combine(dataRoot, "diagnostics", "update", "msi.log");

        // Its own copy each time: the update gives the certificate back.
        public PackageSignature? ReadSignature(string file) => Signature is { } s ? s with { Signer = new(s.Signer) } : null;

        public MsiIdentity ReadPackage(string file) => Identity;

        public Task<int> InstallAsync(string package, string log)
        {
            Installed.Add((package, File.ReadAllBytes(package), log));
            OnInstall();
            return Task.FromResult(ExitCode);
        }

        public void Start(LaunchCommand command)
        {
            OnStart();
            Started.Add(command);
        }

        sealed class Release(Action action) : IDisposable
        {
            public void Dispose() => action();
        }
    }
}

/// <summary>Certificates for signing code, made for a test and trusted by nobody.</summary>
internal static class Certificates
{
    public static X509Certificate2 New(string name, params string[] identities)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest($"CN={name}", key, HashAlgorithmName.SHA256);
        request.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension([new Oid("1.3.6.1.5.5.7.3.3"), .. identities.Select(i => new Oid(i))], critical: false));
        return request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(1));
    }
}
