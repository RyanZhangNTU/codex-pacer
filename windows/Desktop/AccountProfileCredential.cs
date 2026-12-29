using System;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed class AccountProfileCredential
{
    public string? Token { get; set; }
    public string? AlertBound { get; set; }
    public string? AlertBoundUSD { get; set; }
    public string? SelectedAccount { get; set; }
    public string? UserAgent { get; set; }
    public AccountCookie[] Cookies { get; set; } = [];
    public bool Rotated { get; set; }
    public bool BrowserOnly { get; set; }
    public DateTimeOffset? BrowserUntil { get; set; }
}

internal sealed class AccountCookie
{
    public string Name { get; set; } = "";
    public string Value { get; set; } = "";
    public string Domain { get; set; } = "";
    public string Path { get; set; } = "/";
    public DateTime? Expires { get; set; }
    public bool Secure { get; set; }
    public bool HttpOnly { get; set; }

    internal Cookie ToCookie() => new(Name, Value, Path)
    { Expires = Expires ?? DateTime.MinValue, Secure = Secure, HttpOnly = HttpOnly };

    internal static AccountCookie From(Cookie cookie) => new()
    {
        Name = cookie.Name, Value = cookie.Value, Domain = cookie.Domain, Path = cookie.Path,
        Expires = cookie.Expires == DateTime.MinValue ? null : cookie.Expires.ToUniversalTime(),
        Secure = cookie.Secure, HttpOnly = cookie.HttpOnly
    };
}

internal sealed class AccountCredentialStore(string profile, string provider)
{
    private readonly string file = Path.Combine(Path.GetFullPath(profile), "pacer-account-v1.bin");
    private readonly byte[] purpose = Encoding.UTF8.GetBytes("CodexPacer/account/v1/" + provider);

    internal AccountProfileCredential? Read()
    {
        FileQuarantine.CheckPath(file);
        try
        {
            using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            if (stream.Length > 512 * 1024) return null;
            byte[] encrypted = new byte[(int)stream.Length];
            stream.ReadExactly(encrypted);
            byte[] plain = ProtectedData.Unprotect(encrypted, purpose, DataProtectionScope.CurrentUser);
            try { return JsonSerializer.Deserialize<AccountProfileCredential>(plain); }
            finally { CryptographicOperations.ZeroMemory(plain); }
        }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException or CryptographicException or JsonException)
        { return null; }
    }

    internal void Save(AccountProfileCredential value)
    {
        byte[] plain = JsonSerializer.SerializeToUtf8Bytes(value);
        byte[] encrypted;
        try { encrypted = ProtectedData.Protect(plain, purpose, DataProtectionScope.CurrentUser); }
        catch (CryptographicException) { throw new IOException("Could not protect the account session."); }
        finally { CryptographicOperations.ZeroMemory(plain); }
        if (encrypted.Length > 512 * 1024) throw new IOException("The account session is too large.");
        FileQuarantine.CheckPath(file);
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        string temporary = file + "." + Guid.NewGuid().ToString("N");
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            { stream.Write(encrypted); stream.Flush(true); }
            File.Move(temporary, file, overwrite: true);
        }
        finally { File.Delete(temporary); }
    }

    internal void Clear()
    {
        FileQuarantine.CheckPath(file);
        try { File.Delete(file); } catch (DirectoryNotFoundException) { }
    }
}

/// The UI dispatcher owns this session. A profile change revokes queued reads and cookie writes.
internal sealed class NativeAccountSession(AccountCredentialStore store, Func<DateTimeOffset>? utcNow = null)
{
    private readonly Func<DateTimeOffset> now = utcNow ?? (() => DateTimeOffset.UtcNow);
    private readonly SemaphoreSlim gate = new(1, 1);
    private CancellationTokenSource? active;
    private int generation;

    internal AccountProfileCredential? BrowserCookieUpdate() =>
        store.Read() is { BrowserOnly: true, Rotated: true } profile ? profile : null;
    internal void BrowserCookiesUpdated(AccountProfileCredential restored) =>
        store.Save(new() { BrowserOnly = true, BrowserUntil = restored.BrowserUntil });

    internal void Cancel() { generation++; active?.Cancel(); }
    internal void Clear() { Cancel(); store.Clear(); }

    private void UseBrowser(AccountProfileCredential fallback)
    {
        fallback.BrowserOnly = true;
        fallback.BrowserUntil = now().AddHours(24);
        store.Save(fallback);
    }

    internal async Task<T> ReadAsync<T>(Func<CancellationToken, Task<AccountProfileCredential?>> extract,
        Func<AccountProfileCredential, Action, CancellationToken, Task<NativeAccountStep>> request,
        Func<CancellationToken, Task<T>> browser, Func<T, bool> browserSucceeded, Func<T, bool> browserSignedOut,
        Func<NativeAccountStep, T> project, CancellationToken cancellation)
    {
        int owner = generation;
        using var read = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        void Check()
        {
            read.Token.ThrowIfCancellationRequested();
            if (generation != owner) throw new OperationCanceledException();
        }
        async Task<T> ReadInBrowser()
        {
            var reply = await browser(read.Token);
            Check();
            if (browserSignedOut(reply)) store.Clear();
            return reply;
        }
        await gate.WaitAsync(read.Token);
        try
        {
            Check(); active = read;
            var credential = store.Read();
            bool probingExpiredFallback = false;
            if (credential is { BrowserOnly: true })
            {
                if (credential.BrowserUntil > now()) return await ReadInBrowser();
                probingExpiredFallback = true;
                // Extraction restores an outstanding cookie rotation if the previous
                // browser read was interrupted. It then replaces the expired record.
                if (!credential.Rotated) store.Clear();
                credential = null;
            }
            async Task<AccountProfileCredential?> Extract()
            {
                var value = await extract(read.Token);
                Check();
                if (value != null) store.Save(value); else store.Clear();
                return value;
            }
            credential ??= await Extract();
            for (int attempt = 0; credential != null; attempt++)
            {
                var current = credential;
                var result = await request(current, () => { Check(); store.Save(current); }, read.Token);
                Check();
                if (result.State == "browser")
                {
                    UseBrowser(current.Rotated ? current : new());
                    return await ReadInBrowser();
                }
                if (result.State != "unauthorized") return project(result);
                store.Clear();
                if (attempt == 1 || probingExpiredFallback)
                {
                    var confirmation = await browser(read.Token);
                    Check();
                    if (browserSucceeded(confirmation)) UseBrowser(new());
                    return confirmation;
                }
                try { credential = await Extract(); }
                catch (Exception error) when (ProviderLoginWindow.Recoverable(error) && !read.IsCancellationRequested)
                { Check(); break; }
            }
            return project(new() { State = "unauthorized" });
        }
        finally { active = null; gate.Release(); }
    }
}
