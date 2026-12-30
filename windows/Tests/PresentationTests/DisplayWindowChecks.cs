using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;
using Microsoft.Win32;

internal static class DisplayWindowChecks
{
    internal static async Task Run(string output)
    {
        using var native = new WindowsDisplayTopology(action => Application.Current.Dispatcher.BeginInvoke(action));
        var main = PresentationTestDisplay.Current?.Monitor ?? native.Current.First(value => value.Primary);
        var measured = new List<object>();
        foreach (string appearance in new[] { "classic", "liquidGlass" })
        {
            await using var engine = new DisplayEngine();
            var window = new IslandWindow(engine.Client, true, false, animationOverride: true) { ShowActivated = false };
            try
            {
                var preference = new DesktopPreferences { IslandAppearance = appearance, DisplayMode = "floating" };
                window.ApplyPreferences(preference); window.Show();
                await engine.Start();
                window.Reveal(); await Settle(window, $"Revealing the {appearance} island before fullscreen");
                ulong sequence = engine.Client.LatestSnapshot!.Sequence;
                await using var fixture = await Fixture.Start();
                await Until(() => window.FullscreenSuppressed && !window.IsVisible, "Fullscreen-off must hide the island");
                Check(Surfaces(window).All(value => !IsWindowVisible(value)), "Fullscreen-off hides every native decoration");
                var hwnd = new WindowInteropHelper(window).Handle;
                int checks = window.TopmostChecks, raises = window.TopmostRaiseAttempts;
                FullscreenFixture.SetZOrder(hwnd, new(-2)); // HWND_NOTOPMOST
                SendResume(hwnd);
                await Until(() => window.TopmostChecks > checks, "A hidden island still observes window changes");
                Check(window.FullscreenSuppressed && !IsWindowVisible(hwnd) && NativeWindowBounds.IsTopmost(hwnd) == false
                    && window.TopmostRaiseAttempts == raises, "A topmost check must leave a fullscreen-hidden island down");
                await Task.Delay(600);
                Check(!window.IsVisible && window.IsExpandedForAutomation && engine.Client.LatestSnapshot!.Sequence == sequence,
                    "Detection continues while hidden without flashing, collapsing or reconfiguring the engine");
                window.ApplyPreferences(preference with { ShowInFullscreen = true });
                await Until(() => window.IsVisible && Above(Surfaces(window), fixture.Handle), "Fullscreen-on must lift all island surfaces above the application");
                Check(!window.FullscreenRaiseFailed && !window.IsActive && GetForegroundWindow() != new WindowInteropHelper(window).Handle,
                    "Raising never activates the island");
                var visible = window.VisibleScreenBounds;
                Check(WindowFromPoint(new((int)(visible.X + visible.Width / 2), (int)(visible.Y + visible.Height / 2))) == new WindowInteropHelper(window).Handle,
                    "The visible island retains its input surface");
                Check(WindowFromPoint(new((int)visible.Right + 8, (int)visible.Top + 6)) == fixture.Handle, "Outside the island still hits the synthetic fullscreen app");
                await CheckFullscreenRetake(window, fixture, hwnd, preference, checkBackoff: appearance == "liquidGlass");
                window.ApplyPreferences(preference);
                await Until(() => !window.IsVisible, "Turning the option off hides an already visible island");
                await fixture.Send("minimize");
                await Until(() => window.IsVisible, "Minimizing fullscreen restores the island");
                await fixture.Send("show"); await Until(() => !window.IsVisible, "Restoring fullscreen reapplies the saved off policy");
                window.Close(); // A user close while policy-hidden must stay hidden.
                await fixture.Send("hide"); await Task.Delay(600);
                Check(!window.IsVisible, "Fullscreen exit cannot resurrect a manually closed island");
                window.Reveal(); await Until(() => window.IsVisible, "An explicit reveal restores requested visibility");
                Check(!window.IsActive, "Fullscreen exit and explicit restoration keep nonactivation");
                measured.Add(new { appearance, scale = VisualTreeHelper.GetDpi(window).DpiScaleX, hideRestore = true, aboveAllSurfaces = true, outsideHit = true, activated = false });
            }
            finally { window.AllowClose = true; window.Close(); }
        }
        await CheckTopmost(main);
        await CheckTopology(main);
        await CheckPlacesPerDisplay(main);
        await CheckTaskbarPlace(main);
        await CheckExpansionAnchor();
        File.WriteAllText(Path.Combine(output, "display-acceptance.json"), JsonSerializer.Serialize(new
        { syntheticOnly = true, physicalMonitorCount = PresentationTestDisplay.Current == null ? native.Current.Count : System.Windows.Forms.Screen.AllScreens.Length,
            fullscreen = "borderless", styles = measured, injectedTopology = true, windowsClosed = true }, new JsonSerializerOptions { WriteIndented = true }));
        Console.WriteLine("PASS display windows: target topology, disconnect/reconnect, fullscreen off/on, all-surface order, nonactivation, outside hit and restoration");
    }

