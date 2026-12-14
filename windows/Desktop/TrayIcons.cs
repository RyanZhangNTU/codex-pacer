using System;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;
using Forms = System.Windows.Forms;

namespace CodexPacer.Windows;

internal sealed class TrayIcons : IDisposable
{
    private const int Callback = 0x8001, Select = 0x400, KeySelect = 0x401, ContextMenu = 0x007b, DoubleClick = 0x0203;
    private readonly HwndSource owner;
    private readonly IntPtr ownerHandle;
    private readonly int taskbarCreated = RegisterWindowMessageW("TaskbarCreated");
    private readonly TrayIconSet icons;
    private readonly UiText ui;
    private readonly IslandWindow island;
    private readonly EngineClient engine;
    private readonly Action settings, quit;
    private DesktopPreferences preferences;
    private Forms.ContextMenuStrip? menu;
    private int pixelSize;
    private int refreshPending;
    private bool light, disposed, environmentPending;
    private Frame frame;

    internal readonly record struct Frame(CompactProjection? Projection, EngineHeader? Header, bool HasWarning)
    {
        internal Frame Update(CompactProjection next, EngineSnapshot? latest, bool pending, bool unavailable)
        {
            if (unavailable) return default;
            if (pending) return this;
            return next.Settings == null ? default : new(next, latest?.Presentation?.Header, latest?.CompactWarnings is { Count: > 0 });
        }
    }

    internal TrayIcons(UiText ui, IslandWindow island, EngineClient engine, DesktopPreferences preferences, Action settings, Action quit)
    {
        this.ui = ui; this.island = island; this.engine = engine; this.preferences = preferences; this.settings = settings; this.quit = quit;
        // A hidden top-level HWND receives Explorer and settings broadcasts. Message-only HWNDs miss them.
        owner = new(new HwndSourceParameters("Codex Pacer") { WindowStyle = unchecked((int)0x80000000), ExtendedWindowStyle = 0x80, Width = 1, Height = 1 });
        ownerHandle = owner.Handle;
        icons = new(Notify, handle => DestroyIcon(handle));
        owner.AddHook(Receive);
        engine.Snapshot += OnSnapshot; ShellProjection.Changed += ProjectionChanged;
        ReadEnvironment(); Refresh();
    }

    internal uint[] RegisteredIds => icons.RegisteredIds;
    internal event Action? IconsChanged;

    internal void ApplyPreferences(DesktopPreferences value)
    {
        if (disposed) return;
        if (preferences.TaskbarMode != value.TaskbarMode) CloseMenu();
        preferences = value; Refresh();
    }

    internal TaskbarAnchor Anchor(uint uid = TaskbarLayout.PrimaryUid, Point? click = null)
    {
        if (disposed) return TrayScreen.Read(click: click);
        var id = new IconIdentifier { Size = (uint)Marshal.SizeOf<IconIdentifier>(), Window = owner.Handle, Uid = uid };
        if (Shell_NotifyIconGetRect(ref id, out var rect) >= 0 && rect.Valid) return TrayScreen.Read(rect);
        return TrayScreen.Read(click: click);
    }

    /// Runs off the UI thread: compares each icon's shell rectangle with the taskbar's own buttons.
    internal TrayIconVisibility Placement(uint[] uids)
    {
        if (disposed) return TrayIconVisibility.Unknown;
        var rects = new System.Collections.Generic.List<ScreenRectangle>();
        foreach (uint uid in uids)
        {
            var id = new IconIdentifier { Size = (uint)Marshal.SizeOf<IconIdentifier>(), Window = ownerHandle, Uid = uid };
            if (Shell_NotifyIconGetRect(ref id, out var rect) < 0 || !rect.Valid) return TrayIconVisibility.Unknown;
            rects.Add(rect);
        }
        IntPtr taskbar = FindWindowW("Shell_TrayWnd", null);
        if (taskbar == IntPtr.Zero) return TrayIconVisibility.Unknown;
        try
        {
            var buttons = System.Windows.Automation.AutomationElement.FromHandle(taskbar).FindAll(System.Windows.Automation.TreeScope.Descendants,
                    new System.Windows.Automation.OrCondition(
                        new System.Windows.Automation.PropertyCondition(System.Windows.Automation.AutomationElement.AutomationIdProperty, "NotifyItemIcon"),
                        new System.Windows.Automation.PropertyCondition(System.Windows.Automation.AutomationElement.AutomationIdProperty, "SystemTrayIcon")))
                .Cast<System.Windows.Automation.AutomationElement>().Select(button =>
                {
                    var bounds = button.Current.BoundingRectangle;
                    return (button.Current.AutomationId, new ScreenRectangle((int)Math.Round(bounds.Left), (int)Math.Round(bounds.Top),
                        (int)Math.Round(bounds.Right), (int)Math.Round(bounds.Bottom)));
                }).ToArray();
            return TrayIconPromotion.Classify(rects, buttons);
        }
        catch (Exception error) when (error is System.Windows.Automation.ElementNotAvailableException or COMException or InvalidOperationException)
        { return TrayIconVisibility.Unknown; }
    }

