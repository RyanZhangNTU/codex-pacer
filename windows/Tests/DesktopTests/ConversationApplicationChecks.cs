using System;
using System.Collections.Generic;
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
        Check(await apps.OpenConversationAsync(Local("codex://threads/" + session + "?hostId=remote-ssh-discovered:dev-box", provider: "codex")) && launched[2].Family == "OpenAI.Codex_2p2nqsd0c76g0", "Codex discovered SSH links must target the registered Codex package");
        Check(await apps.OpenConversationAsync(Local("codex://threads/" + session + "?hostId=remote-ssh-codex-managed:host1", provider: "codex")) && launched[3].Family == "OpenAI.Codex_2p2nqsd0c76g0", "Codex managed SSH links must target the registered Codex package");
        int resumes = 0;
        bool terminalOpened = true;
        Task<bool> Resume(string id)
        {
            Check(id == context, "Only the prepared context may request the terminal");
            resumes++;
            return Task.FromResult(terminalOpened);
        }
        EngineNavigationPlan Codex(string suffix) => Local("codex://threads/" + session + suffix, provider: "codex");
        var discovered = Codex("?hostId=remote-ssh-discovered:dev-box");
        var managed = Codex("?hostId=remote-ssh-codex-managed:host1");
        Check(await apps.OpenConversationAsync(discovered, resumeCodexSsh: Resume) && resumes == 0,
            "Desktop success must not also open a terminal");
        succeeds = false;
        Check(await apps.OpenConversationAsync(discovered, resumeCodexSsh: Resume) && resumes == 1,
            "Desktop refusal requests one terminal for the same SSH task");
        throws = true;
        Check(await apps.OpenConversationAsync(managed, resumeCodexSsh: Resume) && resumes == 2,
            "A failed protocol activation can still resume a managed host");
        throws = false;
        installed = false;
        Check(await apps.OpenConversationAsync(managed, resumeCodexSsh: Resume) && resumes == 3,
            "Desktop may disappear between preparation and launch");
        installed = true;
        terminalOpened = false;
        Check(!await apps.OpenConversationAsync(discovered, resumeCodexSsh: Resume) && resumes == 4,
            "Two failed routes must leave the task unread");
        foreach (var rejected in new[] { Codex(""), Codex("?hostId=durable"), Codex("?hostId=remote-control:dev"),
            Codex("?hostId=remote-ssh-unknown:dev"), discovered with { Terminal = "e30=" }, Local(local) })
            Check(!await apps.OpenConversationAsync(rejected, resumeCodexSsh: Resume) && resumes == 4,
                "Only validated Codex SSH destinations can request a terminal");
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
        Check(!await apps.OpenConversationAsync(Local("codex://threads/" + session + "?hostId=remote-ssh-unknown:dev-box", provider: "codex")), "Codex must reject unknown SSH hostId prefixes");
        Check(!await apps.OpenConversationAsync(Local("codex://threads/" + session + "?hostId=remote-ssh-discovered:../bad", provider: "codex")), "Codex must reject unsafe SSH hostId values");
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
        var sshActivations = new List<string>();
        bool? sshResult = true;
        var antigravity = new WindowsConversationApplication(_ => false, openApplication: provider =>
        {
            opens++;
            return Task.FromResult(provider == "antigravity");
        }, activateAntigravitySshWindow: host =>
        {
            sshActivations.Add(host);
            return Task.FromResult(sshResult);
        });
        var appOnly = new EngineNavigationPlan(context, "antigravity", "application", null, null, null, null);
        Check(await antigravity.OpenAsync(appOnly) && WindowsConversationApplication.CanOpenApplication("antigravity") &&
            !WindowsConversationApplication.CanOpenConnectors("antigravity"), "Antigravity opens without a destination");
        foreach (var mixed in new[] { appOnly with { Url = "antigravity://chat/" + session }, appOnly with { WebUrl = web },
            appOnly with { Pid = 12 }, appOnly with { Started = 34 }, appOnly with { Terminal = "fixture" } })
            Check(!await antigravity.OpenAsync(mixed), "Antigravity accepted navigation arguments");
        Check(opens == 1 && sshActivations.Count == 0, "Only the argument-free application plan reaches the local launcher");

        Check(WindowsConversationApplication.ValidSshHost("dev-box") && WindowsConversationApplication.ValidSshHost("user@lab.example"),
            "Valid SSH host strings should be accepted");
        foreach (string? invalidHost in new[] { null, "", "-oProxyCommand=x", "bad host", "a\nb" })
            Check(!WindowsConversationApplication.ValidSshHost(invalidHost), "Invalid SSH host was accepted");
        Check(WindowsConversationApplication.SelectAntigravitySshWindow(
            new[] { (1, "Local Task"), (2, "Repo (SSH: dev-box-2)"), (3, "Repo (SSH: dev-box) extra"), (4, "Repo (SSH: DEV-BOX)"), (5, "Repo (SSH: dev-box)") },
            "dev-box") == 5, "Exact case SSH window title must outrank case-insensitive and ignore non-suffix matches");
        Check(WindowsConversationApplication.SelectAntigravitySshWindow(
            new[] { (1, "Local Task"), (2, "(SSH: dev-box)") }, "dev-box") == 2,
            "Exact '(SSH: host)' window title must match");
        Check(WindowsConversationApplication.SelectAntigravitySshWindow(
            new[] { (1, "Repo (SSH: Alice@lab)") }, "alice@lab") == null,
            "A differently cased username is a different SSH account");
        var accounts = new[] { (1, "Repo (SSH: Alice@lab)"), (2, "(SSH: alice@LAB)") };
        Check(WindowsConversationApplication.SelectAntigravitySshWindow(accounts, "alice@lab") == 2 &&
            WindowsConversationApplication.SelectAntigravitySshWindow(accounts, "Alice@lab") == 1 &&
            WindowsConversationApplication.SelectAntigravitySshWindow(accounts, "lab") == null,
            "Host case can vary only within the same explicit account");

        Check(await antigravity.OpenAsync(appOnly with { SshHost = "dev-box" }) && sshActivations.Count == 1 && sshActivations[0] == "dev-box" && opens == 1,
            "Antigravity SSH task activates matching SSH window without falling back to local launch");
        sshResult = false;
        Check(!await antigravity.OpenAsync(appOnly with { SshHost = "dev-box" }) && sshActivations.Count == 2 && opens == 1,
            "A failed SSH window activation must stay failed and not open local Antigravity");
        sshResult = null;
        Check(await antigravity.OpenAsync(appOnly with { SshHost = "dev-box" }) && sshActivations.Count == 3 && opens == 2,
            "When no matching SSH window is open, Antigravity falls back to opening the application");
        Check(!await antigravity.OpenAsync(appOnly with { SshHost = "-oProxyCommand=x" }) && sshActivations.Count == 3 && opens == 2,
            "Invalid SshHost on Antigravity plan must be rejected");
        Check(!await workBuddy.OpenAsync(Local(workBuddyURL, provider: "workbuddy") with { SshHost = "dev-box" }) &&
              !await apps.OpenConversationAsync(Local("codex://threads/" + session, provider: "codex") with { SshHost = "dev-box" }),
            "Non-Antigravity plans must reject SshHost");

        var terminals = new List<(uint, ulong)>();
        var cli = new WindowsConversationApplication(_ => false, host: (pid, started) => { terminals.Add((pid, started)); return true; },
            openApplication: _ => Task.FromResult(false));
        var terminal = new EngineNavigationPlan(context, "antigravity", "host", null, null, 12, 34);
        Check(await cli.OpenAsync(terminal) && terminals.Count == 1 && WindowsConversationApplication.IsHostPlan(terminal),
            "An Antigravity CLI task opens the terminal running agy");
        Check(!await cli.OpenAsync(terminal with { Url = "antigravity://chat/" + session }) &&
              !await cli.OpenAsync(terminal with { SshHost = "dev-box" }) && terminals.Count == 1,
            "A terminal plan carries no link or SSH host");

        int sleeps = 0, restores = 0;
        Check(WindowsConversationApplication.ActivateWindow(() => false, () => restores++, () => true, () => false, _ => sleeps++) &&
            restores == 0 && sleeps == 0, "Visible window that focuses immediately needs no restore or wait");

        int iconicTicks = 2;
        bool focused = false;
        Check(WindowsConversationApplication.ActivateWindow(() => iconicTicks > 0, () => restores++,
            () => { if (iconicTicks <= 0) focused = true; return focused; }, () => focused,
            _ => { sleeps++; iconicTicks--; }) && restores == 1 && sleeps == 2,
            "Minimized window waits for async restore before confirming activation");

        int settleTicks = 2;
        Check(WindowsConversationApplication.ActivateWindow(() => false, () => restores++,
            () => false, () => settleTicks <= 0, _ => { sleeps++; settleTicks--; }) && restores == 1 && sleeps == 4,
            "Window that becomes foreground while settling counts as activated");

        Check(!WindowsConversationApplication.ActivateWindow(() => true, () => restores++, () => false, () => false, _ => { }, restoreAttempts: 2, focusAttempts: 2, delayMs: 0),
            "Window that never restores or gains foreground fails cleanly");
        int waits = 0;
        Check(!WindowsConversationApplication.ActivateWindow(() => true, () => { }, () => true, () => true, _ => waits++, restoreAttempts: 2)
            && waits == 2, "Foreground alone cannot acknowledge a window that stays minimized");
        Check(WindowsConversationApplication.ActivateWindow(() => waits < 4, () => { }, () => false, () => true, _ => waits++, restoreAttempts: 2)
            && waits == 4, "Early foreground still waits for the last allowed restore tick");
        bool minimized = false;
        Check(!WindowsConversationApplication.ActivateWindow(() => minimized, () => { }, () => minimized = true, () => minimized,
            _ => { }, focusAttempts: 1), "A window minimized during focus must not acknowledge the task");
        WindowsConversationApplication.Register(null);
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
