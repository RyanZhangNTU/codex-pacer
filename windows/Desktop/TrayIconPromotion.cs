using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace CodexPacer.Windows;

internal sealed record TrayIconRegistryEntry(string ExecutablePath, uint Uid, int? IsPromoted);
internal enum TrayIconVisibility { Unknown, Promoted, Hidden }

internal interface ITrayIconPromotionSource
{
    IReadOnlyList<TrayIconRegistryEntry>? Read();
    IDisposable Watch(Action read);
}

internal sealed class TrayIconPromotion : IDisposable
{
    private readonly IDisposable watch;
    private readonly string executablePath;
    private readonly Action<Action> post;
    private readonly Func<uint[], TrayIconVisibility>? placement;
    private uint[] uids = [];
    private IReadOnlyList<TrayIconRegistryEntry>? entries;
    private bool disposed;
    private int probe;
    internal event Action? Changed;
    internal TrayIconVisibility Visibility { get; private set; }

    /// Explorer writes an icon's record some time after the icon first appears. Until then
    /// `placement` (called off the UI thread) reads where the shell actually put the icons.
    internal TrayIconPromotion(Action<Action> post, ITrayIconPromotionSource? source = null, string? executablePath = null,
        Func<uint[], TrayIconVisibility>? placement = null)
    {
        this.post = post; this.placement = placement;
        this.executablePath = executablePath ?? Environment.ProcessPath ?? "";
        source ??= new NotifyIconRegistry();
        watch = source.Watch(() =>
        {
            var current = source.Read();
            post(() =>
            {
                if (disposed) return;
                entries = current; Refresh();
            });
        });
    }

    internal void SetIcons(IEnumerable<uint> current)
    {
        uids = current.ToArray();
        Refresh();
    }

    internal static TrayIconVisibility Evaluate(IReadOnlyList<TrayIconRegistryEntry>? entries, string executablePath, IEnumerable<uint> uids)
    {
        if (entries == null || executablePath.Length == 0) return TrayIconVisibility.Unknown;
        var pending = uids.ToHashSet();
        var promoted = new HashSet<uint>();
        foreach (var entry in entries)
        {
            if (!string.Equals(entry.ExecutablePath, executablePath, StringComparison.OrdinalIgnoreCase) || !pending.Contains(entry.Uid)) continue;
            if (entry.IsPromoted != 1) return TrayIconVisibility.Hidden;
            promoted.Add(entry.Uid);
        }
        return pending.Count > 0 && promoted.Count == pending.Count
            ? TrayIconVisibility.Promoted : TrayIconVisibility.Unknown;
    }

    /// A hidden icon reports the overflow button's rectangle; a promoted one reports its own taskbar button.
    internal static TrayIconVisibility Classify(IReadOnlyList<ScreenRectangle> icons, IReadOnlyList<(string Id, ScreenRectangle Bounds)> buttons)
    {
        if (icons.Count == 0) return TrayIconVisibility.Unknown;
        bool promoted = true;
        foreach (var icon in icons)
        {
            string? id = buttons.FirstOrDefault(button => Same(button.Bounds, icon)).Id;
            if (id == "SystemTrayIcon") return TrayIconVisibility.Hidden;
            promoted &= id == "NotifyItemIcon";
        }
        return promoted ? TrayIconVisibility.Promoted : TrayIconVisibility.Unknown;
        static bool Same(ScreenRectangle a, ScreenRectangle b) => Math.Abs(a.Left - b.Left) <= 1 && Math.Abs(a.Top - b.Top) <= 1
            && Math.Abs(a.Right - b.Right) <= 1 && Math.Abs(a.Bottom - b.Bottom) <= 1;
    }

    private void Refresh()
    {
        var next = Evaluate(entries, executablePath, uids);
        if (next == TrayIconVisibility.Unknown && placement != null && uids.Length > 0) { Probe(); return; }
        probe++; Publish(next);
    }

    // The last answer stays on screen while a new probe runs, and only the latest probe publishes.
    private void Probe()
    {
        int ticket = ++probe;
        uint[] current = uids;
        var read = placement!;
        _ = Task.Run(() => read(current)).ContinueWith(task =>
        {
            var next = task.IsCompletedSuccessfully ? task.Result : TrayIconVisibility.Unknown;
            post(() => { if (!disposed && ticket == probe) Publish(next); });
        }, TaskScheduler.Default);
    }

    private void Publish(TrayIconVisibility next)
    {
        if (next == Visibility) return;
        Visibility = next; Changed?.Invoke();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true; watch.Dispose();
    }
}

internal sealed class NotifyIconRegistry : ITrayIconPromotionSource
{
    private const string Parent = "Control Panel", Path = Parent + @"\NotifyIconSettings";
    private const uint Name = 0x1, LastSet = 0x4, ThreadAgnostic = 0x10000000;

    public IReadOnlyList<TrayIconRegistryEntry>? Read()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(Path);
            if (key == null) return null;
            var entries = new List<TrayIconRegistryEntry>();
            foreach (string name in key.GetSubKeyNames())
            {
                try
                {
                    using var icon = key.OpenSubKey(name);
                    if (icon != null && icon.GetValue("ExecutablePath") is string exe && icon.GetValue("UID") is int id)
                        entries.Add(new(exe, unchecked((uint)id), icon.GetValue("IsPromoted") as int?));
                }
                catch (Exception error) when (Unavailable(error)) { }
            }
            return entries;
        }
        catch (Exception error) when (Unavailable(error)) { return null; }
    }

    public IDisposable Watch(Action read) => new RegistryWatch(read);

    private sealed class RegistryWatch : IDisposable
    {
        private readonly CancellationTokenSource stop = new();
        private readonly Task worker;
        internal RegistryWatch(Action read) =>
            worker = Task.Factory.StartNew(() => Wait(read, stop.Token), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        public void Dispose()
        {
            stop.Cancel();
            _ = worker.ContinueWith(_ => stop.Dispose(), TaskScheduler.Default);
        }
    }

    private static void Wait(Action read, CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            using var signal = new AutoResetEvent(false);
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(Path);
                using var parent = key == null ? Registry.CurrentUser.OpenSubKey(Parent) : null;
                var watched = key ?? parent;
                int error = watched == null ? -1 : RegNotifyChangeKeyValue(watched.Handle, key != null,
                    ThreadAgnostic | Name | (key != null ? LastSet : 0), signal.SafeWaitHandle, true);
                read();
                if (error != 0) return;
                // A first icon may create the key between the failed open and arming the parent.
                if (key == null)
                {
                    using var appeared = Registry.CurrentUser.OpenSubKey(Path);
                    if (appeared != null) continue;
                }
                if (WaitHandle.WaitAny([stop.WaitHandle, signal]) == 0) return;
            }
            catch (Exception error) when (Unavailable(error)) { read(); return; }
        }
    }

    private static bool Unavailable(Exception error) => error is IOException or UnauthorizedAccessException or SecurityException;

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int RegNotifyChangeKeyValue(SafeRegistryHandle key, [MarshalAs(UnmanagedType.Bool)] bool subtree,
        uint filter, SafeWaitHandle signal, [MarshalAs(UnmanagedType.Bool)] bool asynchronous);
}
