using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using CodexPacer.Windows;

internal static class ConversationApplicationChecks
{
    internal static async Task Run()
    {
        string context = Guid.NewGuid().ToString("D"), session = "11111111-1111-4111-8111-111111111111";
        var launched = new List<(string Family, Uri Uri)>(); var pages = new List<Uri>(); var hosts = new List<(uint, ulong)>();
        bool succeeds = true, throws = false, installed = true;
        var apps = new WindowsDesktopApplications(_ => installed, _ => false,
            activateProtocol: (family, uri) => { launched.Add((family, uri)); if (throws) throw new COMException("Synthetic activation failure"); return Task.FromResult(succeeds); },
            activateWeb: uri => { pages.Add(uri); return Task.FromResult(true); },
            activateHost: (pid, started) => { hosts.Add((pid, started)); return true; });
        EngineNavigationPlan Local(string uri, string? web = null, string provider = "claude") => new(context, provider, "application", uri, web, null, null);
        string local = "claude://code/continue?session=local_" + session;
        Check(await apps.OpenConversationAsync(Local(local)) && launched[0].Family == "Claude_pzs8sxrjxfjjc", "Claude links must target the registered Claude package");
        Check(await apps.OpenConversationAsync(Local("codex://threads/" + session, provider: "codex")) && launched[1].Family == "OpenAI.Codex_2p2nqsd0c76g0", "Codex links must target the registered Codex package");
        succeeds = false;
        Check(!await apps.OpenConversationAsync(Local(local)) && pages.Count == 0, "A failed local open cannot fall back to an unrelated web chat");
        string cloud = "claude://code/project/chan_fixture123?thread=session_thread123", web = "https://claude.ai/code/project/chan_fixture123?thread=session_thread123";
        Check(await apps.OpenConversationAsync(Local(cloud, web)) && pages[^1].AbsoluteUri == web, "Cloud failure must fall back to the same project and thread");
        throws = true;
        Check(await apps.OpenConversationAsync(Local(cloud, web)), "A provider activation exception must still allow the matching Cloud web fallback");
        throws = false; installed = false;
        int protocols = launched.Count;
        Check(await apps.OpenConversationAsync(Local(cloud, web)) && launched.Count == protocols, "Missing Desktop may open the matching Cloud page without launching a generic handler");
        Check(!await apps.OpenConversationAsync(Local(local)), "Missing Desktop cannot manufacture a successful local conversation open");
        installed = true; int before = launched.Count, browserBefore = pages.Count;
        foreach (string invalid in new[] {
            "https://claude.ai/", "claude://elsewhere/continue?session=local_" + session,
            local + "&other=value", local + "#fragment", "claude://code:321/continue?session=local_" + session,
            "claude://code@elsewhere/continue?session=local_" + session, "claude://code/continue?session=not-a-desktop-session",
            "claude://code/project/chan_fixture123?thread=cmsg_pending_fixture", "claude://code/project/not-a-channel",
            "claude://code/project/chan_fixture123?thread=session_thread123&thread=session_other123" })
            Check(!await apps.OpenConversationAsync(Local(invalid)), "Unsafe Claude destination reached activation: " + invalid);
        Check(!await apps.OpenConversationAsync(Local(cloud, "https://claude.ai/code/project/chan_another123")), "Cloud fallback must match its exact destination");
        Check(!await apps.OpenConversationAsync(Local("codex://threads//" + session, provider: "codex")), "Codex must reject extra path segments");
        Check(!await apps.OpenConversationAsync(Local("codex://threads/" + session + "?config=anything", provider: "codex")), "Codex navigation cannot pass configuration or prompts");
        Check(launched.Count == before && pages.Count == browserBefore, "Rejected plans must not reach any OS launch callback");
        Check(await apps.OpenConversationAsync(new(context, "claude", "host", null, null, 12, 34)) && hosts.Count == 1, "An owner plan may activate its existing process instance");
        Check(!await apps.OpenConversationAsync(new(context, "claude", "host", local, null, 12, 34)), "An owner plan cannot contain an executable or URI");
        Check(!await apps.OpenConversationAsync(new(context, "claude", "host", null, null, 12, 0)), "An owner PID without its creation identity is insufficient");
        Check(!await apps.OpenConversationAsync(new(context, "claude", "demo", null, null, null, null)), "The OS launcher cannot execute a demo plan");
        var capabilities = new List<string>();
        Task<bool> ActivatePrepared(string value) { capabilities.Add(value); return Task.FromResult(false); }
        Check(!await apps.OpenConversationAsync(new(context, "codex", "host", null, null, 12, 34), ActivatePrepared) && capabilities.Count == 1 && capabilities[0] == context && hosts.Count == 1,
            "A failed prepared-host activation stays failed and cannot fall through to a live PID or provider URI");
        Check(!await apps.OpenConversationAsync(new(context, "codex", "host", local, null, 12, 34), ActivatePrepared) && capabilities.Count == 1,
            "A prepared host must reject mixed executable or URI payloads before asking the engine");
        Check(!await apps.OpenConversationAsync(new(context, "codex", "host", null, null, 12, 34, "e30="), ActivatePrepared) && capabilities.Count == 1,
            "A prepared host must reject a mixed terminal payload before asking the engine");

        // Signed handlers come from the engine's registry entry, not a list in the host.
        Check(!WindowsConversationApplication.CanOpenApplication("workbuddy"), "No module opens through a signed handler before the engine describes it");
        WindowsConversationApplication.Register([new EngineModule("workbuddy", "automatic", true, true,
            Launch: new("workbuddy-ai", "Tencent Technology (Shenzhen) Company Limited", ["WorkBuddyAI/WorkBuddyAI.exe", "../escape.exe"], "connectors"))]);
        Check(WindowsConversationApplication.CanOpenApplication("workbuddy") && WindowsConversationApplication.CanOpenConnectors("workbuddy"),
            "A registered module opens its own app and connectors");
        // The handler may point into any local folder the user installed to; its signature is checked separately.
        string[] names = ["WorkBuddyAI.exe"];
        Check(WindowsConversationApplication.LocalHandlerPath(@"D:\Tools\WorkBuddy AI 自选\WorkBuddyAI.exe", names) == @"D:\Tools\WorkBuddy AI 自选\WorkBuddyAI.exe" &&
              WindowsConversationApplication.LocalHandlerPath(@"C:\Program Files\WorkBuddyAI\workbuddyai.EXE", names) != null,
            "WorkBuddy opens from whichever local folder it was installed to");
        foreach (string refused in new[] { @"\\server\share\WorkBuddyAI.exe", "WorkBuddyAI.exe", @"C:\Apps\WorkBuddy.exe", @"C:\Apps\WorkBuddyAI.exe.bak",
            @"C:\Apps\WorkBuddyAI.exe\..\cmd.exe", "C:\\Apps\\Work\nBuddyAI.exe", @"\\?\C:\Apps\WorkBuddyAI.exe" })
            Check(WindowsConversationApplication.LocalHandlerPath(refused, names) == null, "A handler outside a local drive or naming another program was accepted: " + refused);
        var workBuddyCalls = new List<Uri>();
        var workBuddy = new WindowsConversationApplication(_ => false, signedHandler: (provider, uri) =>
        {
            Check(provider == "workbuddy", "The installed app check must stay bound to the requested provider");
            workBuddyCalls.Add(uri); return true;
        });
        string workBuddyURL = "workbuddy-ai://chat/" + session;
        Check(await workBuddy.OpenAsync(Local(workBuddyURL, provider: "workbuddy")), "A known WorkBuddy chat may open in its own app");
        foreach (string unsafeURL in new[] { workBuddyURL + "?other=value", workBuddyURL + "#fragment", workBuddyURL + "/",
            "workbuddy-ai://chat@elsewhere/" + session, "workbuddy-ai://chat/%31" + session[1..], "workbuddy://chat/" + session })
            Check(!await workBuddy.OpenAsync(Local(unsafeURL, provider: "workbuddy")), "A foreign or altered WorkBuddy route must not reach the OS");
        Check(!await workBuddy.OpenAsync(Local(workBuddyURL, "https://www.workbuddy.ai/", "workbuddy")) &&
              !await workBuddy.OpenAsync(new(context, "workbuddy", "host", null, null, 12, 34)) &&
              workBuddyCalls.Count == 1, "Only the validated conversation reaches the WorkBuddy launcher");

        WindowsConversationApplication.Register([new EngineModule("antigravity", "automatic", true, true,
            Launch: new("antigravity", "Google", ["Programs/antigravity/Antigravity.exe"], null))]);
        int opens = 0;
        var antigravity = new WindowsConversationApplication(_ => false, openApplication: provider =>
        {
            opens++;
            return Task.FromResult(provider == "antigravity");
        });
        var appOnly = new EngineNavigationPlan(context, "antigravity", "application", null, null, null, null);
        Check(await antigravity.OpenAsync(appOnly) && WindowsConversationApplication.CanOpenApplication("antigravity") &&
            !WindowsConversationApplication.CanOpenConnectors("antigravity"), "Antigravity opens without a destination");
        foreach (var mixed in new[] { appOnly with { Url = "antigravity://chat/" + session }, appOnly with { WebUrl = web },
            appOnly with { Pid = 12 }, appOnly with { Started = 34 }, appOnly with { Terminal = "fixture" } })
            Check(!await antigravity.OpenAsync(mixed), "Antigravity accepted navigation arguments");
        Check(opens == 1, "Only the argument-free application plan reaches the launcher");
        WindowsConversationApplication.Register([new("kimi-code", "automatic", true, true,
            Launch: new("kimi-code", "NOVASCENT PRIVATE LIMITED", ["Programs/Kimi Code/Kimi Code.exe"], null))]);
        int signedLaunches = 0, appLaunches = 0;
        var kimi = new WindowsConversationApplication(_ => false,
            signedHandler: (provider, uri) => ++signedLaunches == 1 && provider == "kimi-code" && uri.AbsolutePath == "/parent_1",
            openApplication: provider => Task.FromResult(++appLaunches == 1 && provider == "kimi-code"));
        var kimiPlan = appOnly with { Provider = "kimi-code" };
        Check(await kimi.OpenAsync(kimiPlan) && await kimi.OpenAsync(kimiPlan with { Url = "kimi-code://sessions/parent_1" }),
            "Kimi Code opens its signed app with or without a session");
        foreach (string invalid in new[] { "kimi-code://chat/parent_1", "kimi-code://sessions/parent_1.child", "kimi-code://sessions/a?b",
            "kimi-code://sessions/%2f", "kimi-code://sessions/a/../parent_1", "https://sessions/parent_1" })
            Check(!await kimi.OpenAsync(kimiPlan with { Url = invalid }), "Only a canonical Kimi session URL reaches the signed handler");
        Check(signedLaunches == 1 && appLaunches == 1, "Invalid destinations never launch the app");
        WindowsConversationApplication.Register([new("zcode", "automatic", true, true,
            Launch: new("zcode", "北京智谱华章科技股份有限公司", ["Programs/ZCode/ZCode.exe"], null))]);
        const string path = @"C:\Apps\ZCode.exe";
        Check(WindowsConversationApplication.RegisteredPath($"\"{path}\" -- \"%1\"", true) == path &&
            WindowsConversationApplication.RegisteredPath($"\"{path}\" \"%1\"", true) == null,
            "ZCode uses the registered URL separator");
        const string workspace = "zcode://workspace/open?path=C:%5CProject%20A%2BB";
        var withWorkspace = WindowsConversationApplication.StartInfo(path, new Uri(workspace), true);
        Check(!withWorkspace.UseShellExecute && withWorkspace.FileName == path && withWorkspace.ArgumentList is ["--", var urlArgument] &&
            urlArgument == new Uri(workspace).AbsoluteUri && WindowsConversationApplication.StartInfo(path, null, true).ArgumentList.Count == 0,
            "Only a workspace launch passes the URL after a separate -- argument");
        var zcode = new WindowsConversationApplication(_ => false, signedHandler: (provider, uri) => provider == "zcode" && uri.OriginalString == workspace,
            openApplication: provider => Task.FromResult(provider == "zcode"));
        var plan = appOnly with { Provider = "zcode" };
        Check(await zcode.OpenAsync(plan) && await zcode.OpenAsync(plan with { Url = workspace }), "ZCode opens its app or workspace");
        foreach (string invalid in new[] { "zcode://workspace/open?path=relative", "zcode://workspace/open?path=%2F%2Fserver",
            "zcode://workspace/open?path=C:/a&x=b", "zcode://workspace/open?path=C:/x%0a", "zcode://workspace/open?path=C:/x#",
            "zcode://workspace/other/../open?path=C:/x", "zcode://share/import?path=C:/x", "zcode://workspace/open?path=C:/x%zz", "zcode://workspace/open?path=C:/%FF" })
            Check(!WindowsConversationApplication.TryDestination("zcode", invalid, null, out _, out _), "Unexpected workspace URL accepted");
        Check(!await zcode.OpenAsync(plan with { Url = workspace, WebUrl = web }), "ZCode rejects a web fallback");
        const string miniMaxExe = @"C:\Programs\MiniMax Code\MiniMax Code.exe";
        WindowsConversationApplication.Register([new("minimax-code", "automatic", true, true,
            Launch: new("minimax", "NANONOBLE PTE. LTD.", ["Programs/MiniMax Code/MiniMax Code.exe"], null, ["上海稀宇科技有限公司"]))]);
        Check(WindowsConversationApplication.RegisteredPath($"\"{miniMaxExe}\" \"%1\"", false) == miniMaxExe &&
            WindowsConversationApplication.RegisteredPath($"\"{miniMaxExe}\" -- \"%1\"", false) == null, "MiniMax handler grammar");
        Check(WindowsConversationApplication.AcceptsPublisher("minimax-code", "NANONOBLE PTE. LTD.") &&
            WindowsConversationApplication.AcceptsPublisher("minimax-code", "上海稀宇科技有限公司") &&
            !WindowsConversationApplication.AcceptsPublisher("minimax-code", "MiniMax"), "MiniMax accepts its two signing identities");
        var miniMax = new WindowsConversationApplication(_ => false, openApplication: p => Task.FromResult(p == "minimax-code"));
        var miniMaxPlan = appOnly with { Provider = "minimax-code" };
        Check(await miniMax.OpenAsync(miniMaxPlan) && !await miniMax.OpenAsync(miniMaxPlan with { Workspace = @"C:\Project" }) &&
            !await miniMax.OpenAsync(miniMaxPlan with { Url = "minimax://workspace/open" }) &&
            !await miniMax.OpenAsync(miniMaxPlan with { WebUrl = web }), "MiniMax tasks activate the app without a destination");
        WindowsConversationApplication.Register([new("grok-build", "automatic", true, true,
            Launch: new("cursor", "Anysphere, Inc.", ["Programs/cursor/Cursor.exe", "cursor/Cursor.exe"], null))]);
        const string editor = @"C:\Programs\cursor\Cursor.exe";
        Check(WindowsConversationApplication.RegisteredPath($"\"{editor}\" --open-url -- \"%1\"", false, true) == editor &&
            WindowsConversationApplication.RegisteredPath($"\"{editor}\" \"%1\"", false, true) == null, "Grok Build handler grammar");
        var directory = Directory.CreateTempSubdirectory("grok 项目 & ");
        try
        {
            string folder = directory.FullName;
            string uriPath = "/" + folder.Replace('\\', '/');
            var start = WindowsConversationApplication.WorkspaceStartInfo(editor, uriPath);
            Check(!start.UseShellExecute && start.FileName == editor && start.ArgumentList is [var argument] &&
                string.Equals(argument, folder, StringComparison.OrdinalIgnoreCase), "A local workspace is one argument");
            string regular = Path.Combine(folder, "file");
            File.WriteAllText(regular, "fixture");
            foreach (string invalid in new[] { @"\\server\share", @"\\?\C:\folder", "relative", "C:relative", "cursor://chat/session",
                Path.Combine(folder, "absent"), regular })
                Check(WindowsConversationApplication.WorkspaceStartInfo(editor, invalid).ArgumentList.Count == 0, "Invalid workspace must activate only");
            var grok = new WindowsConversationApplication(_ => false, openApplication: p => Task.FromResult(p == "grok-build"),
                openWorkspace: (p, selected) => Task.FromResult(p == "grok-build" && selected == folder));
            var grokPlan = appOnly with { Provider = "grok-build" };
            Check(await grok.OpenAsync(grokPlan) && await grok.OpenAsync(grokPlan with { Workspace = folder }), "Grok Build task destinations");
            foreach (var invalid in new[] { grokPlan with { Url = "cursor://chat/" + session }, grokPlan with { WebUrl = web },
                grokPlan with { Url = new Uri(folder).AbsoluteUri }, grokPlan with { Pid = 12 }, grokPlan with { Terminal = "fixture" } })
                Check(!await grok.OpenAsync(invalid), "Unexpected Grok Build navigation plan");
        }
        finally { directory.Delete(true); }
        WindowsConversationApplication.Register(null);
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
