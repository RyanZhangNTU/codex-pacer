using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed class PricingUpdates : IDisposable
{
    internal sealed record Reply(string Revision, string Status, bool Bundled = false);
    internal const int MaximumBytes = 256 * 1024 + 256;
    private static ReadOnlySpan<byte> Marker => "pacer-pricing-ed25519:"u8;
    private static readonly Uri[] Sources =
    [
        new("https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/pricing/history-pricing-v1.signed"),
        new("https://cdn.jsdelivr.net/gh/RyanZhangNTU/codex-pacer@pricing/history-pricing-v1.signed")
    ];
    private readonly string path, publicKey;
    private readonly Func<string, string, CancellationToken, Task<Reply?>> install;
    private readonly HttpClient http;

    internal PricingUpdates(string dataRoot, Func<string, string, CancellationToken, Task<Reply?>> install,
        HttpMessageHandler? transport = null, string? publicKey = null)
    {
        path = Path.Combine(dataRoot, "Pricing", "history-pricing-v1.signed");
        this.install = install;
        this.publicKey = publicKey ?? WindowsUpdateChannel.Production.PublicKey;
        http = new HttpClient(transport ?? new SocketsHttpHandler
        {
            AllowAutoRedirect = false, UseCookies = false, MaxResponseDrainSize = 0, ActivityHeadersPropagator = null
        }) { Timeout = Timeout.InfiniteTimeSpan };
        http.DefaultRequestHeaders.CacheControl = new() { NoCache = true, NoStore = true };
        http.DefaultRequestHeaders.UserAgent.ParseAdd("CodexPacer");
    }

    private static (string Signature, byte[] Message) Split(byte[] file)
    {
        if (file.Length > MaximumBytes) throw new InvalidDataException();
        int newline = Array.IndexOf(file, (byte)'\n');
        // A 64-byte signature takes exactly 88 base64 characters, with no whitespace.
        if (newline != Marker.Length + 88 || !file.AsSpan().StartsWith(Marker))
            throw new InvalidDataException();
        return (Encoding.ASCII.GetString(file, Marker.Length, 88), file[(newline + 1)..]);
    }

    internal void Verify(byte[] file)
    {
        var (signature, message) = Split(file);
        if (!UpdateCatalog.Verify(message, signature, publicKey)) throw new InvalidDataException();
    }

    private void Delete()
    {
        UpdateFiles.Check(path);
        File.Delete(path);
    }

    private byte[]? ReadSaved()
    {
        try
        {
            byte[] file = UpdateFiles.Read(path, MaximumBytes);
            Verify(file);
            return file;
        }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
        catch (InvalidDataException) { Delete(); return null; }
    }

    private Task<Reply?> SendAsync(byte[] file, CancellationToken cancellation) =>
        install(path, Convert.ToHexStringLower(SHA256.HashData(file)), cancellation);

    internal async Task LoadSavedAsync(CancellationToken cancellation = default)
    {
        try
        {
            if (ReadSaved() is not { } file) return;
            try
            {
                if (await SendAsync(file, cancellation) is { Status: "current", Bundled: true }) Delete();
            }
            catch (EngineCommandException error) when (error.Code is "pricingInvalid" or "pricingChanged" or "pricingUnreadable")
            { Delete(); }
        }
        catch (Exception error) when (WindowsUpdateService.Recoverable(error)) { }
    }

    internal async Task<bool> CheckAsync(CancellationToken cancellation = default)
    {
        foreach (Uri source in Sources)
        {
            if (cancellation.IsCancellationRequested) return false;
            try
            {
                byte[] file = await DownloadAsync(source, cancellation);
                Verify(file);
                byte[]? previous = ReadSaved();
                cancellation.ThrowIfCancellationRequested();
                UpdateFiles.Write(path, file);
                bool keep = false;
                try
                {
                    var reply = await SendAsync(file, cancellation);
                    // A stopped engine gets the signed file at its next start.
                    keep = reply == null || reply.Status == "installed";
                    if (keep || reply?.Status == "current") return true;
                }
                finally
                {
                    if (!keep)
                    {
                        if (previous == null) Delete();
                        else UpdateFiles.Write(path, previous);
                    }
                }
            }
            catch (Exception error) when (WindowsUpdateService.Recoverable(error) || error is FormatException) { }
        }
        return false;
    }

    private async Task<byte[]> DownloadAsync(Uri source, CancellationToken cancellation)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(20));
        Uri target = source;
        for (int hop = 0; ; hop++)
        {
            if (target.Scheme != Uri.UriSchemeHttps || !target.IsDefaultPort || target.UserInfo.Length != 0 ||
                !string.Equals(target.Host, source.Host, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
            using var response = await http.GetAsync(target, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
            if (response.RequestMessage?.RequestUri != target) throw new InvalidDataException();
            if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308)
            {
                if (hop >= UpdateFeedClient.MaximumRedirects || response.Headers.Location is not { } location)
                    throw new InvalidDataException();
                target = new Uri(target, location);
                continue;
            }
            if (response.StatusCode != HttpStatusCode.OK || response.Content.Headers.ContentLength > MaximumBytes)
                throw new InvalidDataException();
            await using var stream = await response.Content.ReadAsStreamAsync(timeout.Token);
            byte[] buffer = new byte[MaximumBytes + 1];
            int count = await stream.ReadAtLeastAsync(buffer, buffer.Length, throwOnEndOfStream: false, cancellationToken: timeout.Token);
            if (count > MaximumBytes || response.Content.Headers.ContentLength is long length && length != count)
                throw new InvalidDataException();
            return buffer[..count];
        }
    }

    public void Dispose() => http.Dispose();
}