    private static async Task CheckFullscreenRetake(IslandWindow window, Fixture fixture, IntPtr hwnd,
        DesktopPreferences preference, bool checkBackoff)
    {
        // Start with a fresh budget through the same policy change Settings uses.
        window.ApplyPreferences(preference with { ShowInFullscreen = false });
        window.ApplyPreferences(preference with { ShowInFullscreen = true });
        int raises = window.FullscreenRaiseAttempts, checks = window.TopmostChecks;
        int raisesAtRetake = raises;
        double firstRaiseAt = window.LastFullscreenRaiseAt;
        DispatcherOperation? retake = null;
        bool IslandAbove() => window.IsVisible && Above([.. Surfaces(window), window.DecorationWindowHandle], fixture.Handle);
        bool FixtureAbove() => IsWindowVisible(fixture.Handle) && IsWindowVisible(hwnd) && Above([fixture.Handle], hwnd);
        void RetakeLead()
        {
            Check(FullscreenFixture.RequestRetake(fixture.Handle), "The fullscreen fixture must acknowledge its native raise", Detail);
            Check(FixtureAbove(), "The fullscreen fixture must retake the lead", Detail);
        }
        void Retake(object? sender, DispatcherHookEventArgs args)
        {
            if (retake != null || window.FullscreenRaiseAttempts == raises || !IslandAbove()) return;
            window.Dispatcher.Hooks.OperationCompleted -= Retake;
            // Run before the next ContextIdle observation, even on a slow runner.
            retake = window.Dispatcher.InvokeAsync(() =>
            {
                RetakeLead();
                firstRaiseAt = window.LastFullscreenRaiseAt;
                raisesAtRetake = window.FullscreenRaiseAttempts;
            }, DispatcherPriority.Normal);
        }
        string Detail()
        {
            string Order(IntPtr surface) => !IsWindowVisible(surface) ? "hidden" : Above([surface], fixture.Handle) ? "above" : "below";
            var surfaces = Surfaces(window);
            return $"retake={retake?.Status.ToString() ?? "waiting"}, FullscreenRaiseFailed={window.FullscreenRaiseFailed}, fullscreenRaises={window.FullscreenRaiseAttempts - raises}, "
                + $"raiseWindowAge={window.LastFullscreenRaiseAt - firstRaiseAt:0.000}s, "
                + $"topmostChecks={window.TopmostChecks - checks}, topmostRaises={window.TopmostRaiseAttempts}, topmost={NativeWindowBounds.IsTopmost(hwnd)}, fixtureVisible={IsWindowVisible(fixture.Handle)}, "
                + $"content={Order(hwnd)}, backdrop={Order(surfaces[1])}, badge={Order(surfaces[2])}, stripBadge={Order(surfaces[3])}, decoration={Order(window.DecorationWindowHandle)}";
        }
        window.Dispatcher.Hooks.OperationCompleted += Retake;
        try
        {
            RetakeLead();
            await Until(() => retake != null, "A later fullscreen raise restores the configured island order", Detail);
            await Wait(retake!.Task, "The fullscreen retake dispatcher operation must finish", Detail);
            await Until(() => window.FullscreenRaiseAttempts > raisesAtRetake && IslandAbove(),
                "The island recovers when fullscreen retakes the lead before verification", Detail);

            if (!checkBackoff) return;
            Check(window.FullscreenRaiseAttempts == raises + 2, "The first two fixture retakes each need one raise", Detail);
            RetakeLead();
            await Until(() => window.FullscreenRaiseAttempts >= raises + 3 && IslandAbove(),
                "The third fullscreen raise restores all island surfaces", Detail);
            int checksBeforeBackoff = window.TopmostChecks;
            RetakeLead();
            await Until(() => window.TopmostChecks > checksBeforeBackoff, "The fourth retake must reach an occlusion check", Detail);
            Check(window.FullscreenRaiseAttempts == raises + 3 && FixtureAbove(), "A full budget leaves fullscreen in the lead", Detail);

            // Leave the fixture in front so recovery needs a check without another retake.
            await Until(() => window.FullscreenRaiseAttempts > raises + 3 && IslandAbove(),
                "All island surfaces recover when the oldest fullscreen raise ages out", Detail);
            Check(window.FullscreenRaiseAttempts == raises + 4 && window.LastFullscreenRaiseAt - firstRaiseAt >= 10,
                "The fourth raise must wait at least ten seconds from the first", Detail);
        }
        catch { fixture.Abort(); throw; }
        finally { window.Dispatcher.Hooks.OperationCompleted -= Retake; retake?.Abort(); }
    }

