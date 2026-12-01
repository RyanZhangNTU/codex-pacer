using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;

namespace CodexPacer.Windows;

// Installed on the presentation runner's STA and on each fixture's STA before it shows a window.
internal sealed class PresentationTestDisplay
{
    internal const string EnvironmentKey = "PACER_PRESENTATION_TEST_DISPLAY";
    internal static PresentationTestDisplay? Current { get; private set; }
    internal DisplayMonitor Monitor { get; }
    internal double Scale { get; }
    internal (MotionBounds Screen, MotionBounds WorkArea) Geometry { get; }
    internal System.Drawing.Rectangle WorkPixels => System.Drawing.Rectangle.FromLTRB(Monitor.Work.Left, Monitor.Work.Top, Monitor.Work.Right, Monitor.Work.Bottom);
    internal static Rect WorkArea => Current?.Geometry.WorkArea is { } work
        ? new(work.X, work.Y, work.Width, work.Height) : SystemParameters.WorkArea;

    private readonly HookProc cbt, messages;
    private readonly SubclassProc subclass;
    private readonly WinEvent observe;
    private string? failure;

    internal static void Start(string choice)
    {
        using var topology = new WindowsDisplayTopology(_ => { });
        bool secondary = string.Equals(choice, "virtual", StringComparison.OrdinalIgnoreCase);
        var matches = topology.Current.Where(m => secondary ? !m.Primary :
            string.Equals(choice, m.DeviceName, StringComparison.OrdinalIgnoreCase)).ToArray();
        if (matches.Length != 1)
            throw new ArgumentException(secondary ? $"-Display virtual requires exactly one non-primary monitor. Found {matches.Length}."
                : $"Display '{choice}' was not found. Connected displays: {string.Join(", ", topology.Current.Select(m => m.DeviceName))}.");
        Current = new(matches[0]);
        Current.Install();
    }

    private PresentationTestDisplay(DisplayMonitor monitor)
    {
        Monitor = monitor;
        Marshal.ThrowExceptionForHR(GetDpiForMonitor(monitor.Handle, 0, out uint dpi, out _));
        Scale = dpi / 96.0;
        Geometry = monitor.AtScale(Scale);
        // The delegates stay rooted for this short-lived process, including WPF teardown.
        cbt = BeforeWindow; messages = BeforeMessage; subclass = WindowProc; observe = Observe;
    }

