using System.Linq;

namespace CodexPacer.Windows;

// Kept apart from ModuleIds.cs, which the maintenance tool also compiles without the engine models.
internal static partial class ModuleIds
{
    /// The module's effective state in a snapshot, or null before the engine has reported its modules.
    internal static bool? Enabled(EngineSnapshot? snapshot, string id) =>
        snapshot?.Modules?.Any(module => module.Provider == id && module.Enabled);
}
