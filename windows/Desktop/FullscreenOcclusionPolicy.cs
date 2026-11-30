using System;
using System.Collections.Generic;
using System.IO;

namespace CodexPacer.Windows;

internal readonly record struct ScreenRectangle(int Left, int Top, int Right, int Bottom)
{
    internal bool Valid => Right > Left && Bottom > Top;
    internal bool Contains(ScreenRectangle other) => Valid && other.Valid && Left <= other.Left && Top <= other.Top && Right >= other.Right && Bottom >= other.Bottom;
    internal bool Intersects(ScreenRectangle other) => Valid && other.Valid && Left < other.Right && Right > other.Left && Top < other.Bottom && Bottom > other.Top;
}

internal static class AppAvoidancePolicy
{
    private static readonly HashSet<string> Browsers = new(StringComparer.OrdinalIgnoreCase)
    {
        "chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "vivaldi.exe", "opera.exe", "arc.exe", "zen.exe",
        "chromium.exe", "librewolf.exe", "floorp.exe", "waterfox.exe", "duckduckgo.exe", "360se.exe",
        "360chrome.exe", "qqbrowser.exe", "sogouexplorer.exe", "quark.exe"
    };

    internal static bool IsBrowser(string executablePath) => Browsers.Contains(Path.GetFileName(executablePath));

    internal static bool Matches(DesktopPreferences preferences, string? path)
    {
        if (!preferences.AutoAvoidApps || string.IsNullOrEmpty(path) || !Path.IsPathFullyQualified(path)) return false;
        if (preferences.AvoidBrowsers && IsBrowser(path)) return true;
        foreach (string selected in preferences.AvoidAppPaths)
            if (string.Equals(path, selected, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }
}

// A transparent overlay may leave the island visible. Only a complete,
// opaque cover above this HWND suspends cosmetic animation.
internal static class FullscreenOcclusionPolicy
{
    internal static bool Covers(ScreenRectangle window, ScreenRectangle monitor, ScreenRectangle island,
        bool above, bool visible, bool cloaked, bool layered, bool noRedirection, bool regionContainsIsland)
        => above && visible && !cloaked && !layered && !noRedirection && regionContainsIsland
            && window.Contains(monitor) && window.Contains(island);
}

internal readonly record struct FullscreenCandidate(ScreenRectangle Bounds, ScreenRectangle Client,
    bool Visible, bool Minimized, bool Cloaked, bool Layered, bool ToolWindow, bool OwnProcess, bool Shell, bool RegionContainsMonitor);

internal readonly record struct FullscreenObservation(IntPtr Application, bool AboveContent, bool Occluded, ScreenRectangle Monitor, bool AvoidingApp = false)
{
    internal bool HasApplication => Application != IntPtr.Zero;
}

internal static class FullscreenDisplayPolicy
{
    internal static bool IsApplication(FullscreenCandidate value, ScreenRectangle monitor)
        => value.Visible && !value.Minimized && !value.Cloaked && !value.Layered && !value.ToolWindow && !value.OwnProcess && !value.Shell
            && value.RegionContainsMonitor && value.Bounds.Contains(monitor) && value.Client.Contains(monitor);
    internal static bool Visible(bool requested, bool showAbove, bool fullscreen) => requested && (showAbove || !fullscreen);
}