    private static async Task CheckTopmost(DisplayMonitor display)
    {
        await using var fixture = await Fixture.Start(windowed: true);
        const int caption = 0x00C00000;
        Check(NativeWindowBounds.IsTopmost(IntPtr.Zero) == null, "An invalid HWND must report a style read failure");
        Check((GetWindowLongPtr(fixture.Handle, -16).ToInt64() & caption) == caption && NativeWindowBounds.IsTopmost(fixture.Handle) == false,
            "The ordinary cover must have a title bar and belong to the non-topmost band");
        foreach (string appearance in new[] { "classic", "liquidGlass" })
        {
            await using var engine = new DisplayEngine();
            using var presence = new DisplayPresence(observe: false);
            var topology = new MutableDisplayTopology(display);
            double now = 1;
            Func<double>? retryClock = null;
            var window = new IslandWindow(engine.Client, true, false, animationOverride: false, presence: presence,
                displayTopologyFactory: () => topology, presentationClock: () => retryClock?.Invoke() ?? now) { IsHitTestVisible = false, AllowClose = true };
            try
            {
                window.ApplyPreferences(new() { IslandAppearance = appearance, IslandExpandMode = "click" });
                window.Show(); await Settle(window, $"Showing the {appearance} island before topmost repair");
                var hwnd = new WindowInteropHelper(window).Handle;
                void CheckUnowned()
                {
                    long style = GetWindowLongPtr(hwnd, -20).ToInt64();
                    Check(GetWindow(hwnd, 4) == IntPtr.Zero, "The island must have no native owner");
                    Check((style & 0x80) != 0 && (style & 0x40000) == 0 && !window.ShowInTaskbar,
                        "The island must stay a tool window without a taskbar button");
                }
                CheckUnowned();
                Check(IsWindowVisible(hwnd) && NativeWindowBounds.IsTopmost(hwnd) == true, "The island starts visible and topmost");
                window.Hide(); window.Show(); await Settle(window, $"Showing the {appearance} island again");
                CheckUnowned();
                Check(GetWindowRect(fixture.Handle, out var cover) && new Rect(cover.Left, cover.Top, cover.Right - cover.Left,
                    cover.Bottom - cover.Top).IntersectsWith(window.VisibleScreenBounds), "The ordinary cover must overlap the island");
                bool activated = false;
                window.Activated += (_, _) => activated = true;
                int raises = window.TopmostRaiseAttempts;
                async Task Observe(Action trigger)
                {
                    int checks = window.TopmostChecks;
                    trigger();
                    await Until(() => window.TopmostChecks > checks, "The event must reach an occlusion batch");
                }
                void Demote()
                {
                    FullscreenFixture.SetZOrder(hwnd, new(-2)); // HWND_NOTOPMOST
                    Check(IsWindowVisible(hwnd) && NativeWindowBounds.IsTopmost(hwnd) == false, "Demotion clears the native bit on the visible island");
                }
                async Task Restored()
                {
                    await Until(() => NativeWindowBounds.IsTopmost(hwnd) == true, "The island must recover its native topmost bit");
                    raises++;
                    Check(window.TopmostRaiseAttempts == raises, "Each demotion needs exactly one native raise");
                    Check(!window.TopmostRepairPending, "A restored island must have no pending retry");
                    await fixture.Send("top");
                    var decoration = window.DecorationWindowHandle;
                    Check(IsWindowVisible(hwnd) && Above([.. Surfaces(window), decoration], fixture.Handle),
                        "HWND_TOP must leave the ordinary window below the island surfaces");
                    Check(!IsWindowVisible(decoration) || NativeWindowBounds.IsTopmost(decoration) == true,
                        "The island's visible decoration must recover its topmost bit too");
                }
                void StillDown() => Check(NativeWindowBounds.IsTopmost(hwnd) == false && window.TopmostRaiseAttempts == raises,
                    "The island must stay demoted without another raise");

                await Observe(() => SendResume(hwnd));
                Check(window.TopmostRaiseAttempts == raises && !window.TopmostRepairPending, "A healthy island needs no raise or retry on resume");
                Demote(); await Restored();
                await Observe(() => SendResume(hwnd)); // Drain the ordinary window's preceding HWND_TOP.
                uint thread = GetWindowThreadProcessId(hwnd, out _);
                var hidden = new List<IntPtr>();
                Check(EnumThreadWindows(thread, (candidate, _) =>
                {
                    // WPF's hidden window is an ordinary top-level HwndWrapper; skip message-only and IME windows.
                    var name = new StringBuilder(64);
                    if (candidate != hwnd && !IsWindowVisible(candidate) && GetWindow(candidate, 4) == IntPtr.Zero
                        && GetAncestor(candidate, 1) == GetDesktopWindow() && GetClassName(candidate, name, name.Capacity) > 0
                        && name.ToString().StartsWith("HwndWrapper[", StringComparison.Ordinal)) hidden.Add(candidate);
                    return true;
                }, IntPtr.Zero) && hidden.Count > 0, "The island thread must have a hidden, unowned window to demote");
                foreach (var candidate in hidden) FullscreenFixture.SetZOrder(candidate, new(1)); // HWND_BOTTOM
                await Observe(() => SendResume(hwnd));
                Check(NativeWindowBounds.IsTopmost(hwnd) == true && window.TopmostRaiseAttempts == raises,
                    "Moving WPF's hidden window to the bottom must leave the island topmost without a repair");
                if (!PresentationInput.SkipForeground("DisplayWindowChecks.TopmostRepairFocus"))
                    Check(!activated && GetForegroundWindow() != hwnd, "Topmost repair must leave focus off the island");

                now += 11; // Start with the first repair outside the window.
                for (int i = 0; i < 3; i++) { Demote(); await Restored(); }
                await Observe(Demote); StillDown();
                Check(window.TopmostRepairPending, "A fourth demotion must schedule a retry");
                // Ignore the clock advance on unrelated WinEvents until the one-shot timer fires.
                double blockedAt = now;
                retryClock = () => window.TopmostRepairPending ? blockedAt : now;
                now += 11;
                await Restored();
                retryClock = null;
                for (int i = 0; i < 2; i++) { Demote(); await Restored(); }
                await Observe(Demote); StillDown();
                Check(window.TopmostRepairPending, "Filling the next repair window must schedule another retry");
                if (appearance == "classic")
                {
                    presence.Apply(SessionSwitchReason.SessionLock);
                    Check(!window.TopmostRepairPending, "Locking the session must cancel the pending retry");
                    presence.Apply(SessionSwitchReason.SessionUnlock);
                }
                else topology.Set(display with { Work = display.Work with { Bottom = display.Work.Bottom - 1 } });
                await Restored();

                presence.ApplyDisplayState(0);
                await Observe(Demote); StillDown();
                Check(!window.TopmostRepairPending, "The island must have no pending retry while the display is off");
                presence.ApplyDisplayState(1);
                await Restored();
                if (window.GlassVisible)
                {
                    var glass = window.BackdropWindowHandle;
                    int before = window.TopmostRaiseAttempts;
                    FullscreenFixture.SetZOrder(glass, new(-1)); // HWND_TOPMOST
                    Check(Above([glass], hwnd) && NativeWindowBounds.IsTopmost(hwnd) == true,
                        "A reordered backdrop can cover the content without demoting it");
                    await Until(() => Above([hwnd], glass), "The glass must return behind the content");
                    Check(window.BackdropWindowHandle == glass && IsWindowVisible(glass) && window.TopmostRaiseAttempts == before,
                        "Restoring the backdrop must preserve the glass without raising the island");
                }
            }
            finally { window.Close(); }
        }
        Console.WriteLine("PASS unowned island stays topmost when WPF's hidden window moves and recovers across repair windows, presence changes and topology changes");
    }

