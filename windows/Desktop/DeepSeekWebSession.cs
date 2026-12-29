using System;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Web.WebView2.Core;

namespace CodexPacer.Windows;

internal interface IDeepSeekWebSession : IAsyncDisposable
{
    bool Available { get; }
    bool SignInWasNew => true;
    Task<DeepSeekWebReply> ReadAsync(CancellationToken cancellation);
    Task<bool> SignInAsync();
    Task ClearAsync(CancellationToken cancellation);
}

internal sealed class DeepSeekWebSession : ProviderWebSession, IDeepSeekWebSession
{
    internal DeepSeekWebSession(UiText ui) : this(ui,
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CodexPacer", "Web", "DeepSeek"), null, null) { }
    internal DeepSeekWebSession(UiText ui, string directory, Action<CoreWebView2>? fixture, bool? darkOverride)
        : base(ui, ProviderWebDefinition.DeepSeek, directory, fixture, darkOverride)
    { NativeSession = new(new AccountCredentialStore(directory, "deepseek")); }
    protected override NativeAccountSession NativeSession { get; }
    private static readonly Lazy<string> CredentialScript = new(() =>
    {
        using var stream = typeof(DeepSeekWebSession).Assembly.GetManifestResourceStream("CodexPacer.Windows.Assets.Web.deepseek-account-credential.js")
            ?? throw new InvalidDataException();
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    });
    protected override ProviderLoginWindow CreateLogin(Task<CoreWebView2Environment> environment, CancellationToken lifetime)
        => new DeepSeekLoginWindow(ui, environment, fixture, darkOverride, lifetime);
    protected override Task<string?> ReadFingerprintAsync(CancellationToken cancellation) => base.ReadAsync(async (page, token) =>
    {
        await page.NavigateReader(new Uri(DeepSeekWebScripts.Origin, ".codex-pacer/balance/" + Guid.NewGuid().ToString("N")), token);
        return ProviderLoginWindow.Fingerprint(await page.Evaluate(DeepSeekWebScripts.Shared.SignedIn, token));
    }, cancellation);
    // The engine bounds this read and cancels it via the host request token.
    public Task<DeepSeekWebReply> ReadAsync(CancellationToken cancellation)
    {
        if (ProfileChanging) throw new OperationCanceledException();
        if (fixture != null || !NativeAccountHttp.Available) return BrowserBalance(cancellation);
        return NativeSession.ReadAsync(Extract, (profile, save, token) =>
            NativeAccountHttp.ReadAsync(ProviderWebDefinition.DeepSeek, profile, save, token),
            BrowserBalance, reply => reply.State == "ok", reply => reply.State == "signedOut",
            result => result.Wallet is { } wallet ? DeepSeekWebReply.FromPage(wallet) :
                new DeepSeekWebReply(result.State switch { "unauthorized" => "signedOut", "offline" => "offline", _ => "invalid" }), cancellation);
    }

    private Task<AccountProfileCredential?> Extract(CancellationToken cancellation) => base.ReadAsync(async (page, token) =>
    {
        await page.NavigateReader(new Uri(DeepSeekWebScripts.Origin, ".codex-pacer/balance/" + Guid.NewGuid().ToString("N")), token);
        var value = await page.Evaluate(CredentialScript.Value, token);
        if (value.ValueKind != JsonValueKind.Object || value.GetProperty("token").GetString() is not { } key) return null;
        return new AccountProfileCredential { Token = key, AlertBound = DeepSeekWebReply.Money(value, "alertBound"),
            AlertBoundUSD = DeepSeekWebReply.Money(value, "alertBoundUSD") };
    }, cancellation, readTimeout: Timeout.InfiniteTimeSpan);

    private Task<DeepSeekWebReply> BrowserBalance(CancellationToken cancellation) => base.ReadAsync(async (page, token) =>
    {
        await page.NavigateReader(new Uri(DeepSeekWebScripts.Origin, ".codex-pacer/balance/" + Guid.NewGuid().ToString("N")), token);
        return DeepSeekWebReply.FromPage(await page.Evaluate(DeepSeekWebScripts.Shared.Summary, token));
    }, cancellation, readTimeout: Timeout.InfiniteTimeSpan);
}
