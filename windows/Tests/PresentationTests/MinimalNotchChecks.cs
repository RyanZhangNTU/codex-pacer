using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using CodexPacer.Windows;
using Pixel = System.Drawing.Point;

internal static class MinimalNotchChecks
{
    internal static async Task Run(string output, bool interactive)
    {
        await using var engine = new EngineClient();
        var island = new IslandWindow(engine, true, false, animationOverride: false) { AllowClose = true, ShowActivated = false };
        Pixel original = System.Windows.Forms.Cursor.Position;
        var preferences = new DesktopPreferences { DisplayMode = "floating", IslandAppearance = "classic", MinimalNotch = true,
            IslandExpandMode = "click", IslandPositionPerDisplay = false, IslandPlacement = new(IslandEdge.Free, .5, .5) };
        try
        {
            island.ApplyPreferences(preferences);
            island.ReceiveSnapshot(Snapshot(1));
            island.Show();
            foreach (var edge in new[] { IslandEdge.Free, IslandEdge.Left, IslandEdge.Right, IslandEdge.Bottom, IslandEdge.Top })
            {
                island.ApplyPreferences(preferences with { IslandPlacement = new(edge, .5, .5) });
                await island.WaitForPresentationAsync();
                bool side = edge is IslandEdge.Left or IslandEdge.Right;
                var actual = island.VisibleScreenBounds;
                var normal = island.NormalCollapsedBounds;
                var dpi = VisualTreeHelper.GetDpi(island);
                Check(island.IsMinimalNotch && Math.Abs(actual.Width - (side ? 4.5 : 44) * dpi.DpiScaleX) < 2
                    && Math.Abs(actual.Height - (side ? 44 : 4.5) * dpi.DpiScaleY) < 2, $"The {edge} notch has its physical size at the island DPI ({actual})");
                double delta = edge switch
                {
                    IslandEdge.Left => actual.Left - normal.Left, IslandEdge.Right => actual.Right - normal.Right,
                    IslandEdge.Top => actual.Top - normal.Top, IslandEdge.Bottom => actual.Bottom - normal.Bottom,
                    _ => Math.Max(Math.Abs((actual.Left + actual.Right - normal.Left - normal.Right) / 2),
                        Math.Abs((actual.Top + actual.Bottom - normal.Top - normal.Bottom) / 2))
                };
                Check(Math.Abs(delta) <= 2, $"The {edge} notch preserves its normal bar's anchor ({delta:0.0}px)");
            }
            island.ApplyPreferences(preferences);
            await island.WaitForPresentationAsync();
            island.ReceiveSnapshot(Snapshot(2, "approval", "input"));
            await island.WaitForPresentationAsync();
            Check(!island.IsMinimalNotch && island.VisibleHeight > 5, "Two requests restore the ordinary collapsed task status");
            island.ReceiveSnapshot(Snapshot(3, "input")); await island.WaitForPresentationAsync();
            Check(!island.IsMinimalNotch, "After the first request resolves the remaining request still has priority");
            island.ReceiveSnapshot(Snapshot(4)); await island.WaitForPresentationAsync();
            Check(island.IsMinimalNotch, "Resolving the last request restores the user's line");
            if (interactive)
            {
                await CheckPointerAndForeground(island, preferences);
                await CheckPinnedAndFullscreen(island, preferences);
            }
            File.WriteAllText(Path.Combine(output, interactive ? "minimal-interaction.json" : "minimal-presentation.json"),
                JsonSerializer.Serialize(new { placements = 5, pendingTasks = 2, nativeInput = interactive, foregroundAvoidance = interactive }));
            Console.WriteLine($"PASS minimal notch placements, attention transitions and restoration (native input: {interactive})");
        }
        finally
        {
            island.Close();
            if (interactive) System.Windows.Forms.Cursor.Position = original;
        }
    }

