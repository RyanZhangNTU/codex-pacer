using System;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal enum PreferencesApplyResult { Applied, Invalid, EngineFailed, SaveFailed, RecoveryRequired }

/// Serializes immediate settings edits against the acknowledged engine state.
internal sealed class PreferencesSession
{
    private readonly System.Collections.Generic.HashSet<(bool Taskbar, string? Saved, string Projected)> pendingCompact = new();
    private readonly SemaphoreSlim changes = new(1, 1);
    private readonly Func<object, Task> configure;
    private readonly Func<DesktopPreferences, bool> save;
    private readonly Func<DesktopPreferences, Task<DesktopPreferences>>? acknowledge;
    internal DesktopPreferences Current { get; private set; }
    internal bool RequiresRestart { get; private set; }
    internal event Action<DesktopPreferences>? Changed;

    internal PreferencesSession(DesktopPreferences initial, Func<object, Task> configure, Func<DesktopPreferences, bool> save,
        Func<DesktopPreferences, Task<DesktopPreferences>>? acknowledge = null)
    {
        if (!initial.IsValid) throw new ArgumentException("Invalid initial preferences.");
        Current = initial; this.configure = configure; this.save = save; this.acknowledge = acknowledge;
    }

    internal async Task SaveCompactProjectionAsync(string? saved, string projected, string[] warnings, bool taskbar = false)
    {
        bool Matches(DesktopPreferences value) => value.TaskbarMode == taskbar
            && (taskbar ? value.TaskbarConfiguration : value.CompactBarConfiguration) == saved;
        if (!Matches(Current) || saved == projected) return;
        var candidate = (taskbar, saved, projected);
        lock (pendingCompact) { if (!pendingCompact.Add(candidate)) return; }
        try
        {
            // A user edit or another projection may have committed while this read waited.
            await ChangeAsync(current => !Matches(current) ? current : taskbar
                ? current with { TaskbarConfiguration = projected }
                : current with { CompactBarConfiguration = projected, WarningKinds = warnings });
        }
        finally { lock (pendingCompact) pendingCompact.Remove(candidate); }
    }

    internal Task<PreferencesApplyResult> ChangeAsync(Func<DesktopPreferences, DesktopPreferences> edit)
        => ChangeAsync(value => Task.FromResult(edit(value)));
    internal Task<PreferencesApplyResult> RecoverDefaultsAsync(Func<DesktopPreferences, bool> confirmedSave)
        => ChangeAsync(_ => Task.FromResult(DesktopPreferences.NewProfile), confirmedSave);
    internal async Task<PreferencesApplyResult> ChangeAsync(Func<DesktopPreferences, Task<DesktopPreferences>> edit, Func<DesktopPreferences, bool>? confirmedSave = null)
    {
        await changes.WaitAsync();
        try
        {
            if (RequiresRestart) return PreferencesApplyResult.RecoveryRequired;
            DesktopPreferences previous = Current, next;
            try { next = await edit(previous); }
            catch (Exception error) when (error is System.IO.IOException or OperationCanceledException or EngineCommandException)
            { return PreferencesApplyResult.EngineFailed; }
            if (confirmedSave == null && ReferenceEquals(previous, next)) return PreferencesApplyResult.Applied;
            if (!next.IsValid) return PreferencesApplyResult.Invalid;
            if (acknowledge != null)
            {
                // Taskbar and its editor leave the island's saved layout byte for byte.
                var requested = next;
                try { next = await acknowledge(next); }
                catch (Exception error) when (error is System.IO.IOException or OperationCanceledException or EngineCommandException or TimeoutException)
                { return PreferencesApplyResult.EngineFailed; }
                if ((previous.TaskbarMode || requested.TaskbarMode) && requested.CompactBarConfiguration == previous.CompactBarConfiguration
                    && requested.WarningKinds.SequenceEqual(previous.WarningKinds))
                    next = next with { CompactBarConfiguration = requested.CompactBarConfiguration, WarningKinds = requested.WarningKinds };
                if (!next.IsValid) return PreferencesApplyResult.Invalid;
            }
            bool engineChanged = JsonSerializer.Serialize(previous.EngineConfiguration()) != JsonSerializer.Serialize(next.EngineConfiguration());
            if (engineChanged)
            {
                try { await configure(next.EngineConfiguration()); }
                catch (EngineCommandException) { return PreferencesApplyResult.EngineFailed; }
                catch (Exception error) when (error is System.IO.IOException or OperationCanceledException)
                {
                    // A lost acknowledgement may follow an applied command.
                    if (!await Restore(previous)) return PreferencesApplyResult.RecoveryRequired;
                    return PreferencesApplyResult.EngineFailed;
                }
            }
            if (!await Task.Run(() => (confirmedSave ?? save)(next)))
            {
                if (engineChanged)
                {
                    if (!await Restore(previous)) return PreferencesApplyResult.RecoveryRequired;
                }
                return PreferencesApplyResult.SaveFailed;
            }
            Current = next;
            Changed?.Invoke(next);
            return PreferencesApplyResult.Applied;
        }
        finally { changes.Release(); }
    }

    private async Task<bool> Restore(DesktopPreferences previous)
    {
        try { await configure(previous.EngineConfiguration()); return true; }
        catch (Exception error) when (error is System.IO.IOException or OperationCanceledException or EngineCommandException)
        { RequiresRestart = true; return false; }
    }

    internal async Task WaitForChangesAsync() { await changes.WaitAsync(); changes.Release(); }
}
