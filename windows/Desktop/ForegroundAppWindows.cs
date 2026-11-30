using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace CodexPacer.Windows;

internal sealed record AvoidanceApp(string Path, string Name);

internal sealed class ForegroundAppWindows
{
    private (IntPtr Window, uint Process) lastExternal, lastHost;

    internal bool Overlaps(ScreenRectangle island, DesktopPreferences preferences)
    {
        if (!island.Valid) return false;
        IntPtr window = GetForegroundWindow();
        uint process = ProcessId(window);
        if (process == Environment.ProcessId)
        {
            // Opening Pacer's settings or island keeps following the last external window.
            (window, process) = lastExternal;
            if (ProcessId(window) != process) return false;
        }
        else lastExternal = (window, process);
        if (process == 0 || IsShell(window) || IsIconic(GetAncestor(window, 3))) { lastHost = default; return false; }

        IntPtr owner = GetWindow(window, 4); // GW_OWNER
        bool tool = IsTool(window);
        if (owner == IntPtr.Zero && !tool && IsVisible(window)) lastHost = (window, process);
        else if (lastHost.Process != process) lastHost = default;

        bool Covers(IntPtr candidate)
        {
            if (!IsVisible(candidate) || !WindowBounds(candidate).Intersects(island)) return false;
            uint pid = ProcessId(candidate);
            return pid != Environment.ProcessId && AppAvoidancePolicy.Matches(preferences, Executable(pid));
        }

        if (Covers(window)) return true;
        // A floating tool may belong to another process. Match the actual owner's executable and bounds.
        for (IntPtr next = owner; next != IntPtr.Zero; next = GetWindow(next, 4))
        {
            if (IsShell(next) || IsIconic(next)) return false;
            if (Covers(next)) return true;
        }
        // Some detached tool windows do not set GW_OWNER. Only reuse a verified main window from this process.
        return tool && owner == IntPtr.Zero && lastHost.Process == process && ProcessId(lastHost.Window) == process && Covers(lastHost.Window);
    }

    internal static IReadOnlyList<AvoidanceApp> ListApplications()
    {
        var apps = new Dictionary<string, AvoidanceApp>(StringComparer.OrdinalIgnoreCase);
        EnumWindows((window, _) =>
        {
            uint process = ProcessId(window);
            if (process == 0 || process == Environment.ProcessId || !IsVisible(window) || IsTool(window) || IsShell(window)) return true;
            if (GetWindowTextLength(window) == 0) return true;
            string? path = Executable(process);
            if (path == null || apps.ContainsKey(path)) return true;
            string name = Path.GetFileNameWithoutExtension(path);
            try
            {
                string? description = FileVersionInfo.GetVersionInfo(path).FileDescription;
                if (!string.IsNullOrWhiteSpace(description)) name = description;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or Win32Exception) { }
            apps.Add(path, new(path, name));
            return true;
        }, IntPtr.Zero);
        return apps.Values.OrderBy(app => app.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
    }

    private static uint ProcessId(IntPtr window)
    {
        if (window == IntPtr.Zero) return 0;
        GetWindowThreadProcessId(window, out uint process);
        return process;
    }

    private static string? Executable(uint process)
    {
        using var handle = OpenProcess(0x1000, false, process); // PROCESS_QUERY_LIMITED_INFORMATION
        if (handle.IsInvalid) return null;
        var path = new StringBuilder(512);
        int length = path.Capacity;
        if (QueryFullProcessImageName(handle, 0, path, ref length)) return path.ToString();
        if (Marshal.GetLastPInvokeError() != 122) return null; // ERROR_INSUFFICIENT_BUFFER
        length = path.EnsureCapacity(32768);
        return QueryFullProcessImageName(handle, 0, path, ref length) ? path.ToString() : null;
    }

    private static bool IsShell(IntPtr window)
    {
        var name = new StringBuilder(64);
        GetClassName(window, name, name.Capacity);
        return name.ToString() is "Progman" or "WorkerW" or "Shell_TrayWnd" or "Shell_SecondaryTrayWnd";
    }

    private static bool IsTool(IntPtr window) => (GetWindowLongPtr(window, -20).ToInt64() & 0x80) != 0; // WS_EX_TOOLWINDOW
    private static bool IsVisible(IntPtr window) => IsWindowVisible(window) && !IsIconic(window)
        && DwmGetWindowAttribute(window, 14, out int cloaked, sizeof(int)) == 0 && cloaked == 0;

    private static ScreenRectangle WindowBounds(IntPtr window)
    {
        // DWM supplies physical screen pixels without the invisible resize border. The PerMonitorV2
        // fallback shares the coordinate space of the island's normal collapsed bounds.
        if (DwmGetWindowAttribute(window, 9, out ScreenRectangle bounds, Marshal.SizeOf<ScreenRectangle>()) == 0) return bounds;
        return GetWindowRect(window, out bounds) ? bounds : default;
    }

    private delegate bool EnumCallback(IntPtr window, IntPtr value);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr value);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window, uint command);
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window, uint flags);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr window, int index);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder name, int count);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextLength(IntPtr window);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out ScreenRectangle bounds);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(IntPtr window, uint attribute, out ScreenRectangle bounds, int size);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(IntPtr window, uint attribute, out int value, int size);
    [DllImport("kernel32.dll")] private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, uint process);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder name, ref int count);
}