    private static async Task CheckPointerAndForeground(IslandWindow island, DesktopPreferences preferences)
    {
        GetWindowThreadProcessId(GetForegroundWindow(), out uint foreground);
        if (foreground != 0)
        {
            using var process = Process.GetProcessById((int)foreground);
            if (process.ProcessName.Equals("LockApp", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("Windows is locked. Unlock this session to run the minimal native pointer checks.");
        }
        var monitor = island.SelectedDisplay.Display ?? throw new InvalidOperationException("Interactive minimal test requires a selected display");
        var work = monitor.Work;
        var hwnd = new WindowInteropHelper(island).Handle;
        Pixel away = new(work.Left + 4, work.Bottom - 4);
        Move(away);
        await using var fixture = await DisplayWindowChecks.Fixture.Start(ordinary: true);
        var center = Center(island);
        var covering = new ScreenRectangle(center.X - 110, center.Y - 75, center.X + 110, center.Y + 75);
        await fixture.Bounds(covering);
        await PresentationWait.UntilAsync(() => GetWindowRect(fixture.Handle, out var rect) && rect == covering,
            "The ordinary window must reach its requested physical screen rectangle");
        await fixture.Send("activate");
        if (GetForegroundWindow() != fixture.Handle)
            Click(new(covering.Left + 12, covering.Bottom - 12), fixture.Handle);
        await PresentationWait.UntilAsync(() => GetForegroundWindow() == fixture.Handle, "The ordinary fixture must have foreground permission");
        await fixture.Send("ordinary");
        Check(GetForegroundWindow() == fixture.Handle, "The fixture remains the foreground app after dropping its temporary topmost flag");
        Move(away);

        string path = Path.Combine(AppContext.BaseDirectory, "Pacer.PresentationTests.exe");
        var automatic = preferences with { MinimalNotch = false, AutoAvoidApps = true, AvoidBrowsers = false, AvoidAppPaths = [path] };
        island.ApplyPreferences(automatic with { AutoAvoidApps = false });
        await PresentationWait.UntilAsync(() => !island.IsMinimalNotch, "Overlapping applications leave the default bar alone before opt-in");
        island.ApplyPreferences(automatic);
        await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "The selected ordinary app overlaps the normal bar");
        await fixture.Bounds(new(work.Left + 5, work.Top + 5, work.Left + 135, work.Top + 95));
        await PresentationWait.UntilAsync(() => !island.IsMinimalNotch, "Moving the foreground app clear restores ordinary status");
        var normal = island.NormalCollapsedBounds;
        // Cover the ordinary bar's left end, leaving every pixel of its centered line free.
        int leftEnd = (normal.Left + center.X - (int)Math.Ceiling(22 * VisualTreeHelper.GetDpi(island).DpiScaleX)) / 2;
        Check(leftEnd > normal.Left, "Fixture needs an ordinary bar wider than the line");
        var partial = new ScreenRectangle(Math.Max(work.Left, normal.Left - 100), normal.Top - 12, leftEnd, normal.Bottom + 12);
        await fixture.Bounds(partial);
        await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "An overlap confined to the end of the ordinary bar still triggers avoidance");
        await island.WaitForPresentationAsync();
        Check(island.VisibleScreenBounds.Left > partial.Right, "The shrunken line is outside the overlapping foreground window");
        await fixture.Bounds(partial with { Left = partial.Left + 3 });
        await Task.Delay(650); // More than two observer refresh intervals.
        Check(island.IsMinimalNotch && island.NormalCollapsedBounds == normal, "Unrelated changes while partially overlapped must not unshrink the line");
        await fixture.Bounds(covering); await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "Moving it back restores avoidance");
        island.ApplyPreferences(automatic with { AvoidAppPaths = [] });
        await PresentationWait.UntilAsync(() => !island.IsMinimalNotch, "Removing a selected app clears avoidance while it is still foreground");
        island.ApplyPreferences(preferences with { IslandExpandMode = "hover" }); await island.WaitForPresentationAsync();

