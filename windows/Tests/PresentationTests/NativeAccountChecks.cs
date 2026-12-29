using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using CodexPacer.Windows;

internal static class NativeAccountChecks
{
    internal static async Task Run()
    {
        string root = Path.Combine(Path.GetTempPath(), "pacer-account-" + Guid.NewGuid().ToString("N"));
        var store = new AccountCredentialStore(root, "deepseek");
        var now = new DateTimeOffset(2026, 12, 1, 0, 0, 0, TimeSpan.Zero);
        var session = new NativeAccountSession(store, () => now);
        int extracts = 0, reads = 0, browsers = 0;
        string state = "ready";
        bool rejectOnce = false;
        Task<string> Read() => session.ReadAsync(token =>
        {
            extracts++;
            return Task.FromResult<AccountProfileCredential?>(new() { Token = "synthetic-account-token-" + extracts, AlertBound = "20", AlertBoundUSD = "3" });
        }, (profile, save, token) =>
        {
            reads++;
            string result = rejectOnce ? "unauthorized" : state;
            rejectOnce = false;
            return Task.FromResult(new NativeAccountStep { State = result });
        }, token => { browsers++; return Task.FromResult("browser"); }, reply => reply == "browser", reply => reply == "signedOut",
            step => step.State, CancellationToken.None);
        try
        {
            Check(await Read() == "ready" && extracts == 1 && reads == 1, "The upgrade reads the existing profile once");
            session = new NativeAccountSession(new AccountCredentialStore(root, "deepseek"), () => now);
            Check(await Read() == "ready" && extracts == 1, "Relaunch uses the protected profile");
            Check(store.Read() is { AlertBound: "20", AlertBoundUSD: "3" }, "The native profile keeps the two platform alerts separate");
            Check(!Encoding.UTF8.GetString(File.ReadAllBytes(Directory.GetFiles(root).Single())).Contains("synthetic-account-token"),
                "The token must stay out of the file's cleartext");
            Check(new AccountCredentialStore(root, "workbuddy").Read() == null, "Another provider cannot open this binding");
            rejectOnce = true;
            Check(await Read() == "ready" && extracts == 2 && reads == 4 && browsers == 0,
                "A renewed profile succeeds on the one native retry");
            state = "browser";
            Check(await Read() == "browser" && browsers == 1 && store.Read()?.BrowserOnly == true, "A block selects the browser immediately");
            int afterBlock = reads, beforeProbe = extracts;
            var expiry = now.AddHours(24);
            Check(store.Read()?.BrowserUntil == expiry, "The first block records a 24-hour deadline");
            session = new NativeAccountSession(store, () => now);
            now = expiry.AddTicks(-1);
            Check(await Read() == "browser" && reads == afterBlock && browsers == 2 && extracts == beforeProbe,
                "Browser reads after restart keep the original deadline");
            now = expiry;
            Check(await Read() == "browser" && reads == afterBlock + 1 && extracts == beforeProbe + 1 &&
                store.Read()?.BrowserUntil == now.AddHours(24), "A second block starts another day after one fresh native probe");
            now = now.AddHours(24);
            state = "ready";
            Check(await Read() == "ready" && reads == afterBlock + 2 && extracts == beforeProbe + 2 &&
                store.Read() is { BrowserOnly: false, BrowserUntil: null }, "A successful expiry probe restores normal native reads");
            state = "browser";
            Check(await Read() == "browser", "A later block opens the browser");
            session.Clear();
            state = "ready";
            Check(await Read() == "ready" && extracts == beforeProbe + 3, "Signing in clears the fallback and takes the new credential");
            store.Save(new() { BrowserOnly = true });
            Check(await Read() == "ready" && extracts == beforeProbe + 4, "A legacy marker without a deadline retries on the next read");

            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var late = session.ReadAsync(_ => Task.FromResult<AccountProfileCredential?>(null), async (profile, save, token) =>
            {
                started.SetResult();
                await release.Task;
                save();
                return new NativeAccountStep { State = "ready" };
            }, _ => Task.FromResult("browser"), reply => reply == "browser", reply => reply == "signedOut", step => step.State, CancellationToken.None);
            await started.Task;
            session.Clear(); release.SetResult();
            try { await late; throw new InvalidOperationException("A disconnected read published"); }
            catch (OperationCanceledException) { }
            Check(store.Read() == null, "A late response cannot restore a disconnected credential");
            await CheckBrowserReplies(root, "deepseek", new DeepSeekWebReply("ok", ["10"], []),
                new DeepSeekWebReply("signedOut"), new DeepSeekWebReply("offline"), reply => reply.State == "ok", reply => reply.State == "signedOut");
            await CheckBrowserReplies(root, "workbuddy", new HarnessAccountReply("ready", new(75, 100, 0, null, null, null)),
                new HarnessAccountReply("signIn"), new HarnessAccountReply("unavailable"), reply => reply.State == "ready", reply => reply.State == "signIn");
            await Rotation(root);
            await RejectedRotations(root);
            await MissingUserAgent();
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
    }

    private static async Task CheckBrowserReplies<T>(string root, string provider, T success, T signedOut, T failure,
        Func<T, bool> browserSucceeded, Func<T, bool> browserSignedOut) where T : class
    {
        var store = new AccountCredentialStore(Path.Combine(root, provider), provider);
        var now = new DateTimeOffset(2026, 12, 1, 0, 0, 0, TimeSpan.Zero);
        await ConfirmUnauthorized(store, now, success, signedOut, failure, browserSucceeded, browserSignedOut);
        foreach (bool active in new[] { false, true })
        {
            var deadline = now.AddHours(active ? 8 : 24);
            foreach (var expected in new[] { success, signedOut, failure })
            {
                store.Save(active ? new() { BrowserOnly = true, BrowserUntil = deadline } : new() { Token = "fixture-cached" });
                var session = new NativeAccountSession(store, () => now);
                int requests = 0, browsers = 0;
                var actual = await session.ReadAsync(_ => throw new InvalidOperationException("Unexpected credential extraction"),
                    (credential, save, token) =>
                    {
                        requests++;
                        return Task.FromResult(new NativeAccountStep { State = "browser" });
                    }, _ => { browsers++; return Task.FromResult(expected); }, browserSucceeded, browserSignedOut,
                    _ => throw new InvalidOperationException("Expected a browser reply"), CancellationToken.None);
                Check(requests == (active ? 0 : 1) && browsers == 1 && ReferenceEquals(actual, expected),
                    "Browser fallback returns the original reply after one browser read");
                var saved = store.Read();
                if (ReferenceEquals(expected, signedOut))
                    Check(saved == null, "A signed-out browser reply clears the stored credential");
                else Check(saved is { BrowserOnly: true } && saved.BrowserUntil == deadline,
                    "Successful and failed browser replies keep browser mode and its deadline");
            }
        }
    }

    private static async Task ConfirmUnauthorized<T>(AccountCredentialStore store, DateTimeOffset now, T success, T signedOut, T failure,
        Func<T, bool> browserSucceeded, Func<T, bool> browserSignedOut) where T : class
    {
        foreach (bool expired in new[] { false, true })
        {
            foreach (var expected in new[] { success, signedOut, failure })
            {
                store.Save(expired ? new() { BrowserOnly = true, BrowserUntil = now } : new() { Token = "fixture-cached" });
                var session = new NativeAccountSession(store, () => now);
                int extracts = 0, requests = 0, confirmations = 0;
                var actual = await session.ReadAsync(_ =>
                {
                    extracts++;
                    return Task.FromResult<AccountProfileCredential?>(new() { Token = "fixture-extracted" });
                }, (credential, save, token) =>
                {
                    requests++;
                    Check(credential.Token == (expired || requests == 2 ? "fixture-extracted" : "fixture-cached"),
                        "The final native attempt uses the extracted credential");
                    return Task.FromResult(new NativeAccountStep { State = "unauthorized" });
                }, _ =>
                {
                    confirmations++;
                    Check(store.Read() == null, "The rejected credential is cleared before the browser confirms");
                    return Task.FromResult(expected);
                }, browserSucceeded, browserSignedOut, _ => throw new InvalidOperationException("The native rejection replaced the browser reply"),
                    CancellationToken.None);
                Check(ReferenceEquals(actual, expected) && confirmations == 1 && extracts == 1 && requests == (expired ? 1 : 2),
                    "One browser read supplies the final result on both authentication paths");
                var saved = store.Read();
                if (ReferenceEquals(expected, success))
                    Check(saved is { BrowserOnly: true, Token: null, Cookies.Length: 0 } && saved.BrowserUntil == now.AddHours(24),
                        "A confirmed browser session starts a new fallback period");
                else Check(saved == null, "Signed-out and failed browser reads leave the credential cleared");
            }
        }
    }

    private const string MeterUserAgent = "Fixture/1.0 (reader) [profile]";
    private static readonly Uri SummaryUri = new("https://www.workbuddy.cn/billing/meter/get-user-resource-summary");

    private sealed class MeterTransport(Func<HttpRequestMessage, HttpResponseMessage>? reply = null) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellation)
        {
            var uri = request.RequestUri!;
            Check(uri.Host == "www.workbuddy.cn", "The native request stays on the selected origin");
            Check(request.Headers.NonValidated.TryGetValues("User-Agent", out var agents) && agents.Count == 1 && agents.Single() == MeterUserAgent,
                "Every meter request carries the browser's exact User-Agent");
            if (reply != null) return Task.FromResult(reply(request));
            var response = new HttpResponseMessage(HttpStatusCode.OK);
            string body;
            string cookies = string.Join("; ", request.Headers.GetValues("Cookie"));
            if (uri.AbsolutePath == "/console/accounts")
            {
                Check(request.Method == HttpMethod.Get && cookies == "login=before", "Account selection sees only its own cookies");
                response.Headers.TryAddWithoutValidation("Set-Cookie", new[] { "login=after; Path=/; Secure; HttpOnly",
                    "meter=gone; Path=/billing/meter; Max-Age=0" });
                body = """{"data":{"accounts":[{"type":"personal","uid":"one"},{"enterpriseId":"fixture-team"}]}}""";
            }
            else
            {
                Check(uri.AbsolutePath == "/billing/meter/get-enterprise-user-usage" && request.Method == HttpMethod.Post &&
                    request.Headers.GetValues("X-Enterprise-Id").Single() == "fixture-team", "Core requests the selected team's bill");
                Check(cookies == "login=after", "The next request uses the new cookie and omits the deleted one");
                body = """{"code":0,"data":{"credit":25,"limitNum":100}}""";
            }
            response.Content = new StringContent(body, Encoding.UTF8, "application/json");
            return Task.FromResult(response);
        }
    }

    private static AccountProfileCredential MeterProfile()
    {
        var profile = new AccountProfileCredential { SelectedAccount = "fixture-team", UserAgent = MeterUserAgent };
        var jar = NativeAccountHttp.Jar(profile, SummaryUri);
        jar.SetCookies(SummaryUri, "login=before; Path=/; Secure; HttpOnly");
        jar.SetCookies(SummaryUri, "meter=before; Path=/billing/meter; Secure");
        profile.Cookies = jar.GetAllCookies().Cast<Cookie>().Select(AccountCookie.From).ToArray();
        return profile;
    }

    private static async Task Rotation(string root)
    {
        var store = new AccountCredentialStore(Path.Combine(root, "cn"), "workbuddy");
        var profile = MeterProfile();
        var result = await NativeAccountHttp.ReadAsync(ProviderWebDefinition.WorkBuddy(true), profile, () => store.Save(profile),
            CancellationToken.None, () => new MeterTransport());
        Check(result.Credits?.GetProperty("remaining").GetDouble() == 75, "The Swift bridge returns the enterprise reading");

        var restored = store.Read() ?? throw new InvalidOperationException("The encrypted jar is missing");
        var cookies = NativeAccountHttp.Jar(restored, SummaryUri).GetCookies(SummaryUri);
        Check(restored.UserAgent == MeterUserAgent && restored.SelectedAccount == "fixture-team" &&
            cookies["login"] is { Value: "after", HttpOnly: true, Secure: true } && cookies["meter"] == null,
            "Rotations and deletions survive restart with their scope");
        Check(NativeAccountHttp.Jar(restored, SummaryUri).GetCookieHeader(new Uri("https://www.workbuddy.ai/console/accounts")) == "",
            "China cookies stay on the China origin");
        Check(new AccountCredentialStore(Path.Combine(root, "ai"), "workbuddy-ai").Read() == null, "Editions have separate storage");
        var fallback = new NativeAccountSession(store);
        DateTimeOffset expiry = DateTimeOffset.UtcNow.AddHours(8);
        restored.BrowserOnly = true;
        restored.BrowserUntil = expiry;
        store.Save(restored);
        var pending = fallback.BrowserCookieUpdate() ?? throw new InvalidOperationException("Missing pending cookie rotation");
        fallback.BrowserCookiesUpdated(pending);
        Check(store.Read() is { BrowserOnly: true, Rotated: false, Cookies.Length: 0 } marker && marker.BrowserUntil == expiry,
            "Consuming a rotated jar drops its cookies and preserves the browser deadline");
        // Restart at the deadline after a browser read was interrupted before it restored the jar.
        store.Save(restored);
        var restarted = new NativeAccountSession(store, () => expiry);
        string probed = await restarted.ReadAsync(_ =>
        {
            var update = restarted.BrowserCookieUpdate() ?? throw new InvalidOperationException("Expiry discarded an outstanding rotation");
            Check(update.Cookies.Single().Value == "after", "Extraction can restore the last rotated cookie before reading the profile");
            restarted.BrowserCookiesUpdated(update);
            return Task.FromResult<AccountProfileCredential?>(new()
                { Cookies = update.Cookies, SelectedAccount = update.SelectedAccount, UserAgent = update.UserAgent });
        }, (value, save, token) => Task.FromResult(new NativeAccountStep { State = "ready" }),
            _ => throw new InvalidOperationException("The expired marker skipped the probe"), reply => reply == "ready",
            reply => reply == "signedOut", step => step.State, CancellationToken.None);
        Check(probed == "ready" && store.Read() is { BrowserOnly: false, BrowserUntil: null }, "The fresh binding replaces the expired marker");
        store.Clear();
        Check(store.Read() == null, "Disconnect removes both cookies and the selected account");
    }

    private static async Task RejectedRotations(string root)
    {
        var store = new AccountCredentialStore(Path.Combine(root, "rejected"), "workbuddy");
        foreach (var (status, type, challenge, expected) in new (int, string, bool, string)[]
        {
            (302, "application/json", false, "browser"), (401, "application/json", false, "unauthorized"),
            (403, "application/json", false, "browser"), (408, "application/json", false, "offline"),
            (429, "application/json", false, "offline"), (503, "application/json", false, "offline"),
            (200, "text/html", false, "offline"), (200, "application/json", true, "browser")
        })
        {
            var profile = MeterProfile();
            store.Save(profile);
            int saves = 0;
            var result = await NativeAccountHttp.ReadAsync(ProviderWebDefinition.WorkBuddy(true), profile,
                () => { saves++; store.Save(profile); }, CancellationToken.None, () => new MeterTransport(request =>
            {
                // An accounts timeout or wrong content type can still lead to a summary request.
                string header = string.Join("; ", request.Headers.GetValues("Cookie"));
                Check(header.Contains("login=before") && (request.Method == HttpMethod.Get || header.Contains("meter=before")),
                    "A retry still sends the original cookies");
                var response = new HttpResponseMessage((HttpStatusCode)status) { Content = new StringContent("{}", Encoding.UTF8, type) };
                response.Headers.TryAddWithoutValidation("Set-Cookie", new[] { status == 401 ? "login=; Path=/; Max-Age=0" : "login=prelogin; Path=/",
                    "meter=; Path=/billing/meter; Max-Age=0" });
                if (status == 302) response.Headers.Location = new Uri("/login", UriKind.Relative);
                if (challenge) response.Headers.Add("cf-mitigated", "challenge");
                return response;
            }));
            Check(result.State == expected && saves == 0 && !profile.Rotated, $"HTTP {status} must leave the credential alone");
            var restored = store.Read() ?? throw new InvalidOperationException("Missing original credential");
            var cookies = NativeAccountHttp.Jar(restored, SummaryUri).GetCookies(SummaryUri);
            Check(!restored.Rotated && cookies.Count == 2 && cookies["login"] is { Value: "before", HttpOnly: true, Secure: true } &&
                cookies["meter"] is { Value: "before", Path: "/billing/meter", Secure: true }, "Rejection preserves both stored cookies");
            restored.BrowserOnly = true;
            store.Save(restored);
            Check(new NativeAccountSession(store).BrowserCookieUpdate() == null, "A rejected reply leaves nothing to restore in the browser");
        }
    }

    private static async Task MissingUserAgent()
    {
        var profile = MeterProfile();
        profile.UserAgent = null;
        var result = await NativeAccountHttp.ReadAsync(ProviderWebDefinition.WorkBuddy(true), profile,
            () => throw new InvalidOperationException("A missing User-Agent caused a save"), CancellationToken.None,
            () => throw new InvalidOperationException("A missing User-Agent reached the transport"));
        Check(result.State == "browser", "A profile without a User-Agent returns to the browser");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
