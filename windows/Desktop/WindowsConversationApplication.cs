using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Microsoft.Win32;

namespace CodexPacer.Windows;

/// Protocol launches target the registered provider package, rather than an
/// arbitrary default handler. Host capabilities stay inside the engine.
internal sealed class WindowsConversationApplication
{
    private readonly Func<string, bool> registered;
    private readonly Func<string, Uri, Task<bool>> protocol;
    private readonly Func<Uri, Task<bool>> web;
    private readonly Func<uint, ulong, bool> host;
    private readonly Func<string, Uri, bool> signedHandler;
    private readonly Func<string, Task<bool>> openApplication;
    private readonly Func<string, Task<bool?>> activateAntigravitySshWindow;
    /// `Executables` are the app's file names; it may be installed to any local folder.
    private sealed record RegisteredApplication(string Scheme, string Publisher, string[] Executables, string? ConnectorsPath);
    // The engine advertises launch capabilities. The desktop validates the executable before each launch.
    private static volatile IReadOnlyDictionary<string, RegisteredApplication> RegisteredApplications = new Dictionary<string, RegisteredApplication>(StringComparer.Ordinal);
    internal static void Register(IEnumerable<EngineModule>? modules)
    {
        var next = new Dictionary<string, RegisteredApplication>(StringComparer.Ordinal);
        foreach (var module in modules ?? [])
        {
            if (module.Launch is not { } launch || !DesktopPreferences.ValidProviderId(module.Provider)
                || !Regex.IsMatch(launch.Scheme, "^[a-z][a-z0-9+.-]{0,31}$") || launch.Publisher.Length is 0 or > 256) continue;
            string[] names = launch.Executables.Where(path => path.Length is > 0 and <= 260 && !Path.IsPathRooted(path) && !path.Contains(".."))
                .Select(path => Path.GetFileName(path.Replace('/', '\\'))).Where(name => name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            if (names.Length == 0) continue;
            string? connectors = launch.ConnectorsPath is { } value && Regex.IsMatch(value, "^[a-z][a-z0-9/-]{0,63}$") ? value : null;
            next[module.Provider] = new(launch.Scheme, launch.Publisher, names, connectors);
        }
        if (!next.Keys.Order().SequenceEqual(RegisteredApplications.Keys.Order()) || next.Any(pair => !RegisteredApplications.TryGetValue(pair.Key, out var known)
            || known.Scheme != pair.Value.Scheme || known.Publisher != pair.Value.Publisher || known.ConnectorsPath != pair.Value.ConnectorsPath
            || !known.Executables.SequenceEqual(pair.Value.Executables))) RegisteredApplications = next;
    }
    internal static bool CanOpenApplication(string provider) => RegisteredApplications.ContainsKey(provider);
    internal static bool CanOpenConnectors(string provider) => provider != "antigravity" && RegisteredApplications.TryGetValue(provider, out var handler) && handler.ConnectorsPath != null;

    internal static Task<bool> OpenApplicationAsync(string provider) => OpenProviderAsync(provider, null);

    internal static Task<bool> OpenProgressConnectorsAsync(string provider) => provider != "antigravity" && RegisteredApplications.TryGetValue(provider, out var handler) && handler.ConnectorsPath != null
        ? OpenProviderAsync(provider, new Uri(handler.Scheme + "://" + handler.ConnectorsPath)) : Task.FromResult(false);

    internal static Task<bool> ReopenForGuideAsync(string provider) =>
        CanOpenConnectors(provider) ? OpenProgressConnectorsAsync(provider) : OpenApplicationAsync(provider);

    private static async Task<bool> OpenProviderAsync(string provider, Uri? destination)
    {
        if (!RegisteredApplications.TryGetValue(provider, out var application) || (provider == "antigravity" && destination != null)) return false;
        try { return await Task.Run(() => ResolveApplication(provider, application) is string path && Start(path, destination)); }
        catch (Exception error) when (Recoverable(error)) { return false; }
    }

    internal enum RestartResult { Restarted, StillRunning, Failed }

    /// Closes the app and starts it at its connectors.
    ///
    /// WorkBuddy quits only from its tray menu: closing its window or the end-of-
    /// session messages (the Restart Manager's request, which waits 30 seconds
    /// and fails) only hide it in the tray. So Pacer ends its processes, which
    /// its crash recovery is built for. The card asks first while a task runs.
    internal static async Task<RestartResult> RestartForGuideAsync(string provider, IReadOnlyList<string> executables)
    {
        if (!RegisteredApplications.TryGetValue(provider, out var application)) return RestartResult.Failed;
        try
        {
            // Resolve the executable before asking its main process to exit.
            if (await Task.Run(() => ResolveApplication(provider, application)) is not string executablePath) return RestartResult.Failed;
            bool quit = await Task.Run(async () =>
            {
                string[] names = executables.Select(path => Path.GetFileNameWithoutExtension(path.Replace('/', '\\'))).Where(name => name.Length > 0)
                    .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
                var processes = names.SelectMany(Process.GetProcessesByName).ToArray();
                try
                {
                    // The earliest process is the app itself; its helpers go with it.
                    var main = processes.Where(process => Matches(process, executablePath)).Select(process => { try { return (process, started: process.StartTime); } catch (Exception error) when (Recoverable(error)) { return (process, started: DateTime.MaxValue); } })
                        .OrderBy(entry => entry.started).Select(entry => entry.process).FirstOrDefault();
                    // A child that can't be ended raises an AggregateException; the
                    // wait below then reports the app as still running.
                    try
                    {
                        if (main != null && Matches(main, executablePath))
                        {
                            if (provider != "antigravity" && application.ConnectorsPath != null) main.Kill(entireProcessTree: true);
                            else main.CloseMainWindow();
                        }
                    }
                    catch (Exception error) when (Recoverable(error) || error is NotSupportedException or AggregateException) { }
                }
                finally { foreach (var process in processes) process.Dispose(); }
                for (int wait = 0; wait < 40; wait++)
                {
                    if (!Running(names, executablePath)) return true;
                    await Task.Delay(250);
                }
                return false;
            });
            if (!quit) return RestartResult.StillRunning;
            return await ReopenForGuideAsync(provider) ? RestartResult.Restarted : RestartResult.Failed;
        }
        catch (Exception error) when (Recoverable(error)) { return RestartResult.Failed; }
    }

    internal static bool Matches(Process process, string path)
    {
        try { return string.Equals(process.MainModule?.FileName, path, StringComparison.OrdinalIgnoreCase); }
        catch (Exception error) when (Recoverable(error)) { return false; }
    }

    private static bool Running(IEnumerable<string> names, string? path)
    {
        foreach (string name in names)
        {
            var processes = Process.GetProcessesByName(name);
            try { if (processes.Any(process => path == null || Matches(process, path))) return true; }
            finally { foreach (var process in processes) process.Dispose(); }
        }
        return false;
    }

    /// Waits for the user to quit the app after it declined Pacer's request.
    internal static async Task<bool> WaitForExitAsync(string provider, IReadOnlyList<string> executables, TimeSpan timeout)
    {
        string[] names = executables.Select(path => Path.GetFileNameWithoutExtension(path.Replace('/', '\\'))).Where(name => name.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        string? path = provider == "antigravity" ? WindowsAntigravityInstallation.Resolve() : null;
        if (provider == "antigravity" && path == null) return false;
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            if (!Running(names, path)) return true;
            await Task.Delay(500);
        }
        return false;
    }

    internal WindowsConversationApplication(Func<string, bool> registered,
        Func<string, Uri, Task<bool>>? protocol = null, Func<Uri, Task<bool>>? web = null, Func<uint, ulong, bool>? host = null,
        Func<string, Uri, bool>? signedHandler = null, Func<string, Task<bool>>? openApplication = null,
        Func<string, Task<bool?>>? activateAntigravitySshWindow = null)
    {
        this.registered = registered; this.protocol = protocol ?? WindowsProtocolLauncher.OpenAsync; this.web = web ?? WindowsProtocolLauncher.OpenWebAsync;
        this.host = host ?? ((pid, started) => HostActivate.Value(pid, started) == 1);
        this.openApplication = openApplication ?? OpenApplicationAsync;
        this.activateAntigravitySshWindow = activateAntigravitySshWindow ?? ActivateAntigravitySshWindowAsync;
        this.signedHandler = signedHandler ?? ((provider, uri) => RegisteredApplications.TryGetValue(provider, out var handler) && OpenSignedHandler(handler, uri));
    }
    private static readonly Lazy<ActivateHost> HostActivate = new(() => NativeMotion.SharedExport<ActivateHost>(
        Path.Combine(AppContext.BaseDirectory, "Engine"), "pacer_host_window_activate"));
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int ActivateHost(uint pid, ulong started);

    internal async Task<bool> OpenAsync(EngineNavigationPlan plan, Func<string, Task<bool>>? resumeCodexSsh = null)
    {
        if (!Guid.TryParse(plan.Context, out _)) return false;
        try
        {
            if (plan.Provider == "opencode")
            {
                if (plan.Kind == "host") return plan.Url == null && plan.WebUrl == null && plan.Terminal == null && plan.Pid is > 0 && plan.Started is > 0 && host(plan.Pid.Value, plan.Started.Value);
                if (plan.Kind != "application" || plan.Pid != null || plan.Started != null || plan.Terminal != null) return false;
                if (!TryDestination("opencode", plan.Url, plan.WebUrl, out Uri? link, out _) || link == null) return false;
                // OpenCode Desktop registers the `opencode://session/<id>` handler; launch through Windows so it selects the app the user installed.
                return await web(link);
            }
            if (plan.Provider == "antigravity")
            {
                // A CLI task opens in the terminal running agy.
                if (plan.Kind == "host") return plan.Url == null && plan.WebUrl == null && plan.Terminal == null && plan.SshHost == null && plan.Pid is > 0 && plan.Started is > 0 && host(plan.Pid.Value, plan.Started.Value);
                if (plan.Kind != "application" || plan.Url != null || plan.WebUrl != null || plan.Pid != null ||
                    plan.Started != null || plan.Terminal != null || !CanOpenApplication(plan.Provider)) return false;
                if (plan.SshHost != null)
                {
                    if (!ValidSshHost(plan.SshHost)) return false;
                    if (await activateAntigravitySshWindow(plan.SshHost) is { } activated) return activated;
                }
                return await openApplication(plan.Provider);
            }
            if (plan.SshHost != null) return false;
            if (RegisteredApplications.ContainsKey(plan.Provider))
                return plan.Kind == "application" && plan.Pid == null && plan.Started == null && plan.Terminal == null &&
                    TryDestination(plan.Provider, plan.Url, plan.WebUrl, out var target, out _) &&
                    await Task.Run(() => signedHandler(plan.Provider, target!));
            if (plan.Provider is not ("claude" or "codex")) return false;
            if (plan.Kind == "terminal") return await WindowsSshTerminal.OpenAsync(plan);
            if (plan.Kind == "wslTerminal") return await WindowsWslTerminal.OpenAsync(plan);
            if (plan.Terminal != null) return false;
            if (plan.Kind == "host") return plan.Url == null && plan.WebUrl == null && plan.Pid is > 0 && plan.Started is > 0 && host(plan.Pid.Value, plan.Started.Value);
            if (plan.Kind != "application" || plan.Pid != null || plan.Started != null || !TryDestination(plan.Provider, plan.Url, plan.WebUrl, out Uri? uri, out Uri? fallback)) return false;
            var app = WindowsDesktopApplications.KnownApplication(plan.Provider);
            try { if (app != null && registered(app.Family) && await protocol(app.Family, uri!)) return true; }
            catch (Exception error) when (Recoverable(error)) { }
            if (plan.Provider == "codex" && resumeCodexSsh != null &&
                Uri.UnescapeDataString(uri!.Query).StartsWith("?hostId=remote-ssh-", StringComparison.Ordinal))
                return await resumeCodexSsh(plan.Context);
            return fallback != null && await web(fallback);
        }
        catch (Exception error) when (Recoverable(error)) { return false; }
    }
    internal static bool IsHostPlan(EngineNavigationPlan plan) => Guid.TryParse(plan.Context, out _) && plan.Provider is "claude" or "codex" or "antigravity"
        && plan.Kind == "host" && plan.Url == null && plan.WebUrl == null && plan.Terminal == null && plan.SshHost == null && plan.Pid is > 0 && plan.Started is > 0;
    internal static bool ValidSshHost(string? value) =>
        value is { Length: > 0 and <= 255 } && !value.StartsWith('-') && !value.Any(c => char.IsControl(c) || char.IsWhiteSpace(c));
    internal static T? SelectAntigravitySshWindow<T>(IEnumerable<(T Handle, string Title)> windows, string sshHost) where T : struct
    {
        const string marker = "(SSH: ";
        int hostStart = sshHost.IndexOf('@') + 1;
        T? fallback = null;
        foreach (var (handle, title) in windows)
        {
            int start = title.Length - marker.Length - sshHost.Length - 1;
            if (start < 0 || (start > 0 && title[start - 1] != ' ') || !title.EndsWith(')') ||
                !title.AsSpan(start).StartsWith(marker, StringComparison.Ordinal)) continue;
            var destination = title.AsSpan(start + marker.Length, sshHost.Length);
            if (destination.SequenceEqual(sshHost)) return handle;
            // SSH account names can be case-sensitive. Only fold the host part.
            if (fallback == null && destination[..hostStart].SequenceEqual(sshHost.AsSpan(0, hostStart)) &&
                destination[hostStart..].Equals(sshHost.AsSpan(hostStart), StringComparison.OrdinalIgnoreCase)) fallback = handle;
        }
        return fallback;
    }
    private readonly record struct SshWindowCandidate(IntPtr Handle, uint Pid);
    private static Task<bool?> ActivateAntigravitySshWindowAsync(string sshHost) => Task.Run<bool?>(() =>
    {
        if (WindowsAntigravityInstallation.Resolve() is not string executablePath) return null;
        string processName = Path.GetFileNameWithoutExtension(executablePath);
        if (string.IsNullOrEmpty(processName)) return null;
        var pids = new HashSet<uint>();
        var processes = Process.GetProcessesByName(processName);
        try
        {
            foreach (var process in processes)
                if (Matches(process, executablePath)) pids.Add((uint)process.Id);
        }
        finally { foreach (var process in processes) process.Dispose(); }
        if (pids.Count == 0) return null;

        var candidates = new List<(SshWindowCandidate Window, string Title)>();
        var className = new System.Text.StringBuilder(64);
        EnumWindows((hwnd, _) =>
        {
            GetWindowThreadProcessId(hwnd, out uint pid);
            if (!pids.Contains(pid) || !IsWindowVisible(hwnd) || GetWindow(hwnd, GwOwner) != IntPtr.Zero) return true;
            className.Clear();
            GetClassName(hwnd, className, className.Capacity);
            if (className.ToString() == "Intermediate D3D Window") return true;
            int length = GetWindowTextLength(hwnd);
            if (length <= 0) return true;
            var title = new System.Text.StringBuilder(Math.Min(length, 2048) + 1);
            if (GetWindowText(hwnd, title, title.Capacity) > 0)
                candidates.Add((new SshWindowCandidate(hwnd, pid), title.ToString()));
            return true;
        }, IntPtr.Zero);
        if (SelectAntigravitySshWindow(candidates, sshHost) is not { } match) return null;
        AllowSetForegroundWindow(match.Pid);
        return ActivateWindow(
            () => IsIconic(match.Handle),
            () => _ = ShowWindowAsync(match.Handle, SwRestore),
            () => SetForegroundWindow(match.Handle),
            () => GetForegroundWindow() == match.Handle,
            System.Threading.Thread.Sleep);
    });
    internal static bool ActivateWindow(Func<bool> isIconic, Action restore, Func<bool> setForeground, Func<bool> isForeground,
        Action<int> sleep, int restoreAttempts = 20, int focusAttempts = 10, int delayMs = 15)
    {
        if (isIconic())
        {
            restore();
            for (int attempt = 0; attempt < restoreAttempts && isIconic(); attempt++)
                sleep(delayMs);
            if (isIconic()) return false;
        }
        for (int attempt = 0; attempt <= focusAttempts; attempt++)
        {
            if (attempt > 0) sleep(delayMs);
            if ((isForeground() || setForeground()) && !isIconic()) return true;
        }
        return false;
    }
    private const uint GwOwner = 4;
    private const int SwRestore = 9;
    private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, System.Text.StringBuilder className, int maxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextLength(IntPtr hwnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, System.Text.StringBuilder text, int maxCount);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool AllowSetForegroundWindow(uint processId);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool ShowWindowAsync(IntPtr hwnd, int command);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    internal static bool TryDestination(string provider, string? value, string? fallbackValue, out Uri? uri, out Uri? fallback)
    {
        uri = null; fallback = null;
        if (value == null || value.Length > 2048 || !Uri.TryCreate(value, UriKind.Absolute, out var candidate) ||
            !string.IsNullOrEmpty(candidate.UserInfo) || candidate.Port != -1 || !string.IsNullOrEmpty(candidate.Fragment)) return false;
        string? key = null, argument = null;
        if (candidate.Query.Length > 0)
        {
            var pair = candidate.Query[1..].Split('=');
            if (pair.Length != 2 || pair[0].Length == 0 || pair[1].Contains('&')) return false;
            key = pair[0]; argument = Uri.UnescapeDataString(pair[1]);
            if (argument.Length > 256) return false;
        }
        if (provider == "codex")
        {
            if (candidate.Scheme != "codex" || candidate.Host != "threads" || !candidate.AbsolutePath.StartsWith("/", StringComparison.Ordinal) || !Guid.TryParseExact(candidate.AbsolutePath[1..], "D", out _) ||
                (key != null && (key != "hostId" || !Regex.IsMatch(argument!, @"\A(?:durable|remote-(?:ssh-(?:discovered|codex-managed):[A-Za-z0-9][A-Za-z0-9._-]{0,128}|control:[A-Za-z0-9_-]{1,128}))\z"))) || fallbackValue != null) return false;
        }
        else if (provider == "claude")
        {
            if (candidate.Scheme != "claude" || candidate.Host != "code") return false;
            if (candidate.AbsolutePath == "/continue")
            {
                if (key != "session" || argument?.StartsWith("local_", StringComparison.Ordinal) != true ||
                    !Guid.TryParseExact(argument[6..], "D", out _) || fallbackValue != null) return false;
            }
            else
            {
                if (!Regex.IsMatch(Uri.UnescapeDataString(candidate.AbsolutePath), @"\A/project/chan_\w{6,120}\z", RegexOptions.CultureInvariant) ||
                    (key != null && (key != "thread" || !Regex.IsMatch(argument!, @"\A(?:cmsg|session|ses|cse)_\w{6,120}\z", RegexOptions.CultureInvariant) || argument!.StartsWith("cmsg_pending_", StringComparison.Ordinal)))) return false;
                if (fallbackValue != null)
                {
                    var expected = new Uri("https://claude.ai/code" + candidate.AbsolutePath + candidate.Query);
                    if (!Uri.TryCreate(fallbackValue, UriKind.Absolute, out fallback) || fallback.AbsoluteUri != expected.AbsoluteUri) return false;
                }
            }
        }
        else if (provider == "opencode")
        {
            if (candidate.Scheme != "opencode" || candidate.Host != "session" || candidate.Query.Length != 0 || fallbackValue != null) return false;
            string id = Uri.UnescapeDataString(candidate.AbsolutePath);
            if (!Regex.IsMatch(id, @"\A/ses[A-Za-z0-9._-]{1,255}\z", RegexOptions.CultureInvariant) || id.Contains("..", StringComparison.Ordinal)) return false;
        }
        else if (provider != "antigravity" && RegisteredApplications.TryGetValue(provider, out var application))
        {
            if (candidate.Scheme != application.Scheme || candidate.Host != "chat" || candidate.Query.Length != 0 ||
                fallbackValue != null || candidate.AbsolutePath.Length != 37 ||
                !Guid.TryParseExact(candidate.AbsolutePath[1..], "D", out var session) ||
                value != application.Scheme + "://chat/" + session.ToString("D")) return false;
        }
        else return false;
        uri = candidate; return true;
    }

    private static string? ResolveApplication(string provider, RegisteredApplication application) =>
        provider == "antigravity" ? WindowsAntigravityInstallation.Resolve() : ResolveSignedHandler(application);

    private static bool OpenSignedHandler(RegisteredApplication application, Uri? uri)
    {
        return ResolveSignedHandler(application) is string path && Start(path, uri);
    }

    private static bool Start(string path, Uri? uri)
    {
        var start = new ProcessStartInfo(path) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(path)! };
        if (uri != null) start.ArgumentList.Add(uri.AbsoluteUri);
        using var process = Process.Start(start);
        return process != null;
    }
    /// The app Pacer may start: the registered handler, exactly `"path" "%1"`,
    /// on a local drive, named as the app's executable and signed by its
    /// publisher. The folder is whichever one the user installed it to.
    private static string? ResolveSignedHandler(RegisteredApplication application)
    {
        using var key = Registry.ClassesRoot.OpenSubKey(application.Scheme + @"\shell\open\command");
        if (key?.GetValue(null) is not string registeredCommand) return null;
        var handler = Regex.Match(registeredCommand, "\\A\"([^\"\\r\\n]+)\" \"%1\"\\z", RegexOptions.CultureInvariant);
        if (!handler.Success || LocalHandlerPath(handler.Groups[1].Value, application.Executables) is not string path) return null;
        if (new DriveInfo(path).DriveType is not (DriveType.Fixed or DriveType.Removable) || !File.Exists(path) || !UpdateAuthenticode.VerifySigner(path, encoded =>
        {
            using var signer = X509CertificateLoader.LoadCertificate(encoded);
            return signer.GetNameInfo(X509NameType.SimpleName, false) == application.Publisher;
        })) return null;
        return path;
    }
    /// The full path when it is on a drive letter and names one of the app's
    /// executables; shares, relative paths and other programs are refused.
    internal static string? LocalHandlerPath(string value, IReadOnlyCollection<string> names)
    {
        if (value.Length is < 4 or > 32767 || value.Any(char.IsControl) || !Regex.IsMatch(value, @"\A[A-Za-z]:[\\/]", RegexOptions.CultureInvariant)) return null;
        string path = Path.GetFullPath(value);
        return Regex.IsMatch(path, @"\A[A-Za-z]:\\", RegexOptions.CultureInvariant) && names.Contains(Path.GetFileName(path), StringComparer.OrdinalIgnoreCase) ? path : null;
    }
    private static bool Recoverable(Exception error) => error is COMException or Win32Exception or InvalidOperationException or IOException or UnauthorizedAccessException or ArgumentException or CryptographicException;
}