    private void Install()
    {
        if (SetWindowsHookEx(5 /* WH_CBT */, cbt, 0, GetCurrentThreadId()) == 0 ||
            SetWindowsHookEx(4 /* WH_CALLWNDPROC */, messages, 0, GetCurrentThreadId()) == 0 ||
            SetWinEventHook(0x8002, 0x800B, 0, observe, (uint)Environment.ProcessId, 0, 0) == 0 ||
            SetWinEventHook(3, 3, 0, observe, (uint)Environment.ProcessId, 0, 0) == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not install the presentation window hooks.");
        EventManager.RegisterClassHandler(typeof(UIElement), Keyboard.PreviewGotKeyboardFocusEvent,
            new KeyboardFocusChangedEventHandler((_, e) => e.Handled = true), true);
    }

    internal static void ConfigureChild(ProcessStartInfo start)
    {
        if (Current is { } display) start.Environment[EnvironmentKey] = display.Monitor.DeviceName;
        else start.Environment.Remove(EnvironmentKey);
    }

    // Put the opaque test background under an island attached to the screen's top edge.
    internal static void ShowAtTopCenter(Window window)
    {
        if (Current is not { } display) { window.Show(); return; }
        var screen = display.Geometry.Screen;
        var bounds = new MotionBounds(screen.X + (screen.Width - window.Width) / 2, screen.Y, window.Width, window.Height);
        window.Left = bounds.X; window.Top = bounds.Y;
        window.Show();
        // WPF can choose the initial position using a different monitor's DPI.
        NativeWindowBounds.ApplyPixels(window, new(bounds.X * display.Scale, bounds.Y * display.Scale,
            bounds.Width * display.Scale, bounds.Height * display.Scale));
    }

    // A spring or shadow can extend beyond the monitor. Crop its transparent canvas
    // in layout coordinates so the visible pixels stay aligned with the island.
    internal MotionBounds ClipCanvas(MotionBounds canvas)
    {
        var screen = Geometry.Screen;
        var clipped = Rect.Intersect(new(canvas.X, canvas.Y, canvas.Width, canvas.Height),
            new(screen.X, screen.Y, screen.Width, screen.Height));
        if (clipped.IsEmpty || clipped.Width <= 0 || clipped.Height <= 0)
        {
            // WPF must finish the render callback so the check can close its windows.
            // Keep the empty surface on the monitor until the runner reports the failure.
            failure ??= $"Island canvas {canvas} missed {Monitor.DeviceName} {Monitor.Bounds}.";
            return new(screen.X, screen.Y, 1 / Scale, 1 / Scale);
        }
        return new(clipped.X, clipped.Y, clipped.Width, clipped.Height);
    }

    private nint BeforeWindow(int code, nint hwnd, nint data)
    {
        const int createWindow = 3, activate = 5, setFocus = 9;
        if ((code == activate || code == setFocus) && hwnd != 0 &&
            GetWindowThreadProcessId(hwnd, out uint owner) != 0 && owner == Environment.ProcessId) return 1;
        if (code == createWindow)
        {
            nint pointer = Marshal.ReadIntPtr(data); // CBT_CREATEWND.lpcs
            var create = Marshal.PtrToStructure<CreateStruct>(pointer);
            if (create.TopLevel)
            {
                Fit(ref create.X, ref create.Y, ref create.Width, ref create.Height);
                Marshal.StructureToPtr(create, pointer, false);
            }
        }
        return CallNextHookEx(0, code, hwnd, data);
    }

    // WPF replaces its initial window procedure on its first message. Attach after
    // WM_NCCREATE so its replacement cannot discard our placement guard.
    private nint BeforeMessage(int code, nint wparam, nint data)
    {
        if (code >= 0 && Marshal.ReadInt32(data, 2 * IntPtr.Size) == 1 /* WM_CREATE */)
        {
            var message = Marshal.PtrToStructure<CallWindowMessage>(data);
            var create = Marshal.PtrToStructure<CreateStruct>(message.LParam);
            if (create.TopLevel)
            {
                if (!SetWindowSubclass(message.Window, subclass, 1, 0))
                {
                    Console.Error.WriteLine($"Could not guard a new window on {Monitor.DeviceName}.");
                    Environment.Exit(1);
                }
                // WS_EX_NOACTIVATE also keeps unowned fixtures off the user's taskbar.
                SetWindowLongPtr(message.Window, -20, (nint)((create.ExStyle | 0x08000000) & ~0x40000u));
            }
        }
        return CallNextHookEx(0, code, wparam, data);
    }

    private nint WindowProc(nint hwnd, uint message, nint wparam, nint lparam, nuint id, nuint reference)
    {
        const uint changing = 0x46, changed = 0x47, destroy = 0x82;
        if (message == destroy) RemoveWindowSubclass(hwnd, subclass, id);
        if (message == changed) VerifyBounds(hwnd);
        if (message == 0x18 /* WM_SHOWWINDOW */ && wparam != 0) VerifyBounds(hwnd, showing: true);
        nint result = DefSubclassProc(hwnd, message, wparam, lparam);
        if (message == 0x007C /* WM_STYLECHANGING */ && (int)wparam == -20)
        {
            // WPF may update the extended style again when it shows the window.
            int style = Marshal.ReadInt32(lparam, sizeof(int));
            Marshal.WriteInt32(lparam, sizeof(int), (style | 0x08000000) & ~0x40000);
        }
        // WPF can recenter on the cursor's monitor or reposition a popup after HWND creation.
        // Fit the final proposal, after default non-client sizing but before USER applies it.
        if (message == changing && GetWindowRect(hwnd, out var old))
        {
            var pos = Marshal.PtrToStructure<WindowPos>(lparam);
            const uint noSize = 1, noMove = 2;
            int x = (pos.Flags & noMove) == 0 ? pos.X : old.Left, y = (pos.Flags & noMove) == 0 ? pos.Y : old.Top;
            if (x == -32000 && y == -32000 && IsIconic(hwnd)) return result;
            int width = (pos.Flags & noSize) == 0 ? pos.Width : old.Right - old.Left;
            int height = (pos.Flags & noSize) == 0 ? pos.Height : old.Bottom - old.Top;
            int left = x, top = y, w = width, h = height;
            Fit(ref x, ref y, ref width, ref height);
            if (x != left || y != top) { pos.X = x; pos.Y = y; pos.Flags &= ~noMove; }
            if (w != width || h != height) { pos.Width = width; pos.Height = height; pos.Flags &= ~noSize; }
            Marshal.StructureToPtr(pos, lparam, false);
        }
        return result;
    }

    private void Fit(ref int x, ref int y, ref int width, ref int height)
    {
        var b = Monitor.Bounds;
        width = Math.Clamp(width == int.MinValue ? (b.Right - b.Left) / 2 : width, 0, b.Right - b.Left);
        height = Math.Clamp(height == int.MinValue ? (b.Bottom - b.Top) / 2 : height, 0, b.Bottom - b.Top);
        if (x >= b.Right || (long)x + width < b.Left || y >= b.Bottom || (long)y + height < b.Top)
        {
            var work = Monitor.Work;
            x = work.Left + (work.Right - work.Left - width) / 2;
            y = work.Top + (work.Bottom - work.Top - height) / 2;
        }
        x = Math.Clamp(x, b.Left, b.Right - width);
        y = Math.Clamp(y, b.Top, b.Bottom - height);
    }

    private void Observe(nint hook, uint kind, nint hwnd, int objectId, int childId, uint thread, uint time)
    {
        if (kind == 3) failure ??= "A presentation window took the foreground.";
        if (kind is 0x8002 or 0x800B && objectId == 0 && childId == 0 && GetAncestor(hwnd, 2) == hwnd)
            VerifyBounds(hwnd);
    }

    private void VerifyBounds(nint hwnd, bool showing = false)
    {
        if ((showing || IsWindowVisible(hwnd)) && !IsIconic(hwnd) && GetWindowRect(hwnd, out var rect) && rect.Valid && !Monitor.Bounds.Contains(rect))
            failure ??= $"Window 0x{hwnd:X} had bounds {rect} outside {Monitor.DeviceName} {Monitor.Bounds}.";
    }

    internal string? TakeFailure()
    {
        var message = failure;
        failure = null;
        return message;
    }

    // Called by awaited test code, outside the render and HWND callbacks.
    internal void ThrowIfFailed()
    {
        if (failure != null) throw new InvalidOperationException(failure);
    }

    internal int ExitCode(int code)
    {
        if (failure == null) return code;
        Console.Error.WriteLine("FAIL " + failure);
        return 1;
    }

    [StructLayout(LayoutKind.Sequential)] private struct CreateStruct
    {
        public nint Params, Instance, Menu, Parent;
        public int Height, Width, Y, X, Style;
        public nint Name, Class;
        public uint ExStyle;
        internal readonly bool TopLevel => (Style & 0x40000000 /* WS_CHILD */) == 0 && Parent != -3 /* HWND_MESSAGE */;
    }
    [StructLayout(LayoutKind.Sequential)] private struct CallWindowMessage
    {
        public nint LParam, WParam;
        public uint Message;
        public nint Window;
    }
    [StructLayout(LayoutKind.Sequential)] private struct WindowPos
    {
        public nint Window, After;
        public int X, Y, Width, Height;
        public uint Flags;
    }
    private delegate nint HookProc(int code, nint hwnd, nint data);
    private delegate nint SubclassProc(nint hwnd, uint message, nint wparam, nint lparam, nuint id, nuint reference);
    private delegate void WinEvent(nint hook, uint kind, nint hwnd, int objectId, int childId, uint thread, uint time);
    [DllImport("user32.dll", EntryPoint = "SetWindowsHookExW", SetLastError = true)] private static extern nint SetWindowsHookEx(int kind, HookProc callback, nint module, uint thread);
    [DllImport("user32.dll")] private static extern nint CallNextHookEx(nint hook, int code, nint hwnd, nint data);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(nint hwnd, int index, nint value);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint x, out uint y);
    [DllImport("comctl32.dll")] private static extern bool SetWindowSubclass(nint hwnd, SubclassProc proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool RemoveWindowSubclass(nint hwnd, SubclassProc proc, nuint id);
    [DllImport("comctl32.dll")] private static extern nint DefSubclassProc(nint hwnd, uint message, nint wparam, nint lparam);
    [DllImport("user32.dll")] private static extern bool IsIconic(nint hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint hwnd, out ScreenRectangle rect);
    [DllImport("user32.dll")] private static extern nint GetAncestor(nint hwnd, uint flags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint hwnd, out uint pid);
    [DllImport("user32.dll", SetLastError = true)] private static extern nint SetWinEventHook(uint first, uint last, nint module, WinEvent callback, uint process, uint thread, uint flags);
}
