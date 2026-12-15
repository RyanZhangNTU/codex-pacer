using System;
using System.Collections.Generic;
using System.Linq;

namespace CodexPacer.Windows;

internal enum TrayCommand : uint { Add, Modify, Delete, SetFocus, SetVersion }
internal sealed record TrayImage(uint Uid, object Signature, Func<IntPtr> Create);

/// Owns each HICON until the shell accepts its replacement or the icon is removed.
internal sealed class TrayIconSet(Func<TrayCommand, uint, IntPtr, bool> notify, Action<IntPtr> destroy) : IDisposable
{
    private sealed record Entry(object Signature, IntPtr Handle, bool Registered);
    private readonly Dictionary<uint, Entry> entries = new();
    private uint[] order = [];
    internal uint[] RegisteredIds => order.Where(Contains).ToArray();
    internal bool Contains(uint uid) => entries.TryGetValue(uid, out var entry) && entry.Registered;

    internal void Update(IReadOnlyList<TrayImage> wanted, bool force = false)
    {
        // Remember the latest order for Explorer without removing icons that moved.
        order = wanted.Select(image => image.Uid).ToArray();
        foreach (uint uid in entries.Keys.Where(uid => !order.Contains(uid)).ToArray()) Remove(uid);
        foreach (var image in wanted)
        {
            entries.TryGetValue(image.Uid, out var current);
            if (current == null || force || !Equals(current.Signature, image.Signature))
            {
                IntPtr handle = image.Create();
                if (handle != IntPtr.Zero)
                {
                    bool registered = current?.Registered == true;
                    if (!registered || notify(TrayCommand.Modify, image.Uid, handle))
                    {
                        if (current != null) destroy(current.Handle);
                        entries[image.Uid] = current = new(image.Signature, handle, registered);
                    }
                    else destroy(handle);
                }
            }
            if (current is { Registered: false }) Add(image.Uid, current);
        }
    }

    internal void ExplorerRestarted()
    {
        foreach (uint uid in order)
            if (entries.TryGetValue(uid, out var entry)) Add(uid, entry);
    }

    private void Add(uint uid, Entry entry)
    {
        // Explorer may still own the ID after TaskbarCreated or a rejected delete.
        bool registered = notify(TrayCommand.Add, uid, entry.Handle) || notify(TrayCommand.Modify, uid, entry.Handle);
        if (registered && !notify(TrayCommand.SetVersion, uid, IntPtr.Zero))
        {
            notify(TrayCommand.Delete, uid, IntPtr.Zero);
            registered = false;
        }
        entries[uid] = entry with { Registered = registered };
    }

    private void Remove(uint uid)
    {
        if (!entries.Remove(uid, out var entry)) return;
        if (entry.Registered) notify(TrayCommand.Delete, uid, IntPtr.Zero);
        destroy(entry.Handle);
    }

    public void Dispose()
    {
        foreach (uint uid in entries.Keys.ToArray()) Remove(uid);
    }
}