    internal static async Task CheckExpansionAnchor()
    {
        var origin = PresentationWait.ReferenceScreen().WorkArea;
        var work = new MotionBounds(origin.X, origin.Y, 960, 700);
        foreach (var edge in new[] { IslandEdge.Free, IslandEdge.Left, IslandEdge.Right })
        {
            await using var engine = new DisplayEngine();
            var window = new IslandWindow(engine.Client, true, false, animationOverride: true, screenGeometry: () => (work, work))
                { ShowActivated = false, IsHitTestVisible = false };
            try
            {
                window.ApplyPreferences(new DesktopPreferences
                {
                    // Low enough that three rows open upward: with no service on, the panel holds only the task list.
                    IslandAppearance = "classic", DisplayMode = "floating", IslandPlacement = new(edge, .5, .85)
                });
                window.ReceiveSnapshot(Snapshot(1, 3));
                window.Show();
                window.Reveal();
                await Settle(window, $"Opening the {edge} island with three rows");
                var tall = window.LogicalTarget;
                var frames = new List<MotionBounds>();
                window.FrameApplied += frame => frames.Add(frame.Window);

                window.ReceiveSnapshot(Snapshot(2, 0));
                await Settle(window, $"Removing rows from the upward {edge} panel");
                var shortPanel = window.LogicalTarget;
                double bottom = tall.Y + tall.Height;
                Check(shortPanel.Height < tall.Height && Math.Abs(shortPanel.Y + shortPanel.Height - bottom) <= 1
                    && frames.All(frame => Math.Abs(frame.Y + frame.Height - bottom) <= 1),
                    $"The {edge} island must keep its bottom anchor when an upward panel loses rows ({bottom} to {shortPanel.Y + shortPanel.Height})");

                window.CollapseForAutomation();
                await Settle(window, $"Collapsing the {edge} panel");
                // Higher up, an empty panel opens downward and three rows no longer fit below the bar.
                window.ApplyPreferences(new DesktopPreferences { IslandAppearance = "classic", DisplayMode = "floating", IslandPlacement = new(edge, .5, .7) });
                await Settle(window, $"Moving the collapsed {edge} island");
                window.Reveal();
                double top = window.LogicalTarget.Y;
                frames.Clear();
                window.ReceiveSnapshot(Snapshot(3, 3));
                await Settle(window, $"Adding rows to the downward {edge} panel");
                var grown = window.LogicalTarget;
                Check(Math.Abs(grown.Height - tall.Height) <= 1 && grown.Y + grown.Height <= work.Y + work.Height
                    && grown.Y <= top + 1 && frames.All(frame => frame.Y <= top + 1)
                    && ((ScrollViewer)window.FindName("ExpandedScroll")).ScrollableHeight <= 1,
                    $"The {edge} island must fit every row when more tasks arrive during a downward expansion");

                frames.Clear();
                window.ReceiveSnapshot(Snapshot(4, 0));
                await Settle(window, $"Removing rows from the downward {edge} panel");
                Check(Math.Abs(window.LogicalTarget.Y - grown.Y) <= 1 && frames.All(frame => Math.Abs(frame.Y - grown.Y) <= 1),
                    $"The {edge} island must stay where it moved to fit when the rows disappear again");
            }
            finally { window.AllowClose = true; window.Close(); }
        }
        Console.WriteLine("PASS expansion anchors: free, left and right placements fit the full panel without dropping as task rows change");

        static EngineSnapshot Snapshot(ulong sequence, int count)
        {
            var rows = Enumerable.Range(1, count).Select(index => new EngineTaskRow(
                $"qa-{index}", "codex", $"Demo task {index}", "Thinking", null, null, null, "running",
                "sparkle", null, "Demo", null, null, false, null, null, 0, false, false, false, null, false)).ToArray();
            var header = new EngineHeader(count, null, new Dictionary<string, int>(), null, null, null, false);
            return new(1, "snapshot", sequence, true, 0, [], [], [], [], [], count, 0, null, false,
                Presentation: new(rows, 3, 3, 1, header));
        }
    }
    private static async Task CheckTopology(DisplayMonitor physical)
    {
        int middle = physical.Bounds.Left + (physical.Bounds.Right - physical.Bounds.Left) / 2;
        ScreenRectangle Work(ScreenRectangle bounds) => new(Math.Max(bounds.Left, physical.Work.Left), Math.Max(bounds.Top, physical.Work.Top), Math.Min(bounds.Right, physical.Work.Right), Math.Min(bounds.Bottom, physical.Work.Bottom));
        var lb = physical.Bounds with { Right = middle }; var rb = physical.Bounds with { Left = middle };
        var left = new DisplayMonitor(physical.Handle, "qa-left", "QA Left", "QA1", lb, Work(lb), true);
        var right = new DisplayMonitor(physical.Handle, "qa-right", "QA Right", "QA2", rb, Work(rb), false);
        var topology = new MutableDisplayTopology(left, right);
        await using var engine = new DisplayEngine();
        int pointerX = middle - 1;
        var window = new IslandWindow(engine.Client, true, false, animationOverride: false, displayTopologyFactory: () => topology)
            { IsHitTestVisible = false, ShowActivated = false, ReadPointer = () => (pointerX, physical.Work.Top) };
        try
        {
            var preference = right.Choose(new() { IslandAppearance = "classic", DisplayMode = "floating" });
            window.ApplyPreferences(preference); window.Show();
            await engine.Start();
            window.Reveal(); await Settle(window, "Opening on the selected display"); CheckLocation(right);
            preference = preference with { IslandPlacement = new(IslandEdge.Bottom, .65, 1) };
            window.ApplyPreferences(preference);
            await Settle(window, "Applying the saved bottom edge"); CheckLocation(right);
            topology.Set(left); await Settle(window, "Disconnecting the selected display");
            Check(window.SelectedDisplay.FellBack, "Disconnect reports a temporary fallback"); CheckLocation(left);
            topology.Set(left, right); await Settle(window, "Reconnecting the selected display");
            Check(!window.SelectedDisplay.FellBack && window.SelectedDisplay.Display?.DevicePath == preference.DisplayID, "Reconnect restores the retained identity"); CheckLocation(right);
            var smallerBounds = rb with { Right = rb.Right - (rb.Right - rb.Left) / 4 };
            var resized = right with { Bounds = smallerBounds, Work = Work(smallerBounds) };
            topology.Set(left, resized); await Settle(window, "Resizing the selected display"); CheckLocation(resized);
            topology.Set(left, right);
            await using var fixture = await Fixture.Start(); await fixture.Bounds(lb);
            await Task.Delay(600);
            Check(window.IsVisible, "Fullscreen on a different injected monitor cannot hide the island");
            window.ApplyPreferences(left.Choose(preference));
            await Until(() => !window.IsVisible, "Switching to the fullscreen target applies the off policy");
            window.ApplyPreferences(right.Choose(preference));
            await Until(() => window.IsVisible, "Switching away restores the island on its new target");
            await Settle(window, "Returning to the uncovered display"); CheckLocation(right);
            Check(!window.IsActive, "Topology changes never activate the island");
            window.CollapseForAutomation();
            window.ApplyPreferences(preference with { DisplaySelection = "followPointer", DisplayID = "", DisplayName = "", DisplayX = 0, DisplayY = 0 });
            await Until(() => window.FullscreenSuppressed && !window.IsVisible, "Following onto a fullscreen display applies the off policy");
            pointerX = middle;
            window.FollowPointer();
            await Until(() => window.IsVisible, "A hidden island can follow onto an uncovered display");
            await Settle(window, "Following away from fullscreen"); CheckLocation(right);
            void CheckLocation(DisplayMonitor expected)
            {
                var visible = window.VisibleScreenBounds;
                Check(visible.X >= expected.Bounds.Left - 2 && visible.Right <= expected.Bounds.Right + 2 && visible.Y >= expected.Bounds.Top - 2 && visible.Bottom <= expected.Bounds.Bottom + 2,
                    "The actual visible window follows the injected monitor and work area");
                if (preference.IslandPlacement != null)
                    Check(Math.Abs(visible.Bottom - expected.Work.Bottom) <= 2, "The saved bottom edge follows the fallback and reconnected work areas");
                Check(GetWindowRect(new WindowInteropHelper(window).Handle, out var canvas) && canvas.Right - canvas.Left <= expected.Bounds.Right - expected.Bounds.Left + 2,
                    "A display switch does not retain a canvas spanning two monitors");
            }
        }
        finally { window.AllowClose = true; window.Close(); }
        Check(topology.Disposed, "Closing releases the display source");
    }
    // Each display keeps its own place: reaching one applies it, and a change belongs to the display shown.
    private static async Task CheckPlacesPerDisplay(DisplayMonitor physical)
    {
        int middle = physical.Bounds.Left + (physical.Bounds.Right - physical.Bounds.Left) / 2;
        ScreenRectangle Work(ScreenRectangle bounds) => new(Math.Max(bounds.Left, physical.Work.Left), Math.Max(bounds.Top, physical.Work.Top), Math.Min(bounds.Right, physical.Work.Right), Math.Min(bounds.Bottom, physical.Work.Bottom));
        var lb = physical.Bounds with { Right = middle }; var rb = physical.Bounds with { Left = middle };
        var left = new DisplayMonitor(physical.Handle, "qa-places-left", "QA Left", "QA1", lb, Work(lb), true);
        var right = new DisplayMonitor(physical.Handle, "qa-places-right", "QA Right", "QA2", rb, Work(rb), false);
        var topology = new MutableDisplayTopology(left, right);
        await using var engine = new DisplayEngine();
        System.Windows.Point Center(DisplayMonitor display) => new((display.Work.Left + display.Work.Right) / 2, (display.Work.Top + display.Work.Bottom) / 2);
        var pointer = Center(right);
        int reads = 0;
        var window = new IslandWindow(engine.Client, true, false, animationOverride: false, displayTopologyFactory: () => topology)
        {
            IsHitTestVisible = false, ShowActivated = false, ReadPointer = () => { reads++; return (pointer.X, pointer.Y); }
        };
        IslandPlacement bottom = new(IslandEdge.Bottom, .3, 1), top = new(IslandEdge.Top, .7, 0);
        var current = left.Choose(new() { IslandAppearance = "classic", DisplayMode = "floating", IslandPlacement = bottom });
        // The app saves through its preferences session; here the edit applies at once.
        window.SaveIslandPlacement = edit => { current = edit(current); window.ApplyPreferences(current); return Task.FromResult(PreferencesApplyResult.Applied); };
        IslandPlacement? Saved(string display) => IslandScreenMemory.Load(current.IslandDisplayPlaces).TryGetValue(display, out var entry) ? entry.Place.Placement : null;
        try
        {
            window.ApplyPreferences(current); window.Show();
            await engine.Start();
            window.Reveal(); await Settle(window, "Opening at the first display's saved place");
            await Until(() => window.PlaceDisplayKey == left.DevicePath && Saved(left.DevicePath) == bottom, "Arriving records the first display's place");
            Check(current.IslandPlacement == bottom, "A first display moves nothing");
            current = right.Choose(current); window.ApplyPreferences(current);
            await Until(() => window.PlaceDisplayKey == right.DevicePath && Saved(right.DevicePath) == bottom, "Reaching another display makes it current");
            Check(current.IslandPlacement == bottom, "A display used for the first time keeps the current place");
            current = current with { IslandPlacement = top }; window.ApplyPreferences(current);
            await Until(() => Saved(right.DevicePath) == top && Saved(left.DevicePath) == bottom, "A change is recorded for the display shown only");
            current = left.Choose(current); window.ApplyPreferences(current);
            await Until(() => current.IslandPlacement == bottom, "Returning restores the first display's own place");
            await Settle(window, "Restoring the first display's saved place");
            Check(Math.Abs(window.VisibleScreenBounds.Bottom - left.Work.Bottom) <= 2, "The island shows at the restored place");
            current = right.Choose(current); window.ApplyPreferences(current);
            await Until(() => current.IslandPlacement == top, "The other display's place comes back");
            // Off, every display shares one place and the records stay for later.
            current = current with { IslandPositionPerDisplay = false }; window.ApplyPreferences(current);
            current = left.Choose(current); window.ApplyPreferences(current);
            await Settle(window, "Sharing the island position across displays"); await Task.Delay(300);
            Check(current.IslandPlacement == top && window.PlaceDisplayKey == null && IslandScreenMemory.Load(current.IslandDisplayPlaces).Count == 2,
                "Turned off, the displays share one place and keep their records");
            window.FollowPointer();
            Check(reads == 0, "A fixed choice never samples the pointer");
            current = current with { DisplaySelection = "followPointer", DisplayID = "", DisplayName = "", DisplayX = 0, DisplayY = 0 };
            window.ApplyPreferences(current);
            window.FollowPointer();
            Check(window.IsExpandedForAutomation && window.SelectedDisplay.Display == left, "An open pinned panel stays on its display");
            window.PinButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            window.FollowPointer();
            Check(window.IsExpandedForAutomation && window.SelectedDisplay.Display == left, "Unpinning an open panel still holds it");
            window.CollapseForAutomation();
            Check(window.SelectedDisplay.Display == right && current.IslandPlacement == top, "Closing catches up with the shared place");
            var start = window.VisibleScreenBounds;
            pointer = Center(left);
            window.ApplyPreferences(current with { ShowInFullscreen = true });
            Check(window.SelectedDisplay.Display == right && window.VisibleScreenBounds == start, "An unrelated layout keeps the last target");
            current = current with { IslandPositionPerDisplay = true };
            window.ApplyPreferences(current);
            await Until(() => window.PlaceDisplayKey == right.DevicePath, "Re-enabling memory restores the current display");
            window.FollowPointer(); // Foreground change
            Check(window.SelectedDisplay.Display == left && current.IslandPlacement == bottom &&
                Math.Abs(window.VisibleScreenBounds.Bottom - left.Work.Bottom) <= 2, "The island jumps directly to the remembered bottom edge");
            pointer = Center(right);
            SendResume(new WindowInteropHelper(window).Handle);
            await Until(() => window.SelectedDisplay.Display == right && current.IslandPlacement == top, "Power resume samples the pointer");
            topology.Set(left);
            await Until(() => window.SelectedDisplay.Display == left && current.IslandPlacement == bottom, "Disconnect falls back to Main Display");
            int before = reads;
            window.FollowPointer();
            Check(reads == before, "A single display skips the pointer read");
            topology.Set(left, right);
            await Until(() => window.SelectedDisplay.Display == right && current.IslandPlacement == top, "Reconnection samples the pointer");
            window.BeginMoveGesture(pointer, new(.5, .5), window.Header);
            pointer = Center(left);
            Check(window.MovePointerTo(pointer), "The drag crosses to another display");
            window.FollowPointer();
            Check(window.SelectedDisplay.Display == right, "Following leaves the drag in control");
            await window.FinishMoveAsync();
            Check(current.DisplaySelection == "followPointer" && current.DisplayID == "" && window.SelectedDisplay.Display == left
                && current.IslandPlacement is { Edge: IslandEdge.Free } dropped && Saved(left.DevicePath) == dropped && Saved(right.DevicePath) == top,
                "Dropping saves the new place without choosing a fixed display");
        }
        finally { window.AllowClose = true; window.Close(); }
    }
    private static async Task CheckTaskbarPlace(DisplayMonitor physical)
    {
        var display = physical with { DevicePath = "qa-taskbar", Name = "QA Taskbar", Primary = true };
        var topology = new MutableDisplayTopology(display);
        var saved = display.Choose(new() { TaskbarMode = true, DisplayMode = "floating", IslandAppearance = "classic", ShowInFullscreen = true });
        var current = IslandScreenMemory.RememberCurrent(saved, display.DevicePath, display.Name, DateTimeOffset.UnixEpoch);
        await using var engine = new EngineClient();
        var window = new IslandWindow(engine, true, false, animationOverride: false, displayTopologyFactory: () => topology)
            { IsHitTestVisible = false, ShowActivated = false, AllowClose = true };
        window.SaveIslandPlacement = edit => { current = edit(current); window.ApplyPreferences(current); return Task.FromResult(PreferencesApplyResult.Applied); };
        try
        {
            window.ApplyPreferences(current); window.StartTaskbarPresentation();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(window.PlaceDisplayKey == null, "Starting in Taskbar leaves the island's display unresolved");
            current = current with { TaskbarMode = false, DisplayMode = "notch" };
            window.ApplyPreferences(current);
            await Until(() => window.IsVisible && window.PlaceDisplayKey == display.DevicePath, "Leaving Taskbar resolves the island's display");
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(current.DisplayMode == "notch" && IslandScreenMemory.Load(current.IslandDisplayPlaces)[display.DevicePath].Place.Mode == "notch",
                "Choosing Island after starting in Taskbar replaces the remembered Free Move place and survives display refresh");
        }
        finally { window.Close(); }
    }
    private static IntPtr[] Surfaces(IslandWindow window) => [new WindowInteropHelper(window).Handle, window.BackdropWindowHandle,
        ((ActivityBadge)window.FindName("Badge")).RotationScheduling.Window, ((ActivityBadge)window.FindName("StripBadge")).RotationScheduling.Window];
    private static bool Above(IntPtr[] surfaces, IntPtr fixture)
    {
        bool seen = false, valid = true;
        EnumWindows((hwnd, _) => { if (hwnd == fixture) seen = true; if (seen && surfaces.Contains(hwnd) && IsWindowVisible(hwnd)) valid = false; return true; }, IntPtr.Zero);
        return seen && valid;
    }
    private static async Task Until(Func<bool> ready, string message, Func<string>? detail = null)
    {
        var clock = Stopwatch.StartNew();
        while (!ready())
        {
            if (clock.Elapsed >= PresentationWait.Limit)
                throw new TimeoutException(WithDetail(message, detail));
            await Task.Delay(20);
        }
    }
    private static string WithDetail(string message, Func<string>? detail) => detail == null ? message : $"{message} ({detail()})";
    private static void Check(bool condition, string message, Func<string>? detail = null)
    { if (!condition) throw new InvalidOperationException(WithDetail(message, detail)); }
    private static async Task Wait(Task task, string message, Func<string>? detail = null)
    {
        try { await task.WaitAsync(PresentationWait.Limit); }
        catch (TimeoutException error) { throw new TimeoutException(WithDetail(message, detail), error); }
    }
    private static Task Settle(IslandWindow window, string message)
        => Wait(window.WaitForPresentationAsync(), message, () => window.PresentationDiagnostics);
    private sealed class DisplayEngine : IAsyncDisposable
    {
        internal readonly EngineClient Client = new();
        internal Task Start() => Wait(Client.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"),
            true, "en", referenceFixture: true), "Starting the display check engine");
        public ValueTask DisposeAsync() => new(Wait(Client.DisposeAsync().AsTask(), "Stopping the display check engine"));
    }
    private sealed class Fixture : IAsyncDisposable
    {
        private readonly OwnedJob job = new();
        private readonly Process process = new();
        private Task<string>? errors;
        private bool aborted;
        internal IntPtr Handle;
        internal static async Task<Fixture> Start(bool windowed = false)
        {
            var value = new Fixture();
            try
            {
                value.process.StartInfo = new(Path.Combine(AppContext.BaseDirectory, "Pacer.PresentationTests.exe"))
                { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
                value.process.StartInfo.ArgumentList.Add("--fullscreen-fixture");
                if (windowed) value.process.StartInfo.ArgumentList.Add("--windowed");
                PresentationTestDisplay.ConfigureChild(value.process.StartInfo);
                value.process.Start(); value.job.Attach(value.process);
                value.errors = value.process.StandardError.ReadToEndAsync();
                using var data = await value.Reply(windowed ? "windowed fixture ready" : "fullscreen fixture ready");
                Check(data.RootElement.GetProperty("type").GetString() == "ready", "Fullscreen fixture must initialize");
                value.Handle = new(data.RootElement.GetProperty("handle").GetInt64()); return value;
            }
            catch { await value.DisposeAsync(); throw; }
        }
        private async Task<JsonDocument> Reply(string expected, object? command = null, Func<string>? detail = null)
        {
            using var deadline = new CancellationTokenSource(PresentationWait.Limit);
            try
            {
                if (command != null)
                    await process.StandardInput.WriteLineAsync(JsonSerializer.Serialize(command)).WaitAsync(deadline.Token);
                string? line = await process.StandardOutput.ReadLineAsync().WaitAsync(deadline.Token);
                if (line == null || line.Length > 2048) throw new InvalidOperationException(WithDetail($"Missing or oversized {expected} reply", detail));
                return JsonDocument.Parse(line);
            }
            catch (OperationCanceledException error) when (deadline.IsCancellationRequested)
            {
                string message = WithDetail($"Timed out waiting for {expected}", detail);
                Abort();
                throw new TimeoutException(message, error);
            }
        }
        internal Task Send(string command, Func<string>? detail = null) => Command(command, new { command }, detail);
        internal Task Bounds(ScreenRectangle value) => Command("bounds", new { command = "bounds", left = value.Left, top = value.Top, right = value.Right, bottom = value.Bottom });
        private async Task Command(string command, object payload, Func<string>? detail = null)
        {
            using var reply = await Reply($"fixture '{command}' acknowledgement", payload, detail);
            Check(reply.RootElement.GetProperty("type").GetString() == "ack", $"The fixture must acknowledge '{command}'", detail);
        }
        internal void Abort() { aborted = true; job.Dispose(); }
        public async ValueTask DisposeAsync()
        {
            using var deadline = new CancellationTokenSource(PresentationWait.Limit);
            try
            {
                if (aborted) return;
                if (!process.HasExited)
                {
                    await process.StandardInput.WriteLineAsync("{\"command\":\"quit\"}").WaitAsync(deadline.Token);
                    await process.WaitForExitAsync(deadline.Token);
                }
                if (errors != null)
                {
                    string stderr = await errors.WaitAsync(deadline.Token);
                    if (PresentationTestDisplay.Current != null && process.ExitCode != 0)
                        throw new InvalidDataException("Fullscreen fixture failed: " + stderr);
                }
            }
            catch (OperationCanceledException error) when (deadline.IsCancellationRequested)
            { throw new TimeoutException($"Fixture 'quit' timed out (exited={process.HasExited}, stderr={errors?.Status})", error); }
            catch (Exception error) when ((PresentationTestDisplay.Current == null || errors == null) && error is InvalidOperationException or IOException) { }
            finally { job.Dispose(); process.Dispose(); }
        }
    }
    [StructLayout(LayoutKind.Sequential)] private readonly record struct Point(int X, int Y);
    private static void SendResume(IntPtr hwnd) => SendMessage(hwnd, 0x0218, 0x12, 0); // PBT_APMRESUMEAUTOMATIC
    private delegate bool EnumCallback(IntPtr hwnd, IntPtr data);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hwnd, uint command);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint process);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll", EntryPoint = "SendMessageW")] private static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool EnumWindows(EnumCallback callback, IntPtr data);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool EnumThreadWindows(uint thread, EnumCallback callback, IntPtr data);
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetDesktopWindow();
    [DllImport("user32.dll", EntryPoint = "GetClassNameW", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int capacity);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetWindowRect(IntPtr hwnd, out ScreenRectangle rectangle);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
}
