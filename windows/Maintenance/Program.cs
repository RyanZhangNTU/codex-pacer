using CodexPacer.Windows;

internal static class Program
{
    [STAThread]
    private static async Task<int> Main(string[] args)
    {
        try
        {
            if (args is ["update", var updateScope, var updateRoot, var updatePlan])
                return await UpdateHandoff.Apply(updateScope, updateRoot, updatePlan);
            if (args.Length is < 3 or > 4) return 2;
            Guid? scope = args[1] == "default" ? null : Guid.ParseExact(args[1], "N");
            var identity = new WindowsInstallationIdentity(WindowsInstallationIdentity.SafeRoot(args[2]), scope);
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(30));
            // Bound a stalled synchronous OS/COM call without a crash dump.
            using var watchdog = new Timer(_ => Environment.Exit(124), null, TimeSpan.FromSeconds(35), Timeout.InfiniteTimeSpan);
            var operations = new WindowsInstallationOperations(identity);
            switch (args[0])
            {
                case "prepare" when args.Length == 4: await operations.PrepareAsync(args[3], deadline.Token); break;
                case "register" when args.Length == 3: operations.Register(); break;
                case "remove-stale" when args.Length == 4: operations.RemoveStale(args[3]); break;
                case "prepare-patch" when args.Length == 4: await operations.PreparePatchAsync(args[3], deadline.Token); break;
                case "verify" when args.Length == 3: operations.Verify(deadline.Token); break;
                case "shortcut" when args.Length == 4:
                    operations.AddShortcut(args[3] switch { "desktop" => InstallShortcut.Desktop, "start-menu" => InstallShortcut.StartMenu, _ => throw new ArgumentException("Unknown shortcut.") });
                    break;
                case "uninstall" when args.Length == 3:
                case "uninstall-continue" when args.Length == 3:
                    var failure = await operations.UninstallAsync(deadline.Token, continueAfterFailure: args[0] == "uninstall-continue");
                    // Fixed exit codes are the installer protocol. Never forward
                    // exception text, configuration contents or provider paths.
                    if (failure.HasFlag(UninstallFailure.ClaudeConfiguration)) Console.Error.WriteLine("Pacer Claude configuration cleanup failed; settings were preserved for manual cleanup.");
                    if (failure.HasFlag(UninstallFailure.CodexConfiguration)) Console.Error.WriteLine("Pacer Codex progress cleanup failed. Check the Codex MCP settings.");
                    if (failure.HasFlag(UninstallFailure.DeepSeekConfiguration)) Console.Error.WriteLine("Pacer DeepSeek Harness progress cleanup failed. Check cordis.patch.yml in the Harness data folder.");
                    if (failure.HasFlag(UninstallFailure.LocalHarnessConfiguration)) Console.Error.WriteLine("Pacer could not remove its progress tool from the local Harness MCP settings.");
                    if (failure.HasFlag(UninstallFailure.KimiConfiguration)) Console.Error.WriteLine("Pacer could not clean up its Kimi Code configuration.");
                    if (failure.HasFlag(UninstallFailure.ZCodeConfiguration)) Console.Error.WriteLine("Pacer could not clean up its ZCode configuration.");
                    if (failure.HasFlag(UninstallFailure.MiniMaxConfiguration)) Console.Error.WriteLine("Check mcp.json and the marked Codex Pacer progress lines in AGENTS.md in the MiniMax Code data folder.");
                    if (failure.HasFlag(UninstallFailure.GrokBuildConfiguration)) Console.Error.WriteLine("Pacer could not clean up its Grok Build configuration.");
                    if (failure.HasFlag(UninstallFailure.Registrations)) Console.Error.WriteLine("Pacer Windows registration cleanup failed; retained items need manual cleanup.");
                    if (failure != UninstallFailure.None) WriteCleanupLog(identity, failure);
                    return failure == UninstallFailure.None ? 0 : CleanupExitCode(failure);
                case "startup-enable" when args.Length == 3:
                    _ = WindowsInstallationIdentity.Load(identity.Root, scope, true);
                    if (!identity.Startup().Set(true)) return 1; break;
                case "startup-disable" when args.Length == 3:
                    _ = WindowsInstallationIdentity.Load(identity.Root, scope, true);
                    if (!identity.Startup().Set(false)) return 1; break;
                case "startup-status" when args.Length == 3:
                    _ = WindowsInstallationIdentity.Load(identity.Root, scope, true);
                    var state = identity.Startup().Read();
                    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { state.Registered, state.Available, state.Effective, BlockReason = state.BlockReason.ToString() }));
                    break;
                default: return 2;
            }
            return 0;
        }
        catch
        {
            Console.Error.WriteLine("Pacer maintenance could not finish. Close this installation and repair it before trying again.");
            return 1;
        }
    }

    /// The installer reads 20 + the failure flags. The watchdog's 124 equals one
    /// combination; that combination reports every cleanup instead, which only
    /// adds instructions.
    internal static int CleanupExitCode(UninstallFailure failure)
    {
        int code = 20 + (int)failure;
        return code == 124 ? 20 + Enum.GetValues<UninstallFailure>().Aggregate(0, (all, flag) => all | (int)flag) : code;
    }

    private static void WriteCleanupLog(WindowsInstallationIdentity identity, UninstallFailure failure)
    {
        try
        {
            // A bounded, fixed report is also available for direct /SILENT
            // launches without Inno's /LOG option. No provider paths or data.
            string path = Path.Combine(identity.DataRoot, "uninstall-cleanup.log");
            WindowsInstallationIdentity.RequireNoReparse(path);
            Directory.CreateDirectory(identity.DataRoot);
            string temporary = Path.Combine(identity.DataRoot, ".uninstall-log-" + Guid.NewGuid().ToString("N"));
            try
            {
                using (var file = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                using (var writer = new StreamWriter(file))
                {
                    writer.WriteLine("Pacer uninstall cleanup code " + CleanupExitCode(failure));
                    if (failure.HasFlag(UninstallFailure.ClaudeConfiguration)) writer.WriteLine("Claude configuration or owned runtime cleanup failed. Check settings.json and pacer/installation.json in the configured Claude homes. Remove only Pacer hook commands; restore previousStatusLine only if statusLine still uses Pacer, and remove only unchanged addedEnvironment values. Retained Pacer commands can cause Claude Code errors after application removal. Shared Python versions are under %LOCALAPPDATA%/CodexPacer/ClaudeRuntime: keep any version still referenced by a hook, and preserve unknown or modified files.");
                    if (failure.HasFlag(UninstallFailure.CodexConfiguration)) writer.WriteLine("Codex progress cleanup failed. In the affected Codex profiles, remove only the pacer_progress MCP entry that launches Pacer's CodexProgressRuntime.");
                    if (failure.HasFlag(UninstallFailure.DeepSeekConfiguration)) writer.WriteLine("DeepSeek Harness progress cleanup failed. In cordis.patch.yml in the Harness data folder (%USERPROFILE%/.dsh, DSH_HOME or the folder chosen in Pacer), remove only the lines from '# BEGIN Codex Pacer DeepSeek progress' to '# END Codex Pacer DeepSeek progress', including both marker lines. Then delete the pacer/deepseek-progress folder there.");
                    if (failure.HasFlag(UninstallFailure.LocalHarnessConfiguration)) writer.WriteLine("WorkBuddy progress cleanup failed. In WorkBuddy’s custom connectors, remove pacer_progress if its command points to this Pacer installation.");
                    if (failure.HasFlag(UninstallFailure.KimiConfiguration)) writer.WriteLine("Kimi Code cleanup failed. In the Kimi Code data folder, remove the [[hooks]] tables in config.toml whose command runs this installation with --kimi-permission-hook. Remove its pacer_progress server from mcp.json. In AGENTS.md, remove the section from <!-- Codex Pacer progress --> through <!-- /Codex Pacer progress -->, including both marker lines.");
                    if (failure.HasFlag(UninstallFailure.ZCodeConfiguration)) writer.WriteLine("Pacer could not clean up its ZCode configuration. In cli/config.json, remove this installation's --zcode-hook entries and pacer_progress server. Check the prior hooks.enabled setting in pacer-zcode/installation.json. Review the marked Pacer rule in AGENTS.md.");
                    if (failure.HasFlag(UninstallFailure.MiniMaxConfiguration)) writer.WriteLine("MiniMax Code cleanup failed. In mcp.json, remove pacer_progress if it points to this copy of Pacer. After removing the last copy, delete the lines marked Codex Pacer progress in AGENTS.md.");
                    if (failure.HasFlag(UninstallFailure.GrokBuildConfiguration)) writer.WriteLine("Pacer could not clean up its Grok Build configuration. In the Grok Build data folder, remove the --grok-build-hook entries in hooks.json that run this copy of Pacer. In mcp.json, remove pacer_progress if its command points to the same executable.");
                    if (failure.HasFlag(UninstallFailure.Registrations)) writer.WriteLine("Windows registration cleanup failed. Check this installation's current-user Run/StartupApproved entry, Start menu and desktop shortcuts, Pacer installation marker and notification activation registration. Remove only entries still owned by this installation.");
                    writer.WriteLine("Silent uninstall stops before application file removal. Interactive uninstall offers Retry, Continue uninstall or Cancel.");
                }
                WindowsInstallationIdentity.RequireNoReparse(path);
                File.Move(temporary, path, overwrite: true);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }
        catch { Console.Error.WriteLine("Pacer could not save its cleanup report. See the uninstall log for manual cleanup instructions."); }
    }
}
