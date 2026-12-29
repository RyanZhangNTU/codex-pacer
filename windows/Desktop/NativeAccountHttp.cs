using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed class NativeAccountStep
{
    public string State { get; set; } = "";
    public string? Path { get; set; }
    public Dictionary<string, string>? Headers { get; set; }
    public string? Body { get; set; }
    public NativeAccountStep? ParallelDetail { get; set; }
    public JsonElement? Wallet { get; set; }
    public JsonElement? Credits { get; set; }
}

internal static class NativeAccountHttp
{
    private sealed record Reply(int Status, byte[] Body, bool Json = false, bool Challenge = false, bool Authenticate = false);
    private const int Limit = 262144;
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr Create(byte[] input, int length);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int Step(IntPtr read, int status, int json, int challenge, int authenticate, byte[] data, int count,
        [Out] byte[] output, int capacity);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void Destroy(IntPtr handle);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void Completed(IntPtr context, IntPtr bytes, int length);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr StartWallet(byte[] input, int length, IntPtr context, Completed completed);
    private sealed class Bridge
    {
        private static T Export<T>(string name) where T : Delegate =>
            NativeMotion.SharedExport<T>(Path.Combine(AppContext.BaseDirectory, "Engine"), name);
        internal readonly StartWallet Wallet = Export<StartWallet>("pacer_deepseek_wallet_start_v1");
        internal readonly Destroy CancelWallet = Export<Destroy>("pacer_deepseek_wallet_cancel_v1");
        internal readonly Destroy ReleaseWallet = Export<Destroy>("pacer_deepseek_wallet_release_v1");
        internal readonly Create CreateRead = Export<Create>("pacer_account_read_create_v1");
        internal readonly Step ReadStep = Export<Step>("pacer_account_read_step_v1");
        internal readonly Destroy EndRead = Export<Destroy>("pacer_account_read_destroy_v1");
    }
    private static readonly Lazy<Bridge?> Shared = new(() =>
    {
        try { return new Bridge(); } catch (InvalidDataException) { return null; }
    });
    internal static bool Available => Shared.Value != null;

    private static readonly Completed WalletCompleted = (context, bytes, length) =>
    {
        var reply = (TaskCompletionSource<byte[]>)GCHandle.FromIntPtr(context).Target!;
        byte[] data = length is > 0 and <= 65536 ? new byte[length] : [];
        if (data.Length > 0) Marshal.Copy(bytes, data, 0, data.Length);
        reply.TrySetResult(data);
    };

    private static async Task<NativeAccountStep> ReadWallet(Bridge bridge, byte[] binding, CancellationToken cancellation)
    {
        var reply = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        var context = GCHandle.Alloc(reply);
        IntPtr handle = IntPtr.Zero;
        try
        {
            handle = bridge.Wallet(binding, binding.Length, GCHandle.ToIntPtr(context), WalletCompleted);
            if (handle == IntPtr.Zero) throw new IOException("Could not read the wallet binding.");
            using var registration = cancellation.Register(() => bridge.CancelWallet(handle));
            byte[] data = await reply.Task;
            cancellation.ThrowIfCancellationRequested();
            return data.Length == 0 ? new() { State = "offline" } :
                JsonSerializer.Deserialize<NativeAccountStep>(data, Json) ?? throw new IOException();
        }
        finally { if (handle != IntPtr.Zero) bridge.ReleaseWallet(handle); context.Free(); }
    }

    internal static CookieContainer Jar(AccountProfileCredential profile, Uri origin)
    {
        var jar = new CookieContainer(512, 512, 16384);
        foreach (var saved in profile.Cookies)
        {
            var cookie = saved.ToCookie();
            // WebView2 prefixes a domain cookie with ".". Setting Domain on a
            // host-only cookie would give its replacement a different jar key.
            if (!string.Equals(saved.Domain, origin.IdnHost, StringComparison.OrdinalIgnoreCase)) cookie.Domain = saved.Domain;
            jar.Add(new UriBuilder(origin) { Path = saved.Path }.Uri, cookie);
        }
        return jar;
    }

    private static void SaveRotation(CookieContainer jar, AccountProfileCredential profile, Action save)
    {
        profile.Rotated = true;
        profile.Cookies = jar.GetAllCookies().Cast<Cookie>().Where(cookie => !cookie.Expired).Select(AccountCookie.From).ToArray();
        save();
    }