    private void OnSnapshot(EngineSnapshot _) => QueueRefresh();
    private void ProjectionChanged(string method)
    {
        if (method.Length == 0 || method == "projectCompactBar") QueueRefresh();
    }

    private void QueueRefresh()
    {
        if (!preferences.TaskbarMode || Interlocked.Exchange(ref refreshPending, 1) != 0) return;
        _ = owner.Dispatcher.InvokeAsync(() =>
        {
            Interlocked.Exchange(ref refreshPending, 0);
            if (preferences.TaskbarMode) Refresh();
        }, DispatcherPriority.Background);
    }

    private void ReadEnvironment()
    {
        light = TaskbarInk.SystemLight();
        uint dpi = TrayScreen.Read().Dpi;
        pixelSize = GetSystemMetricsForDpi(49 /* SM_CXSMICON */, dpi);
        if (pixelSize <= 0) pixelSize = Math.Max(1, (int)Math.Round(TaskbarIconFace.LogicalSize * dpi / 96.0));
    }

    private void Refresh(bool force = false)
    {
        if (disposed) return;
        var before = icons.RegisteredIds;
        if (!preferences.TaskbarMode)
        {
            frame = default;
            icons.Update([new(TaskbarLayout.PrimaryUid, "plain", PlainIcon)]);
        }
        else
        {
            var ink = new TaskbarInk(light, preferences.AccentColor);
            var latest = engine.LatestSnapshot;
            var next = NativeCompactBar.Taskbar.Read(preferences, ui.Language, NativeCompactBar.Providers(preferences, latest), latest?.CompactContext);
            frame = frame.Update(next, latest, NativeCompactBar.Taskbar.LastPending, engine.IsConnectionClosed || ShellProjection.LastFailure == "unavailable");
            if (frame.Projection is not { } shown)
                icons.Update([new(TaskbarLayout.PrimaryUid, ("fallback", pixelSize), () =>
                    TrayIconBitmap.Create(new TaskbarIconFace(TaskbarFaceKind.Logo, null, BadgeOptions.Default, null, false, ink, pixelSize)))], force);
            else
            {
                var header = frame.Header;
                icons.Update(TaskbarLayout.Icons(shown.Settings, header, frame.HasWarning, shown.VisibleQuotaIds).Select(icon =>
                {
                    var face = TaskbarIconFace.Drawing(icon, shown, header, ink, pixelSize);
                    return new TrayImage(icon.Uid, face.Signature, () => TrayIconBitmap.Create(face.Create()));
                }).ToArray(), force);
            }
        }
        var registered = icons.RegisteredIds;
        if (!before.SequenceEqual(registered))
        {
            island.TaskbarIconsChanged(registered);
            IconsChanged?.Invoke();
        }
    }