        await CheckHoverLineInput(island, fixture, away);
        island.ApplyPreferences(preferences); await island.WaitForPresentationAsync();
        center = Center(island);
        Move(center); await Task.Delay(650);
        Check(!island.IsExpandedForAutomation, "Click mode ignores dwell");
        int before = await fixture.Clicks();
        Click(center, hwnd);
        await PresentationWait.UntilAsync(() => island.IsExpandedForAutomation, "In click mode the visible notch opens the island");
        Check(await fixture.Clicks() == before, "The underlying fixture never receives the island's own click");
        Move(away);
    }

    internal static async Task CheckHoverLineInput(IslandWindow island, DisplayWindowChecks.Fixture fixture, Pixel away)
    {
        var center = Center(island);
        int before = await fixture.Clicks();
        Click(center, fixture.Handle);
        Move(away);
        await Task.Delay(130);
        Check(await fixture.Clicks() == before + 1 && !island.IsExpandedForAutomation, "A quick click on the visible line reaches the underlying application exactly once");
        Move(center); await Task.Delay(160); Move(away); await Task.Delay(150);
        Check(!island.IsExpandedForAutomation, "Brief hover leaves the notch collapsed");
        Move(center); await Task.Delay(150); Check(!island.IsExpandedForAutomation, "Leaving resets the continuous dwell");
        await PresentationWait.UntilAsync(() => island.IsExpandedForAutomation, "Continuous dwell opens the island");
        await island.WaitForPresentationAsync();
        // Enter the actual expanded body; the old line's centre can be outside it when it opens upward.
        Move(Center(island));
        await PresentationWait.UntilAsync(() => island.IsMouseOver, "The expanded body must receive the pointer before it leaves");
        Move(away); await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "Leaving the expanded panel restores the line");
    }

    private static async Task CheckPinnedAndFullscreen(IslandWindow island, DesktopPreferences preferences)
    {
        island.ApplyPreferences(preferences);
        island.CollapseForAutomation();
        await island.WaitForPresentationAsync();
        var line = (Button)island.FindName("MinimalAction");
        var action = UIElementAutomationPeer.CreatePeerForElement(line);
        Check(line.IsVisible && line.Focusable && line.IsTabStop && AutomationProperties.GetName(line).Length > 0
            && action?.GetPattern(PatternInterface.Invoke) is IInvokeProvider, "The line exposes a named, keyboard-focusable action");
        await using var fullscreen = await DisplayWindowChecks.Fixture.Start();
        await PresentationWait.UntilAsync(() => island.FullscreenSuppressed && !island.IsVisible,
            "An active fullscreen window suppresses even the collapsed minimal line");
        island.ApplyPreferences(preferences with { ShowInFullscreen = true });
        await PresentationWait.UntilAsync(() => island.IsVisible && island.IsMinimalNotch, "Showing above fullscreen restores the line");
        var pattern = (IExpandCollapseProvider)UIElementAutomationPeer.CreatePeerForElement(island)!.GetPattern(PatternInterface.ExpandCollapse)!;
        pattern.Expand(); // This is the same explicit reveal/pin used by a tray or accessibility client.
        await island.WaitForPresentationAsync();
        Check(!island.IsMinimalNotch && pattern.ExpandCollapseState == ExpandCollapseState.Expanded, "A pinned panel has priority over minimal mode");
        island.ApplyPreferences(preferences);
        await PresentationWait.UntilAsync(() => island.FullscreenSuppressed, "Fullscreen hide policy still hides the pinned panel");
        await fullscreen.Send("hide");
        await PresentationWait.UntilAsync(() => island.IsVisible && island.IsExpandedForAutomation, "Fullscreen exit restores the pinned panel");
        pattern.Collapse();
        await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "Closing the pinned panel restores the line");
        await fullscreen.Send("show");
        await PresentationWait.UntilAsync(() => island.FullscreenSuppressed, "Fullscreen policy hides the line a second time");
        island.AllowClose = false;
        try { island.Close(); }
        finally { island.AllowClose = true; }
        await fullscreen.Send("hide"); await Task.Delay(650);
        Check(!island.IsVisible, "Fullscreen exit cannot reopen a manually closed minimal island");
    }

    private static EngineSnapshot Snapshot(ulong sequence, params string[] attention)
    {
        var rows = attention.Select(kind => new EngineTaskRow("qa-" + kind, kind == "approval" ? "codex" : "claude",
            "Synthetic " + kind, "Waiting", null, null, null, "waitingForInput", kind == "approval" ? "hand.raised" : "questionmark.bubble",
            kind, "Demo", null, null, false, null, null, 0, false, false, false, null, false)).ToArray();
        var tasks = rows.Select(row => new EngineTask(row.Id, row.Provider, null, null, null, row.Title, "local", null,
            row.Phase, "unknown", row.Status, row.Model, null, null, null, false, false, null, null, false, false, null, null)).ToArray();
        var requests = rows.Select(row => new EngineRequest(row.Id + "-request", row.Provider, row.Id, row.Attention!, row.Title, 0)).ToArray();
        var header = new EngineHeader(rows.Length, null, new Dictionary<string, int>(), attention.FirstOrDefault(), null, null, false);
        return new(1, "snapshot", sequence, true, 0, tasks, requests, [], [], [], 0, rows.Length, null, false,
            Presentation: new(rows, 3, 3, 1, header));
    }

    private static Pixel Center(IslandWindow island)
    {
        var frame = island.VisibleScreenBounds;
        return new((int)(frame.X + frame.Width / 2), (int)(frame.Y + frame.Height / 2));
    }
    private static void Move(Pixel point) => System.Windows.Forms.Cursor.Position = point;
    internal static void Click(Pixel point, IntPtr target)
    {
        Move(point);
        IntPtr hit = WindowFromPoint(point);
        Check(System.Windows.Forms.Cursor.Position == point && hit != IntPtr.Zero && GetAncestor(hit, 2) == target,
            $"Only click when the owned test window is under the pointer ({point}, expected {target}, actual {hit}, root {GetAncestor(hit, 2)}, foreground {GetForegroundWindow()})");
        var inputs = new[] { new Input { Mouse = new() { Flags = 2 } }, new Input { Mouse = new() { Flags = 4 } } };
        Check(SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Input>()) == inputs.Length, "Windows must deliver both owned mouse events");
    }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    [StructLayout(LayoutKind.Sequential)] private struct Input { internal uint Type; internal MouseInput Mouse; }
    [StructLayout(LayoutKind.Sequential)] private struct MouseInput { internal int X, Y; internal uint Data, Flags, Time; internal UIntPtr Extra; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Pixel point);
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window, uint flags);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out ScreenRectangle bounds);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", SetLastError = true)] private static extern uint SendInput(uint count, Input[] input, int size);
}
