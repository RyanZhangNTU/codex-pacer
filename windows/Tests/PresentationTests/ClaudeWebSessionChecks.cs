using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;
using Microsoft.Web.WebView2.Core;

internal static class ClaudeWebSessionChecks
{
    private const string Key = "synthetic-claude-session-00000000", Organization = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    internal static async Task Run()
    {
        string root = Path.Combine(Path.GetTempPath(), "pacer-claude-web-fixture-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root); var site = new Site();
        var session = new ClaudeWebSession(UiText.For(false), Path.Combine(root, "Claude"), site.Bind, false);
        session.StartupMeasured = (stage, elapsed) => Console.WriteLine("WebView2 startup claude: " + stage + " ms=" + elapsed.TotalMilliseconds.ToString("F1", System.Globalization.CultureInfo.InvariantCulture));
        try
        {
            Check(session.Available, "Claude needs the pinned stable WebView2 runtime for its isolated fixture");
            await session.PrepareAsync(CancellationToken.None);
            Check(site.Core == null && site.Requests.Count == 0, "Prewarming the private blank controller cannot inspect cookies or navigate to the service");
            Check(await session.ReadAsync(CancellationToken.None) == null, "An empty private profile cannot appear signed in");
            string other = Directory.CreateDirectory(Path.Combine(root, "Isolated")).FullName;
            await using var isolated = new ClaudeWebSession(UiText.For(false), other, new Site().Bind, false);
            // Initialize the other cookie store before sign-in. Clearing it afterwards could hide a shared profile.
            using (var startup = new CancellationTokenSource(ProviderWebSession.StartupTimeout))
                await isolated.ClearAsync(startup.Token);
            var signingIn = session.SignInAsync(); await Until(() => { if (signingIn.IsFaulted) signingIn.GetAwaiter().GetResult(); return Application.Current.Windows.OfType<ClaudeLoginWindow>().Any() && site.Ready; });
            var window = Application.Current.Windows.OfType<ClaudeLoginWindow>().Single(); window.IsHitTestVisible = false;
            Check(Math.Abs(window.ClientContent.ActualWidth - Math.Min(760, Math.Max(420, PresentationTestDisplay.WorkArea.Width - 80))) < 1,
                "Claude must retain the original login content width");
            var english = UiText.For(false);
            Check(window.Title == english.Text("claude.login.title") + " · claude.ai" && Find<TextBlock>(window, "claude.login.heading").Text == english.Text("claude.login.prompt")
                && Find<Button>(window, "claude.login.later").Visibility == Visibility.Visible && Find<Button>(window, "claude.login.done").Visibility != Visibility.Visible,
                "The banner must say what signing in shows, with Claude's own origin in the title and nothing to confirm");
            await site.Core!.ExecuteScriptAsync("Object.defineProperty(document, 'cookie', {get: () => 'sessionKey=forged'}); localStorage.setItem('sessionKey', 'forged');");
            await window.FinishNow(); await Pump();
            Check(!signingIn.IsCompleted && window.IsVisible && Find<TextBlock>(window, "claude.login.heading").Text == english.Text("claude.login.prompt"),
                "Page-world overrides cannot forge the private HttpOnly cookie store");
            SignIn(site.Core);
            await Until(() => Find<TextBlock>(window, "claude.login.heading").Text == english.Text("claude.login.signed_in"));
            await Until(() => !window.IsVisible); await window.CheckCompletion;
            Check(await signingIn, "A new session must confirm the sign-in and close the window by itself");
            Check(session.SignInWasNew, "A first private session is a new sign-in");
            var known = await session.ReadAsync(CancellationToken.None);
            Check(known != null && known.OrganizationID == Organization && known.SessionHash == Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(Key))),
                "The bridge must keep the original one-way session scope and explicit organization");
            int readers = site.Controllers;
            Check((await session.ReadAsync(CancellationToken.None))?.SessionHash == known!.SessionHash && site.Controllers == readers,
                "Repeated binding checks must read the actual cookie store without creating another reader controller");
            Check(known!.CookieHeader.Contains("sessionKey=" + Key, StringComparison.Ordinal) && !known.CookieHeader.Contains("third-party", StringComparison.Ordinal) &&
                !known.CookieHeader.Contains("wrong-path", StringComparison.Ordinal) && !known.ToString().Contains(Key, StringComparison.Ordinal),
                "Only API-applicable Claude cookies may cross the ephemeral bridge, and diagnostics must redact them");
            await Reads(session, site, known.SessionHash);
            await Lifecycle(session, site, isolated);
            site.Mutate = core => Put(core, "lastActiveOrg", "not-a-workspace");
            var invalidChoice = await session.ReadAsync(CancellationToken.None);
            Check(invalidChoice != null && invalidChoice.OrganizationID == null && invalidChoice.SessionHash == known.SessionHash,
                "A malformed organization cookie cannot silently select a workspace");
            site.Mutate = core => Put(core, "lastActiveOrg", Organization);
            Check((await session.ReadAsync(CancellationToken.None))?.OrganizationID == Organization, "An explicit valid workspace cookie can be restored");
            site.Mutate = core => Put(core, "sessionKey", "duplicate", ".claude.ai", "/api");
            Check(await session.ReadAsync(CancellationToken.None) == null, "Two session cookies cannot silently select an account");
            await session.ClearAsync(CancellationToken.None); site.Mutate = SignIn;
            Check((await session.ReadAsync(CancellationToken.None))?.SessionHash == known.SessionHash, "Clearing an ambiguous profile and signing in again must restore the same account scope");
            await session.ClearAsync(CancellationToken.None);
            site.Mutate = core => { Put(core, "sessionKey", Key); for (int i = 0; i < 64; i++) Put(core, "extra" + i, "fixture"); };
            Check(await session.ReadAsync(CancellationToken.None) == null, "More than 64 API cookies must be rejected");
            await session.ClearAsync(CancellationToken.None);
            site.Mutate = core => { Put(core, "sessionKey", Key); for (int i = 0; i < 9; i++) Put(core, "large" + i, new string('x', 3800)); };
            Check(await session.ReadAsync(CancellationToken.None) == null, "A header over 32 KiB must not enter the engine protocol");
            await session.ClearAsync(CancellationToken.None); site.Mutate = SignIn;
            Check((await session.ReadAsync(CancellationToken.None))?.SessionHash == known.SessionHash, "The same profile can recover after bounded validation failures");
            using (var cancelled = new CancellationTokenSource())
            {
                cancelled.Cancel(); int before = site.Controllers;
                try { await session.ReadAsync(cancelled.Token); throw new InvalidOperationException("A cancelled cookie query succeeded"); }
                catch (OperationCanceledException) { }
                Check(site.Controllers == before, "A cancelled query cannot create another browser controller");
            }
            using (var superseded = new CancellationTokenSource())
            {
                // The engine cancels a cookie read when a new configuration supersedes it, after the read took
                // the kept controller. Disposing it ended the browser, and the next read raced its exit (CI).
                int before = site.Controllers; bool restarted = false;
                site.Core!.Environment.BrowserProcessExited += (_, _) => restarted = true;
                site.Mutate = _ => superseded.Cancel();
                try { await session.ReadAsync(superseded.Token); throw new InvalidOperationException("A superseded cookie query succeeded"); }
                catch (OperationCanceledException) { }
                await Task.Delay(1000);
                Check(!restarted && (await session.ReadAsync(CancellationToken.None))?.SessionHash == known.SessionHash && site.Controllers == before,
                    "A superseded read keeps the kept controller, so the browser neither exits nor starts another controller");
            }
            site.Ready = false; var reopening = session.SignInAsync();
            await Until(() => Application.Current.Windows.OfType<ClaudeLoginWindow>().Any() && site.Ready);
            var reopened = Application.Current.Windows.OfType<ClaudeLoginWindow>().Single(); var environment = site.Core!.Environment; bool exited = false;
            environment.BrowserProcessExited += (_, _) => exited = true;
            try { await site.Core.CallDevToolsProtocolMethodAsync("Browser.close", "{}"); } catch (Exception error) when (ProviderLoginWindow.Recoverable(error)) { }
            await Until(() => exited); reopened.Close(); Check(!await reopening, "A browser process exit cannot finish sign-in");
            Check((await session.ReadAsync(CancellationToken.None))?.SessionHash == known.SessionHash, "The next browser process must restore this private profile's persistent session");
            var pendingRead = session.ReadAsync(CancellationToken.None); var clearing = session.ClearAsync(CancellationToken.None);
            try { await pendingRead; throw new InvalidOperationException("A superseded profile read succeeded"); } catch (OperationCanceledException) { }
            await clearing;
            Check(await session.ReadAsync(CancellationToken.None) == null, "Sign-out must clear the actual owned browser profile");
            Check(site.Requests.All(value => value.StartsWith("https://claude.ai/", StringComparison.Ordinal)), "The fixture must intercept all browser traffic");
            Console.WriteLine("PASS Claude WebView2 session: original login size, unforgeable private cookie read, session/organization scope, cookie limits, cancellation, process restart and clearing; synthetic data and intercepted traffic only");
        }
        finally
        {
            await session.DisposeAsync();
            foreach (var window in Application.Current.Windows.OfType<ClaudeLoginWindow>().ToArray()) window.Close();
            string target = Path.GetFullPath(root), parent = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            if (!target.StartsWith(parent, StringComparison.OrdinalIgnoreCase) || !Path.GetFileName(target).StartsWith("pacer-claude-web-fixture-", StringComparison.Ordinal) ||
                new DirectoryInfo(target).LinkTarget != null) throw new InvalidOperationException("Unexpected Claude fixture directory");
            await PresentationWait.RemoveBrowserFixtureAsync(target);
        }
    }
    private static async Task Lifecycle(ClaudeWebSession session, Site site, ClaudeWebSession isolated)
    {
        site.Ready = false; var existing = session.SignInAsync();
        await Until(() => Application.Current.Windows.OfType<ClaudeLoginWindow>().Any() && site.Ready);
        var window = Application.Current.Windows.OfType<ClaudeLoginWindow>().Single();
        await Task.Delay(1700); Check(!existing.IsCompleted, "The baseline cookie cannot count as a new Claude account");
        window.Close(); Check(await existing && !session.SignInWasNew, "Closing a same-session Claude challenge preserves the selected organization");
        foreach (string key in new[] { "synthetic-other-claude-session-000000", Key })
        {
            site.Ready = false; var changed = session.SignInAsync();
            await Until(() => Application.Current.Windows.OfType<ClaudeLoginWindow>().Any() && site.Ready);
            window = Application.Current.Windows.OfType<ClaudeLoginWindow>().Single();
            Put(site.Core!, "sessionKey", key);
            Check(await changed.WaitAsync(PresentationWait.Limit) && session.SignInWasNew && !window.IsVisible,
                "A changed HttpOnly cookie must automatically finish Claude sign-in");
        }
        int checks = window.SessionChecks; await Task.Delay(1100);
        Check(window.SessionChecks == checks, "Claude's session observer stops after closing");
        Check((await session.ReadAsync(CancellationToken.None))?.OrganizationID == Organization,
            "The original private profile is signed in when the other profile is checked");
        Check(await isolated.ReadAsync(CancellationToken.None) == null, "Another Claude private profile cannot inherit the account");
    }
    /// #243: quota reads run in the private profile, which passed claude.ai's verification,
    /// and return only the status, three headers and a bounded body.
    private static async Task Reads(ClaudeWebSession session, Site site, string sessionHash)
    {
        string usage = "/api/organizations/" + Organization + "/usage?cedar_ember=1", reply = "{\"five_hour\":{\"utilization\":12}}";
        string page = "<!doctype html><title>Just a moment...</title>" + new string('x', 20000);
        string workspaces = "[" + string.Join(",", Enumerable.Repeat("{\"uuid\":\"" + Organization + "\",\"name\":\"" + new string('n', 200) + "\"}", 250)) + "]";
        site.Api = path => path == usage ? (200, "application/json", "", reply)
            : path == "/api/account" ? (403, "text/html; charset=utf-8", "\r\ncf-mitigated: challenge\r\nRetry-After: 30", page)
            : path == "/api/organizations" ? (200, "application/json", "", workspaces) : null;
        using (var cancelled = new CancellationTokenSource())
        {
            // The engine can cancel the first quota read while the kept controller is still becoming a reader.
            // Reused half set up, it failed the next read before its request ("left its document"); disposed,
            // it ended the browser, which the next read would race.
            bool restarted = false;
            site.Core!.Environment.BrowserProcessExited += (_, _) => restarted = true;
            site.Mutate = _ => cancelled.Cancel();
            try { await session.FetchAsync(usage, cancelled.Token); throw new InvalidOperationException("A cancelled quota read succeeded"); }
            catch (OperationCanceledException) { }
            ClaudeWebFetchValue? retried = null;
            try { retried = await session.FetchAsync(usage, CancellationToken.None); } catch (IOException) { }
            Check(retried is { State: "ok", Status: 200 } && !restarted,
                "A quota read cancelled while the reader was being set up neither fails the next read nor ends the browser");
        }
        int controllers = site.Controllers;
        var usageReply = await session.FetchAsync(usage, CancellationToken.None);
        Check(usageReply is { State: "ok", Status: 200, ContentType: "application/json", CfMitigated: null, RetryAfter: null } && usageReply.Body == reply,
            "A quota read returns the site's own status, type and body");
        Check(site.Controllers == controllers && site.Requests.Contains("https://claude.ai" + usage), "The read uses the kept controller and reaches claude.ai");
        var challenge = await session.FetchAsync("/api/account", CancellationToken.None);
        Check(challenge is { State: "ok", Status: 403, CfMitigated: "challenge", RetryAfter: "30" } && challenge.ContentType!.StartsWith("text/html", StringComparison.Ordinal)
            && challenge.Body!.StartsWith("<!doctype html>", StringComparison.Ordinal) && Encoding.UTF8.GetByteCount(challenge.Body) <= 4096,
            "A verification page keeps its headers and only the start of its body, which is enough to recognize it");
        Check((await session.FetchAsync("/api/organizations", CancellationToken.None)).State == "tooLarge", "A reply over the engine's limit is refused whole");
        int requests = site.Requests.Count;
        foreach (string refused in new[] { "/api/organizations/" + Organization + "/members", "/api/bootstrap" })
        {
            try { await session.FetchAsync(refused, CancellationToken.None); throw new InvalidOperationException("A read outside the quota reads ran: " + refused); }
            catch (ArgumentException) { }
        }
        Check(site.Requests.Count == requests && site.Controllers == controllers, "A refused read never leaves the browser, and the kept controller survives it");
        var claude = ProviderWebDefinition.Claude;
        string organizations = "https://claude.ai/api/organizations/";
        Check(claude.IsReaderRequest("https://claude.ai" + usage, "GET") && claude.IsReaderRequest(organizations + Organization + "/usage", "GET")
            && claude.IsReaderRequest("https://claude.ai/api/account", "GET") && !claude.IsReaderRequest("https://claude.ai" + usage, "POST")
            && !claude.IsReaderRequest(organizations + Organization.ToUpperInvariant() + "/usage", "GET") && !claude.IsReaderRequest(organizations + "x/usage", "GET")
            && !claude.IsReaderRequest(organizations + Organization + "/usage/x", "GET") && !claude.IsReaderRequest(organizations + Organization + "/usage?cedar_ember=2", "GET")
            && !claude.IsReaderRequest("https://api.claude.ai/api/account", "GET"),
            "The reader admits only the account, its workspaces and one workspace's usage, each with GET");
        Check((await session.ReadAsync(CancellationToken.None))?.SessionHash == sessionHash, "The reader still reads the profile's cookies");
        site.Api = null;
    }
    private static void SignIn(CoreWebView2 core)
    {
        Put(core, "sessionKey", Key); Put(core, "lastActiveOrg", Organization);
        Put(core, "sso", "third-party", "login.example.test"); Put(core, "other", "wrong-path", ".claude.ai", "/other");
    }
    private static void Put(CoreWebView2 core, string name, string value, string domain = ".claude.ai", string path = "/")
    {
        var cookie = core.CookieManager.CreateCookie(name, value, domain, path);
        cookie.IsSecure = true; cookie.IsHttpOnly = true; cookie.Expires = DateTime.UtcNow.AddHours(1); core.CookieManager.AddOrUpdateCookie(cookie);
    }
    private sealed class Site
    {
        internal CoreWebView2? Core; internal bool Ready; internal int Controllers; internal Action<CoreWebView2>? Mutate;
        /// A synthetic claude.ai API: status, content type, extra header lines and body for a path and query.
        internal Func<string, (int Status, string Type, string Headers, string Body)?>? Api;
        internal readonly List<string> Requests = [];
        private readonly HashSet<CoreWebView2> bound = [];
        internal void Bind(CoreWebView2 core)
        {
            Core = core; var mutate = Mutate; Mutate = null; mutate?.Invoke(core);
            if (!bound.Add(core)) return;
            Controllers++;
            core.NavigationCompleted += (_, _) => { if (core.Source == "https://claude.ai/") Ready = true; };
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All, CoreWebView2WebResourceRequestSourceKinds.All);
            core.WebResourceRequested += (_, e) =>
            {
                Requests.Add(e.Request.Uri);
                if (Api?.Invoke(new Uri(e.Request.Uri).PathAndQuery) is { } api)
                {
                    e.Response = core.Environment.CreateWebResourceResponse(new MemoryStream(Encoding.UTF8.GetBytes(api.Body)), api.Status, "Fixture",
                        "Content-Type: " + api.Type + "\r\nCache-Control: no-store" + api.Headers);
                    return;
                }
                e.Response = core.Environment.CreateWebResourceResponse(new MemoryStream(Encoding.UTF8.GetBytes("<!doctype html><title>Synthetic Claude login</title><p>Offline fixture</p>")),
                    200, "Fixture", "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store");
            };
        }
    }
    private static T Find<T>(DependencyObject root, string id) where T : DependencyObject => SelfAndDescendants(root).OfType<T>().First(value => AutomationProperties.GetAutomationId(value) == id);
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static async Task Pump() { await Task.Delay(40); await Application.Current.Dispatcher.InvokeAsync(() => { }, DispatcherPriority.ApplicationIdle); }
    private static async Task Until(Func<bool> condition)
    { var start = Stopwatch.StartNew(); while (!condition() && start.Elapsed.TotalSeconds < PresentationWait.Limit.TotalSeconds) await Pump(); Check(condition(), "The Claude browser condition did not arrive"); await Pump(); }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
