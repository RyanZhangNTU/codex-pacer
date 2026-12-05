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
    private readonly Func<string, string, Task<bool>> openWorkspace;
    /// `Executables` are the app's file names; it may be installed to any local folder.
    private sealed record RegisteredApplication(string Scheme, string[] Publishers, string[] Executables, string[] Locations, string? ConnectorsPath);
    // The engine advertises launch capabilities. The desktop validates the executable before each launch.
    private static volatile IReadOnlyDictionary<string, RegisteredApplication> RegisteredApplications = new Dictionary<string, RegisteredApplication>(StringComparer.Ordinal);
    internal static void Register(IEnumerable<EngineModule>? modules)
    {
        var next = new Dictionary<string, RegisteredApplication>(StringComparer.Ordinal);
        foreach (var module in modules ?? [])
        {
            if (module.Launch is not { } launch || !DesktopPreferences.ValidProviderId(module.Provider)
                || !Regex.IsMatch(launch.Scheme, "^[a-z][a-z0-9+.-]{0,31}$") || launch.Publisher.Length is 0 or > 256) continue;
            string[] locations = launch.Executables.Where(path => path.Length is > 0 and <= 260 && !Path.IsPathRooted(path) && !path.Contains(".."))
                .ToArray();
            string[] names = locations.Select(path => Path.GetFileName(path.Replace('/', '\\'))).Where(name => name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            if (names.Length == 0) continue;
            string? connectors = launch.ConnectorsPath is { } value && Regex.IsMatch(value, "^[a-z][a-z0-9/-]{0,63}$") ? value : null;
            var publishers = (launch.AdditionalPublishers ?? []).Prepend(launch.Publisher).ToArray();
            if (publishers.Any(name => string.IsNullOrWhiteSpace(name) || name.Length > 256)) continue;
            next[module.Provider] = new(launch.Scheme, publishers, names, locations, connectors);
        }
        if (!next.Keys.Order().SequenceEqual(RegisteredApplications.Keys.Order()) || next.Any(pair => !RegisteredApplications.TryGetValue(pair.Key, out var known)
            || known.Scheme != pair.Value.Scheme || !known.Publishers.SequenceEqual(pair.Value.Publishers) || known.ConnectorsPath != pair.Value.ConnectorsPath
            || !known.Locations.SequenceEqual(pair.Value.Locations))) RegisteredApplications = next;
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
        if (!RegisteredApplications.TryGetValue(provider, out var application) || (provider is ("antigravity" or "minimax-code") && destination != null)) return false;
        try { return await Task.Run(() => ResolveApplication(provider, application) is string path && Start(path, destination, provider == "zcode")); }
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
        Func<string, Uri, bool>? signedHandler = null, Func<string, Task<bool>>? openApplication = null, Func<string, string, Task<bool>>? openWorkspace = null)
    {
        this.registered = registered; this.protocol = protocol ?? WindowsProtocolLauncher.OpenAsync; this.web = web ?? WindowsProtocolLauncher.OpenWebAsync;
        this.host = host ?? ((pid, started) => HostActivate.Value(pid, started) == 1);
        this.openApplication = openApplication ?? OpenApplicationAsync;
        this.openWorkspace = openWorkspace ?? OpenWorkspaceAsync;
        this.signedHandler = signedHandler ?? ((provider, uri) => RegisteredApplications.TryGetValue(provider, out var handler) && OpenSignedHandler(provider, handler, uri));
    }
    private static readonly Lazy<ActivateHost> HostActivate = new(() => NativeMotion.SharedExport<ActivateHost>(
        Path.Combine(AppContext.BaseDirectory, "Engine"), "pacer_host_window_activate"));
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int ActivateHost(uint pid, ulong started);

    internal async Task<bool> OpenAsync(EngineNavigationPlan plan)
    {
        if (!Guid.TryParse(plan.Context, out _)) return false;
        try
        {
            if (plan.Provider == "grok-build")
            {
                if (plan.Kind != "application" || plan.Url != null || plan.WebUrl != null || plan.Pid != null ||
                    plan.Started != null || plan.Terminal != null || !CanOpenApplication(plan.Provider)) return false;
                return plan.Workspace is string folder ? await openWorkspace(plan.Provider, folder) : await openApplication(plan.Provider);
            }
            if (plan.Workspace != null) return false;
            if (plan.Provider is "antigravity" or "minimax-code" || ((plan.Provider is "kimi-code" or "zcode") && plan.Url == null))
                return plan.Kind == "application" && plan.Url == null && plan.WebUrl == null && plan.Pid == null &&
                    plan.Started == null && plan.Terminal == null && CanOpenApplication(plan.Provider) && await openApplication(plan.Provider);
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
            return fallback != null && await web(fallback);
        }
        catch (Exception error) when (Recoverable(error)) { return false; }
    }
    internal static bool IsHostPlan(EngineNavigationPlan plan) => Guid.TryParse(plan.Context, out _) && plan.Provider is "claude" or "codex"
        && plan.Kind == "host" && plan.Workspace == null && plan.Url == null && plan.WebUrl == null && plan.Terminal == null && plan.Pid is > 0 && plan.Started is > 0;
    internal static bool TryDestination(string provider, string? value, string? fallbackValue, out Uri? uri, out Uri? fallback)
    {
        uri = null; fallback = null;
        if (provider is "grok-build" or "minimax-code") return false;
        if (provider == "zcode")
        {
            const string prefix = "zcode://workspace/open?path=";
            if (!RegisteredApplications.ContainsKey(provider) || fallbackValue != null || value == null || value.Length > 3 * 32768 + prefix.Length ||
                !value.StartsWith(prefix, StringComparison.Ordinal)) return false;
            string encoded = value[prefix.Length..];
            if (!Regex.IsMatch(encoded, @"\A(?:[A-Za-z0-9._~!$'()*,;=:@/?-]|%[A-Fa-f0-9]{2})+\z", RegexOptions.CultureInvariant)) return false;
            var bytes = new byte[encoded.Length];
            int count = 0;
            for (int i = 0; i < encoded.Length; i++)
            {
                if (encoded[i] == '%')
                {
                    bytes[count++] = (byte)((Uri.FromHex(encoded[i + 1]) << 4) | Uri.FromHex(encoded[i + 2]));
                    i += 2;
                }
                else bytes[count++] = (byte)encoded[i];
            }
            if (count > 32768) return false;
            string workspace;
            try { workspace = new System.Text.UTF8Encoding(false, true).GetString(bytes, 0, count); }
            catch (System.Text.DecoderFallbackException) { return false; }
            if (workspace.Any(char.IsControl) ||
                !(Regex.IsMatch(workspace, @"\A[A-Za-z]:[\\/]", RegexOptions.CultureInvariant) ||
                  workspace.StartsWith('/') && !workspace.StartsWith("//", StringComparison.Ordinal)) ||
                !Uri.TryCreate(value, UriKind.Absolute, out uri)) return false;
            return true;
        }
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
                (key != null && (key != "hostId" || !Regex.IsMatch(argument!, @"\A(?:durable|remote-(?:ssh-discovered:[A-Za-z0-9][A-Za-z0-9._-]{0,128}|control:[A-Za-z0-9_-]{1,128}))\z"))) || fallbackValue != null) return false;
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
        else if (provider == "kimi-code")
        {
            if (!RegisteredApplications.ContainsKey(provider) || fallbackValue != null ||
                !Regex.IsMatch(value, @"\Akimi-code://sessions/[A-Za-z0-9_-]{1,128}\z", RegexOptions.CultureInvariant)) return false;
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

    internal static string? LocalWorkspace(string value)
    {
        if (Regex.IsMatch(value, @"\A/[A-Za-z]:/")) value = value[1..];
        if (value.Length > 32767 || value.Any(char.IsControl) || !Regex.IsMatch(value, @"\A[A-Za-z]:[\\/]")) return null;
        try
        {
            string path = Path.GetFullPath(char.ToUpperInvariant(value[0]) + value[1..]);
            if (new DriveInfo(path).DriveType is not (DriveType.Fixed or DriveType.Removable)) return null;
            var directory = new DirectoryInfo(path);
            // Walk outward from the root so even a junction to a share is never traversed.
            var parents = new Stack<DirectoryInfo>();
            for (DirectoryInfo? part = directory; part != null; part = part.Parent) parents.Push(part);
            foreach (var part in parents)
                if (!part.Exists || part.Attributes.HasFlag(FileAttributes.ReparsePoint)) return null;
            return directory.FullName;
        }
        catch (Exception error) when (Recoverable(error) || error is NotSupportedException) { return null; }
    }

    private static Task<bool> OpenWorkspaceAsync(string provider, string folder) => Task.Run(() =>
    {
        if (!RegisteredApplications.TryGetValue(provider, out var application) ||
            ResolveSignedHandler(provider, application) is not string path) return false;
        using var process = Process.Start(WorkspaceStartInfo(path, folder));
        return process != null;
    });

    internal static ProcessStartInfo WorkspaceStartInfo(string executable, string folder)
    {
        var start = StartInfo(executable, null, false);
        if (LocalWorkspace(folder) is string path) start.ArgumentList.Add(path);
        return start;
    }

    private static string? ResolveApplication(string provider, RegisteredApplication application) =>
        provider == "antigravity" ? WindowsAntigravityInstallation.Resolve() : ResolveSignedHandler(provider, application);

    private static bool OpenSignedHandler(string provider, RegisteredApplication application, Uri? uri)
    {
        return ResolveSignedHandler(provider, application) is string path && Start(path, uri, provider == "zcode");
    }

    private static bool Start(string path, Uri? uri, bool separator)
    {
        using var process = Process.Start(StartInfo(path, uri, separator));
        return process != null;
    }

    internal static ProcessStartInfo StartInfo(string path, Uri? uri, bool separator)
    {
        var start = new ProcessStartInfo(path) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(path)! };
        if (uri != null)
        {
            if (separator) start.ArgumentList.Add("--");
            start.ArgumentList.Add(uri.AbsoluteUri);
        }
        return start;
    }

    internal static string? RegisteredPath(string? command, bool separator, bool openUrl = false)
    {
        if (command == null) return null;
        string suffix = openUrl ? " --open-url -- \"%1\"" : separator ? " -- \"%1\"" : " \"%1\"";
        var match = Regex.Match(command, "\\A\"([^\"\\r\\n]+)\"" + Regex.Escape(suffix) + "\\z", RegexOptions.CultureInvariant);
        return match.Success ? match.Groups[1].Value : null;
    }

    private static string? ResolveSignedHandler(string provider, RegisteredApplication application)
    {
        using var key = Registry.ClassesRoot.OpenSubKey(application.Scheme + @"\shell\open\command");
        var paths = new List<string>();
        if (RegisteredPath(key?.GetValue(null) as string, provider == "zcode", provider == "grok-build") is string handler) paths.Add(handler);
        if (provider == "zcode" && Environment.GetEnvironmentVariable("ZCODE_WINDOWS_APP_INSTALL_DIR") is { Length: > 0 } custom &&
            Path.IsPathFullyQualified(custom)) paths.Add(Path.Combine(custom, "ZCode.exe"));
        if (provider is "zcode" or "grok-build" or "minimax-code")
        {
            foreach (string relative in application.Locations)
            {
                string[] roots = relative.StartsWith("Programs/", StringComparison.Ordinal) ? ["LOCALAPPDATA"] :
                    provider == "zcode" ? ["ProgramFiles", "ProgramFiles(x86)"] : ["ProgramFiles"];
                foreach (string variable in roots)
                    if (Environment.GetEnvironmentVariable(variable) is { Length: > 0 } root && Path.IsPathFullyQualified(root))
                        paths.Add(Path.Combine(root, relative));
            }
        }
        foreach (string candidate in paths)
        {
            if (LocalHandlerPath(candidate, application.Executables) is not string path || !File.Exists(path) ||
                new DriveInfo(path).DriveType is not (DriveType.Fixed or DriveType.Removable)) continue;
            if (UpdateAuthenticode.VerifySigner(path, encoded =>
            {
                using var signer = X509CertificateLoader.LoadCertificate(encoded);
                return AcceptsPublisher(provider, signer.GetNameInfo(X509NameType.SimpleName, false));
            })) return path;
        }
        return null;
    }
    internal static bool AcceptsPublisher(string provider, string leafName) => RegisteredApplications.TryGetValue(provider, out var app) &&
        app.Publishers.Contains(leafName, StringComparer.Ordinal);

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
