using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.RegularExpressions;
using Wtf.Branding;

namespace Wtf.Tray;

/// <summary>Why an update does not go on, for the person who started it.</summary>
internal sealed class UpdateStoppedException(string message) : Exception(message);

/// <summary>The files of a release an update needs. Every address is made here, from the version.</summary>
internal static class ReleaseFiles
{
    /// <summary>The package has about 70 MB.</summary>
    public const long MaxPackageBytes = 512L * 1024 * 1024;

    public const int MaxChecksumBytes = 1024;

    public static string PackageName(string version) => $"wintelefluxana-{Checked(version)}.msi";

    public static Uri Package(string version) => new($"{Brand.ReleasesPage}/download/v{Checked(version)}/{PackageName(version)}");

    public static Uri Checksum(string version) => new($"{Package(version)}.sha256");

    /// <summary>The SHA-256 of the package, from its .sha256 file: one line, the hash and the package's name.</summary>
    public static string ParseChecksum(string text, string version) =>
        Regex.Match(text, @"^([0-9a-fA-F]{64}) [ *]" + Regex.Escape(PackageName(version)) + @"\r?\n?\z") is { Success: true } m
            ? m.Groups[1].Value.ToLowerInvariant() : throw new UpdateStoppedException("The checksum file of the release is not as expected.");

    static string Checked(string version) => TrayVersion.IsPackageVersion(version) ? version : throw new ArgumentException($"Not a version: {version}", nameof(version));
}

/// <summary>Downloads the files of a release: over https only, from GitHub's own hosts only, also after a redirect, and never more than
/// was expected.</summary>
/// <param name="web">What answers; Windows' own network when null.</param>
internal sealed class ReleaseDownload(HttpMessageHandler? web = null) : IDisposable
{
    const int MaxRedirects = 5;

    /// <summary>github.com sends the download on to one of the others.</summary>
    static readonly HashSet<string> Hosts = new(StringComparer.OrdinalIgnoreCase) { "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com" };

    readonly HttpClient http = NewClient(web);

    /// <summary>How long nothing may arrive.</summary>
    public TimeSpan Patience { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>How long one file may take.</summary>
    public TimeSpan Limit { get; init; } = TimeSpan.FromMinutes(60);

    static HttpClient NewClient(HttpMessageHandler? web)
    {
        // The limits are here: the client's own would count the whole download.
        var client = new HttpClient(web ?? new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false, ConnectTimeout = TimeSpan.FromSeconds(20) }) { Timeout = Timeout.InfiniteTimeSpan };
        client.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("wintelefluxana-update", null));
        return client;
    }

    public async Task<string> ReadTextAsync(Uri address, int maxBytes, CancellationToken cancel)
    {
        using var text = new MemoryStream();
        await SaveAsync(address, text, maxBytes, _ => { }, cancel);
        return Encoding.ASCII.GetString(text.ToArray());
    }

    /// <param name="percent">How much of it is there, each time that changes. Not called when the server does not say how large the file is.</param>
    /// <exception cref="UpdateStoppedException">It could not be downloaded.</exception>
    /// <exception cref="OperationCanceledException"><paramref name="cancel"/> asked for it.</exception>
    public async Task SaveAsync(Uri address, Stream to, long maxBytes, Action<int> percent, CancellationToken cancel)
    {
        using var whole = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        whole.CancelAfter(Limit);
        try
        {
            using var answer = await OpenAsync(address, whole.Token);
            var size = answer.Content.Headers.ContentLength;
            if (size > maxBytes)
            {
                throw TooLarge(address);
            }

            await using var from = await answer.Content.ReadAsStreamAsync(whole.Token);
            var buffer = new byte[128 * 1024];
            var (done, said) = (0L, -1);
            while (await WaitAsync(t => from.ReadAsync(buffer, t).AsTask(), whole.Token) is > 0 and var read)
            {
                done += read;
                if (done > maxBytes)
                {
                    throw TooLarge(address);
                }

                await WriteAsync(to, buffer.AsMemory(0, read), whole.Token);
                if (size > 0 && (int)Math.Min(100, done * 100 / size.Value) is var now && now != said)
                {
                    percent(said = now);
                }
            }

            if (size is { } expected && done != expected)
            {
                throw new UpdateStoppedException("The download broke off.");
            }
        }
        catch (OperationCanceledException) when (!cancel.IsCancellationRequested)
        {
            throw new UpdateStoppedException("The download took too long: GitHub did not answer in time.");
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException)
        {
            throw new UpdateStoppedException($"The download from GitHub failed: {ex.Message}");
        }
    }

    /// <summary>The answer with the file, after following GitHub's redirects.</summary>
    async Task<HttpResponseMessage> OpenAsync(Uri address, CancellationToken cancel)
    {
        for (var i = 0; i <= MaxRedirects; i++)
        {
            if (!IsAllowed(address))
            {
                throw new UpdateStoppedException($"The download was sent on to {address.Scheme}://{address.Host}, which is not one of GitHub's download servers.");
            }

            var to = address;
            var answer = await WaitAsync(t => http.GetAsync(to, HttpCompletionOption.ResponseHeadersRead, t), cancel);
            if (answer.StatusCode == HttpStatusCode.OK)
            {
                return answer;
            }

            using (answer)
            {
                if (answer.StatusCode is not (HttpStatusCode.MovedPermanently or HttpStatusCode.Found or HttpStatusCode.SeeOther or HttpStatusCode.TemporaryRedirect or HttpStatusCode.PermanentRedirect)
                    || answer.Headers.Location is not { } next)
                {
                    throw new UpdateStoppedException(answer.StatusCode == HttpStatusCode.NotFound
                        ? $"The release has no file {Name(address)}." : $"GitHub answered with an error ({(int)answer.StatusCode}).");
                }

                address = new Uri(address, next);
            }
        }

        throw new UpdateStoppedException("GitHub sent the download on too many times.");
    }

    internal static bool IsAllowed(Uri address) =>
        address.Scheme == Uri.UriSchemeHttps && address.IsDefaultPort && address.UserInfo.Length == 0 && Hosts.Contains(address.Host);

    /// <summary>One step of the download, which may not take longer than <see cref="Patience"/>.</summary>
    async Task<T> WaitAsync<T>(Func<CancellationToken, Task<T>> step, CancellationToken cancel)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        limit.CancelAfter(Patience);
        return await step(limit.Token);
    }

    static async Task WriteAsync(Stream to, ReadOnlyMemory<byte> bytes, CancellationToken cancel)
    {
        try
        {
            await to.WriteAsync(bytes, cancel);
        }
        catch (IOException ex)
        {
            throw new UpdateStoppedException($"The download could not be saved: {ex.Message}");      // the disk is full, for one
        }
    }

    static UpdateStoppedException TooLarge(Uri address) => new($"{Name(address)} is larger than it can be. Nothing of it is used.");

    static string Name(Uri address) => address.Segments[^1];

    public void Dispose() => http.Dispose();
}
