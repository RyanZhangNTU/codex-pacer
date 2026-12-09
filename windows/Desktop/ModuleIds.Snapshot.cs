using System.Linq;

namespace CodexPacer.Windows;

// Kept apart from ModuleIds.cs, which the maintenance tool also compiles without the engine models.
internal static partial class ModuleIds
{
    /// The module's effective state in a snapshot, or null before the engine has reported its modules.
    internal static bool? Enabled(EngineSnapshot? snapshot, string id) =>
        snapshot?.Modules?.Any(module => module.Provider == id && module.Enabled);

    internal static string[] EnabledBalanceProviders(EngineSnapshot? model)
    {
        // Every enabled module that shows a balance: quota, a wallet or account credits.
        if (model?.Modules is { } modules) return modules.Where(value => value.Enabled && (DesktopPreferences.IsLegacyProvider(value.Provider) || value.Balance != null))
            .Select(value => value.Provider).ToArray();
        if (model == null) return [];
        var ids = model.QuotaDashboard?.Providers.Select(value => value.Provider) ?? model.Sources.Select(value => value.Provider);
        if (model.Wallet != null) ids = ids.Append("deepseek");
        return ids.Distinct().ToArray();
    }
}