    private static IntPtr PlainIcon()
    {
        using var artwork = new System.Drawing.Icon(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"), 32, 32);
        return CopyIcon(artwork.Handle);
    }

    private void CloseMenu()
    {
        var current = menu; menu = null;
        current?.Close(); current?.Dispose();
    }

    private void OpenMenu(uint uid, Point point)
    {
        CloseMenu();
        var anchor = Anchor(uid, point);
        // Some Shell versions leave the context callback's coordinates empty.
        if (!new Rect(anchor.Icon.X, anchor.Icon.Y, anchor.Icon.Width, anchor.Icon.Height).Contains(point))
            point = new(anchor.Icon.X + anchor.Icon.Width / 2, anchor.Icon.Y + anchor.Icon.Height / 2);
        // The menu takes the foreground first, so an unpinned panel closes before its label is chosen.
        _ = SetForegroundWindow(owner.Handle);
        bool open = island.TaskbarPanelOpen;
        var current = menu = TrayMenu.Create(ui, preferences.TaskbarMode, open, island.CanMarkAllRead,
            () => { if (island.TaskbarPanelOpen == open) island.ToggleTaskbarPanel(uid, anchor, Environment.TickCount64, fromMenu: true); },
            island.Reveal, island.MarkAllReadAsync, island.RefreshAsync, settings, quit);
        current.Closed += (_, args) =>
        {
            if (args.CloseReason == Forms.ToolStripDropDownCloseReason.Keyboard) Notify(TrayCommand.SetFocus, uid, IntPtr.Zero);
            _ = PostMessageW(owner.Handle, 0, IntPtr.Zero, IntPtr.Zero);
        };
        current.Show(new System.Drawing.Point((int)point.X, (int)point.Y));
    }

    internal static bool EnvironmentChanged(int message, IntPtr wParam, IntPtr lParam) =>
        message is 0x0015 or 0x007e or 0x02e0 || message == 0x001a &&
        (wParam.ToInt64() is 47 or 0x0043 || lParam != IntPtr.Zero && Marshal.PtrToStringUni(lParam) == "ImmersiveColorSet");

    private IntPtr Receive(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (disposed) return IntPtr.Zero;
        if (taskbarCreated != 0 && message == taskbarCreated)
        {
            icons.ExplorerRestarted(); IconsChanged?.Invoke(); QueueEnvironmentChange();
        }
        else if (EnvironmentChanged(message, wParam, lParam)) QueueEnvironmentChange();
        else if (message == Callback)
        {
            uint packed = unchecked((uint)lParam.ToInt64()), uid = packed >> 16;
            int kind = (ushort)packed;
            if (kind is not (Select or KeySelect or ContextMenu or DoubleClick) || !icons.Contains(uid)) return IntPtr.Zero;
            int coordinates = unchecked((int)wParam.ToInt64());
            Point point = new((short)coordinates, (short)(coordinates >> 16));
            if (point.X == -1 && point.Y == -1 || kind == ContextMenu && coordinates == 0)
            {
                var cursor = Forms.Cursor.Position;
                point = new(cursor.X, cursor.Y);
            }
            if (kind == ContextMenu) OpenMenu(uid, point);
            else if (preferences.TaskbarMode && kind is Select or KeySelect)
            {
                long clickAt = Environment.TickCount64;
                island.ToggleTaskbarPanel(uid, Anchor(uid, point), clickAt);
            }
            else if (!preferences.TaskbarMode && kind == DoubleClick) island.Reveal();
            handled = true;
        }
        return IntPtr.Zero;
    }

    private void QueueEnvironmentChange()
    {
        if (environmentPending) return;
        environmentPending = true;
        _ = owner.Dispatcher.InvokeAsync(() =>
        {
            environmentPending = false;
            if (disposed) return;
            ReadEnvironment(); Refresh(force: true);
            island.RefreshTaskbarAnchor();
        }, DispatcherPriority.Background);
    }

    private bool Notify(TrayCommand command, uint uid, IntPtr icon)
    {
        const uint message = 1, image = 2, tip = 4, showTip = 0x80;
        var data = new IconData { Size = (uint)Marshal.SizeOf<IconData>(), Window = owner.Handle, Uid = uid, Icon = icon,
            Flags = command == TrayCommand.Add ? message | image | tip | showTip : command == TrayCommand.Modify ? image : 0,
            Callback = Callback, Tip = "Codex Pacer", Info = "", InfoTitle = "", Version = 4 };
        return Shell_NotifyIconW(command, ref data);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        engine.Snapshot -= OnSnapshot; ShellProjection.Changed -= ProjectionChanged;
        CloseMenu(); icons.Dispose(); owner.Dispose();
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct IconData
    {
        internal uint Size; internal IntPtr Window; internal uint Uid, Flags, Callback; internal IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] internal string Tip;
        internal uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] internal string Info;
        internal uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] internal string InfoTitle;
        internal uint InfoFlags; internal Guid Guid; internal IntPtr BalloonIcon;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct IconIdentifier { internal uint Size; internal IntPtr Window; internal uint Uid; internal Guid Guid; }
    [DllImport("shell32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)] private static extern bool Shell_NotifyIconW(TrayCommand command, ref IconData data);
    [DllImport("shell32.dll")] private static extern int Shell_NotifyIconGetRect(ref IconIdentifier identifier, out ScreenRectangle rect);
    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)] private static extern int RegisterWindowMessageW(string message);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll", ExactSpelling = true)] private static extern bool PostMessageW(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern int GetSystemMetricsForDpi(int index, uint dpi);
    [DllImport("user32.dll")] private static extern IntPtr CopyIcon(IntPtr icon);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr icon);
    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowW(string className, string? title);
}