    internal static async Task<NativeAccountStep> ReadAsync(ProviderWebDefinition provider,
        AccountProfileCredential profile, Action save, CancellationToken cancellation, Func<HttpMessageHandler>? makeHandler = null)
    {
        var bridge = Shared.Value ?? throw new InvalidDataException();
        byte[] binding = JsonSerializer.SerializeToUtf8Bytes(new { provider = provider.ID, token = profile.Token,
            alertBound = profile.AlertBound, alertBoundUSD = profile.AlertBoundUSD,
            selectedAccount = profile.SelectedAccount, userAgent = profile.UserAgent });
        IntPtr handle;
        try
        {
            if (provider.ID == "deepseek") return await ReadWallet(bridge, binding, cancellation);
            handle = bridge.CreateRead(binding, binding.Length);
        }
        finally { CryptographicOperations.ZeroMemory(binding); }
        if (handle == IntPtr.Zero) throw new IOException("Could not read the account binding.");
        byte[] output = new byte[64 * 1024];
        NativeAccountStep Next(int status = 0, byte[]? body = null, bool json = false, bool challenge = false, bool authenticate = false)
        {
            int count = bridge.ReadStep(handle, status, json ? 1 : 0, challenge ? 1 : 0, authenticate ? 1 : 0,
                body ?? [], body?.Length ?? 0, output, output.Length);
            if (count <= 0) throw new IOException("Could not read the account reply.");
            return JsonSerializer.Deserialize<NativeAccountStep>(output.AsSpan(0, count), Json) ?? throw new IOException();
        }
        try
        {
            var step = Next();
            if (step.State != "request") return step;
            CookieContainer jar;
            try { jar = Jar(profile, provider.Origin); }
            catch (CookieException) { return new() { State = "browser" }; }
            using var client = new HttpClient(makeHandler?.Invoke() ?? new HttpClientHandler
            { AllowAutoRedirect = false, UseCookies = false, AutomaticDecompression = DecompressionMethods.All });
            using var read = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
            read.CancelAfter(ProviderWebSession.ReadTimeout);
            using var details = CancellationTokenSource.CreateLinkedTokenSource(read.Token);
            async Task<Reply> Fetch(NativeAccountStep item, CancellationToken token)
            {
                var uri = new Uri(provider.Origin, item.Path ?? throw new InvalidDataException());
                var method = item.Body == null ? HttpMethod.Get : HttpMethod.Post;
                if (!provider.IsReaderRequest(uri.AbsoluteUri, method.Method)) throw new InvalidDataException();
                using var request = new HttpRequestMessage(method, uri);
                request.Headers.Accept.ParseAdd("application/json");
                string cookies = jar.GetCookieHeader(uri);
                if (cookies.Any(char.IsControl)) return new(403, []);
                if (cookies.Length > 0) request.Headers.TryAddWithoutValidation("Cookie", cookies);
                foreach (var header in item.Headers ?? []) request.Headers.TryAddWithoutValidation(header.Key, header.Value);
                if (item.Body != null) request.Content = new StringContent(item.Body, Encoding.UTF8, "application/json");
                try
                {
                    using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
                    int status = (int)response.StatusCode;
                    bool json = response.Content.Headers.ContentType?.MediaType?.Contains("application/json", StringComparison.OrdinalIgnoreCase) == true;
                    bool waf = response.Headers.Contains("x-amzn-waf-action") ||
                        response.Headers.TryGetValues("cf-mitigated", out var mitigation) && mitigation.Contains("challenge", StringComparer.OrdinalIgnoreCase);
                    byte[] body = (status is 200 or 403) && !waf ? await ReadBody(response.Content, token) : [];
                    // Login redirects and rejections can replace or expire the browser's session cookies.
                    if (status == 200 && json && !waf && response.Headers.TryGetValues("Set-Cookie", out var rotations))
                    {
                        foreach (string field in rotations)
                        {
                            try { jar.SetCookies(uri, field); } catch (CookieException) { }
                        }
                        SaveRotation(jar, profile, save);
                    }
                    return new(status, body, json, waf, response.Headers.WwwAuthenticate.Any());
                }
                catch (Exception error) when ((error is HttpRequestException or OperationCanceledException) && !cancellation.IsCancellationRequested)
                { return new(-1, []); }
            }
            while (step.State == "request")
            {
                bool detail = step.Path?.EndsWith("-packages", StringComparison.Ordinal) == true;
                if (detail) details.CancelAfter(TimeSpan.FromSeconds(3.5));
                var token = detail ? details.Token : read.Token;
                var first = Fetch(step, token);
                Reply[] replies = step.ParallelDetail is { } other ? await Task.WhenAll(first, Fetch(other, token)) : [await first];
                cancellation.ThrowIfCancellationRequested();
                foreach (var reply in replies)
                {
                    step = Next(reply.Status, reply.Body, reply.Json, reply.Challenge, reply.Authenticate);
                    if (step.State != "request") break;
                }
            }
            return step;
        }
        finally { CryptographicOperations.ZeroMemory(output); bridge.EndRead(handle); }
    }

    private static async Task<byte[]> ReadBody(HttpContent content, CancellationToken token)
    {
        if (content.Headers.ContentLength > Limit) return new byte[Limit + 1];
        using var stream = await content.ReadAsStreamAsync(token);
        using var bytes = new MemoryStream();
        byte[] buffer = new byte[8192];
        while (bytes.Length <= Limit)
        {
            int count = await stream.ReadAsync(buffer.AsMemory(0, Math.Min(buffer.Length, Limit + 1 - (int)bytes.Length)), token);
            if (count == 0) break;
            bytes.Write(buffer, 0, count);
        }
        return bytes.ToArray();
    }
}
